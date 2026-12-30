#Requires -Version 5.1

BeforeAll {
    # Suppress the PowerShell transcript's echo of handled TerminatingError lines. Pester runs
    # mocks that deliberately `throw` (e.g. "Registry access denied") and native commands whose
    # stderr becomes an ErrorRecord; those are caught in production code, but the host transcript
    # still mirrors them. Switching the error view to CategoryView for the duration of the suite
    # keeps the clean build log free of >> TerminatingError noise without hiding real assertion
    # failures (Pester reports those through its own result object, not $Error).
    $script:PreviousErrorView = $ErrorView
    $ErrorView = 'CategoryView'

    # Import target script definitions without executing the main orchestration flow
    . $PSScriptRoot/bmc.ps1 -DotSourceOnly

    # Provide stub command definitions so Pester can mock cmdlets that may not exist on the
    # current host (e.g. Get-NetAdapter / Get-DnsClient on non-Windows CI agents or when the
    # NetTCPIP/DnsClient modules are unavailable). Mocks override these stubs transparently.
    #
    # Note: npm/pip/git/scoop are intentionally NOT stubbed here. Native executables cannot be
    # mocked reliably by Pester, so every read of their configuration goes through the
    # Get-BmcToolConfigValue / Invoke-BmcCli seams, which ARE mockable. Stubbing the executables
    # would mask the fact that a test forgot to mock the seam and let the real tool run.
    if (-not (Get-Command -Name 'Get-NetAdapter' -ErrorAction SilentlyContinue)) {
        function Get-NetAdapter { param([switch] $ErrorAction) }
    }
    if (-not (Get-Command -Name 'Get-DnsClient' -ErrorAction SilentlyContinue)) {
        function Get-DnsClient { param([switch] $ErrorAction) }
    }
}

AfterAll {
    # Restore the error view the host had before the suite ran.
    $ErrorView = $script:PreviousErrorView
}

Describe 'BusterMyConnection (bmc) - Unit Test Suite' {

    BeforeEach {
        # Suppress and capture all output helper calls to prevent console output leaking into test execution
        Mock Out-Info {}
        Mock Out-Warn {}
        Mock Out-Err {}
        Mock Out-Succ {}

        # Never read or write the developer's real user environment (HKCU\Environment).
        Mock Get-BmcUserEnvironmentVariable { return $null }
        Mock Set-BmcUserEnvironmentVariable {}
    }

    AfterEach {
        # Drain the error record buffer after each test so handled `throw`s from mocks do not
        # accumulate and get re-echoed by the enclosing Start-Transcript session.
        $Error.Clear()
    }

    Context 'DEBUG tracing facility (-Debug)' {
        AfterEach {
            Set-BmcDebugMode -Enabled $false
        }

        It 'Test-BmcDebugMode follows Set-BmcDebugMode' {
            Test-BmcDebugMode | Should -Be $false
            Set-BmcDebugMode -Enabled $true
            Test-BmcDebugMode | Should -Be $true
        }

        It 'Out-Debug writes nothing while DEBUG mode is off' {
            Mock Write-Host {}

            Out-Debug 'invisible'

            Should -Invoke Write-Host -Times 0 -Exactly
        }

        It 'Out-Debug writes one [DEBUG] line with timestamp and elapsed milliseconds when on' {
            Mock Write-Host {}
            Set-BmcDebugMode -Enabled $true

            Out-Debug 'hello'

            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
                $Object -match '^\[DEBUG\] \d{2}:\d{2}:\d{2}\.\d{3} \(\+\d+ms\) hello$'
            }
        }

        It 'Out-Debug redacts credentials before printing' {
            Mock Write-Host {}
            Set-BmcDebugMode -Enabled $true

            Out-Debug 'pac http://svc:s3cret@pac.corp.local/proxy.pac'

            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
                $Object -match '\*\*\*:\*\*\*@pac\.corp\.local' -and $Object -notmatch 's3cret'
            }
        }

        It 'Hide-BmcSecret masks <Name>' -TestCases @(
            @{ Name = 'user:password in a URL';        Text = 'http://u:p@h:3128/x';       Expected = 'http://***:***@h:3128/x' }
            @{ Name = 'a token-only userinfo';          Text = 'https://tok@host/';         Expected = 'https://***@host/' }
            @{ Name = 'credentials inside a Px --pac'; Text = '--pac=http://a:b@pac/x.pac'; Expected = '--pac=http://***:***@pac/x.pac' }
            @{ Name = 'a prefixed variable name';       Text = 'PX_PASSWORD=hunter2';       Expected = 'PX_PASSWORD=***' }
            @{ Name = 'an Authorization header';        Text = 'Authorization: Bearer abc'; Expected = 'Authorization: ***' }
        ) {
            Hide-BmcSecret -Text $Text | Should -Be $Expected
        }

        It 'Hide-BmcSecret leaves harmless text untouched' {
            Hide-BmcSecret -Text 'HTTPS_PROXY=http://127.0.0.1:3128' | Should -Be 'HTTPS_PROXY=http://127.0.0.1:3128'
        }

        It 'Get-BmcFlatProperty flattens nested objects and lists' {
            $obj = '{ "a": { "b": 1, "c": { "d": "x" } }, "tools": ["Git", "Scoop"] }' | ConvertFrom-Json

            $lines = @(Get-BmcFlatProperty -InputObject $obj)

            $lines | Should -Contain 'a.b = 1'
            $lines | Should -Contain 'a.c.d = x'
            $lines | Should -Contain 'tools = [Git, Scoop]'
        }

        It 'Write-BmcConfigDebug traces one line per key only when DEBUG is on' {
            Mock Out-Debug {}
            $cfg = Get-BmcTemplateConfig | ConvertTo-Json -Depth 6 | ConvertFrom-Json

            Write-BmcConfigDebug -Config $cfg -Source 'test'
            Should -Invoke Out-Debug -Times 0 -Exactly

            Set-BmcDebugMode -Enabled $true
            Write-BmcConfigDebug -Config $cfg -Source 'test'
            Should -Invoke Out-Debug -ParameterFilter { $Message -like '*detection.pacProbe = True' }
        }
    }

    Context 'Resolve-BmcPxSetting (value and origin)' {
        BeforeEach {
            $script:cfg = '{ "proxy": { "logLevel": 3 } }' | ConvertFrom-Json
        }

        It 'Uses the command-line value when explicit' {
            $r = Resolve-BmcPxSetting -ConfigKey 'logLevel' -Config $script:cfg -Default 4 -IsExplicit $true -ExplicitValue 1
            $r.Value  | Should -Be 1
            $r.Source | Should -Be 'command line'
        }

        It 'Falls back to the config value and names the key' {
            $r = Resolve-BmcPxSetting -ConfigKey 'logLevel' -Config $script:cfg -Default 4
            $r.Value  | Should -Be 3
            $r.Source | Should -Be 'config (proxy.logLevel)'
        }

        It 'Falls back to the built-in default when the config has no such key' {
            $r = Resolve-BmcPxSetting -ConfigKey 'idleSeconds' -Config $script:cfg -Default 600
            $r.Value  | Should -Be 600
            $r.Source | Should -Be 'built-in default'
        }
    }

    Context 'Get-BmcOrchestrationArgument' {
        BeforeAll {
            # Returns the genuine $PSBoundParameters object (PSBoundParametersDictionary). A hashtable
            # or [ordered] dictionary would hide the Windows PowerShell 5.1 Contains(key) failure.
            function New-TestBoundParameter {
                [CmdletBinding()]
                param([int] $Port, [int] $LogLevel, [int] $IdleSeconds, [int] $SockTimeoutSeconds, [string] $Scenario)
                return , $PSBoundParameters
            }
        }

        It 'Receives a real PSBoundParametersDictionary in these tests' {
            (New-TestBoundParameter -Port 1).GetType().Name | Should -Be 'PSBoundParametersDictionary'
        }

        It 'Forwards Px runtime settings only when they were passed explicitly' {
            $bound = New-TestBoundParameter -Port 3128

            $result = Get-BmcOrchestrationArgument -BoundParameter $bound -Port 3128 -LogLevel 4 -IdleSeconds 600 -SockTimeoutSeconds 600

            $result.Keys | Should -Not -Contain 'LogLevel'
            $result.Keys | Should -Not -Contain 'IdleSeconds'
            $result.Keys | Should -Not -Contain 'SockTimeoutSeconds'
            $result['LocalPort'] | Should -Be 3128
        }

        It 'Forwards the ones that were bound, plus -Scenario (canonical case) and -ConfigPath' {
            $bound = New-TestBoundParameter -LogLevel 2 -Scenario 'home'

            $result = Get-BmcOrchestrationArgument -BoundParameter $bound -Port 3000 -LogLevel 2 -Scenario 'home' -ConfigPath 'C:\x\cfg.json' -SkipToolCheck $true

            $result['LogLevel']      | Should -Be 2
            $result['ForceScenario'] | Should -BeExactly 'Home'
            $result['ConfigPath']    | Should -Be 'C:\x\cfg.json'
            $result['SkipToolCheck'] | Should -Be $true
            $result['LocalPort']     | Should -Be 3000
        }
    }

    Context 'Write-BmcPxLaunchDebug (configuration handed to Px)' {
        BeforeEach {
            Mock Out-Debug {}
            Mock Test-Path { return $false }
            Mock Get-NetTCPConnection { return $null }
            $script:pxArgs = @('--pac=http://svc:s3cret@pac.corp.local/proxy.pac', '--listen=127.0.0.1', '--port=3128', '--log=2', '--idle=600', '--socktimeout=600')
            $script:pxSettings = [ordered]@{
                'log level (--log)' = [PSCustomObject]@{ Value = 2; Source = 'config (proxy.logLevel)' }
            }
        }

        AfterEach {
            Set-BmcDebugMode -Enabled $false
        }

        It 'Traces nothing when DEBUG is off' {
            Write-BmcPxLaunchDebug -Binary 'C:\px\px.exe' -ArgumentList $script:pxArgs -LocalPort 3128 -Setting $script:pxSettings

            Should -Invoke Out-Debug -Times 0 -Exactly
        }

        It 'Traces the full command line, each argument and the origin of every setting' {
            Set-BmcDebugMode -Enabled $true

            Write-BmcPxLaunchDebug -Binary 'C:\px\px.exe' -ArgumentList $script:pxArgs -LocalPort 3128 `
                -PacUrl 'http://svc:s3cret@pac.corp.local/proxy.pac' -Setting $script:pxSettings

            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'Px launch: command line:*C:\px\px.exe*--port=3128*--log=2*' }
            Should -Invoke Out-Debug -ParameterFilter { $Message -eq '  arg: --listen=127.0.0.1' }
            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'Px launch: log level (--log) = 2  `[from config (proxy.logLevel)`]' }
            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'Px launch: Px will listen on 127.0.0.1:3128*' }
            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'Px launch: port 3128 is free*' }
        }

        It 'Reports when the port is already taken' {
            Set-BmcDebugMode -Enabled $true
            Mock Get-NetTCPConnection { return [PSCustomObject]@{ OwningProcess = 777 } }

            Write-BmcPxLaunchDebug -Binary 'C:\px\px.exe' -ArgumentList $script:pxArgs -LocalPort 3128

            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'Px launch: port 3128 is ALREADY listening*777*' }
        }
    }

    Context 'DEBUG trace of detection and execution' {
        AfterEach {
            Set-BmcDebugMode -Enabled $false
        }

        It 'Get-BmcScenario traces the evidence and the final decision' {
            Mock Out-Debug {}
            Mock Get-NetAdapter { return @([PSCustomObject]@{ Status = 'Up'; Name = 'Ethernet'; InterfaceDescription = 'Intel NIC' }) }
            Mock Get-DnsClient { return @([PSCustomObject]@{ ConnectionSpecificSuffix = 'lan' }) }
            $cfg = Get-BmcTemplateConfig | ConvertTo-Json -Depth 6 | ConvertFrom-Json

            $null = Get-BmcScenario -Config $cfg

            Should -Invoke Out-Debug -ParameterFilter { $Message -like "*adapter 'Ethernet'*matches VPN pattern: False" }
            Should -Invoke Out-Debug -ParameterFilter { $Message -like "*DNS suffix 'lan'*matches office pattern: False" }
            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'Scenario decision: Home*' }
        }

        It 'Invoke-BmcCli traces command, output and exit code' -Skip:($env:OS -ne 'Windows_NT') {
            Mock Out-Debug {}
            Set-BmcDebugMode -Enabled $true

            $null = Invoke-BmcCli -Tool 'cmd.exe' -Arguments @('/c', 'echo hi & exit 3')

            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'CLI exec: cmd.exe /c*' }
            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'CLI out: hi*' }
            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'CLI exit code: 3*' }
        }

        It 'Write-BmcStartupDebug traces version, environment and the bound parameters' {
            Mock Out-Debug {}
            Set-BmcDebugMode -Enabled $true

            Write-BmcStartupDebug -BoundParameter ([ordered]@{ Port = 3128; Force = 'direct' })

            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'bmc version: *' }
            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'PowerShell: *' }
            Should -Invoke Out-Debug -ParameterFilter { $Message -eq 'Bound parameters: Port=3128; Force=direct' }
        }

        It 'Write-BmcPxStateDebug traces the PIDs, or their absence' {
            Mock Out-Debug {}
            Set-BmcDebugMode -Enabled $true

            Write-BmcPxStateDebug -Label 'probe' -LocalPort 3128 -Process $null
            Write-BmcPxStateDebug -Label 'probe' -LocalPort 3128 -Process ([PSCustomObject]@{ Id = 5150 })

            Should -Invoke Out-Debug -ParameterFilter { $Message -eq 'Px state (probe): no Px process detected on port 3128.' }
            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'Px state (probe): PID 5150*' }
        }

        It 'Test-BmcHttpAccess traces the request and its outcome' {
            Mock Out-Debug {}

            $null = Test-BmcHttpAccess -Url 'http://127.0.0.1:65534/' -TimeoutSeconds 1

            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'HTTP probe: HEAD http://127.0.0.1:65534/ direct (no proxy)*' }
            Should -Invoke Out-Debug -ParameterFilter { $Message -like 'HTTP probe: http://127.0.0.1:65534/ -> success=False*' }
        }
    }

    Context 'Script entrypoint (PowerShell-style parameters)' {
        BeforeAll {
            $script:bmcScript = Join-Path -Path $PSScriptRoot -ChildPath 'bmc.ps1'
        }

        It 'Enables DEBUG tracing with -Debug and still honours -Version' {
            $text = (& $script:bmcScript -Debug -Version *>&1 | Out-String)

            $text | Should -Match '\[DEBUG\] .* bmc version: '
            $text | Should -Match 'DEBUG tracing enabled\.'
        }

        It 'Does not trace with -Debug:$false' {
            $text = (& $script:bmcScript -Debug:$false -Version *>&1 | Out-String)

            $text | Should -Not -Match '\[DEBUG\]'
        }

        It 'Prints no DEBUG line without the flag' {
            $text = (& $script:bmcScript -Version *>&1 | Out-String)

            $text | Should -Not -Match '\[DEBUG\]'
        }

        It 'Rejects the GNU-style --debug token' {
            { & $script:bmcScript --debug } | Should -Throw
        }

        It 'Rejects an unknown parameter' {
            { & $script:bmcScript -Bogus } | Should -Throw
        }

        It 'Rejects an invalid -Scenario value' {
            { & $script:bmcScript -Scenario 'Vpn' } | Should -Throw
        }

        It 'Offers -Scenario with exactly Office and Home, and no longer -Mode' {
            $command = Get-Command -Name $script:bmcScript
            $values = $command.Parameters['Scenario'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] }
            $values.ValidValues | Should -Be @('Office', 'Home')
            $command.Parameters.ContainsKey('Mode') | Should -Be $false
        }

        It 'Still accepts the positional status form' {
            $command = Get-Command -Name $script:bmcScript
            $command.Parameters['Command'].Attributes.ValidValues | Should -Contain 'status'
        }
    }

    Context 'Get-BmcConfig' {
        BeforeEach {
            $script:cfgPath = Join-Path -Path $TestDrive -ChildPath 'bmc.config.json'
        }

        It 'Falls back to the built-in template when the file is absent' {
            $missing = Join-Path -Path $TestDrive -ChildPath 'does-not-exist.json'
            $cfg = Get-BmcConfig -Path $missing
            $cfg.tools | Should -Contain 'Scoop'
            $cfg.scenarios.Home.proxy | Should -Be 'none'
            # Nexus answers only on the office network.
            $cfg.scenarios.Office.nexus | Should -Be $true
            $cfg.scenarios.Vpn.nexus    | Should -Be $false
            $cfg.scenarios.Home.nexus   | Should -Be $false
        }

        It 'Loads and parses an on-disk config file' {
            $json = '{ "scenarios": { "Office": { "proxy": "auto", "nexus": true } }, "tools": ["Git"] }'
            Set-Content -LiteralPath $script:cfgPath -Value $json -Encoding UTF8
            $cfg = Get-BmcConfig -Path $script:cfgPath
            $cfg.scenarios.Office.proxy | Should -Be 'auto'
        }

        It 'Falls back to template and warns on invalid JSON' {
            Set-Content -LiteralPath $script:cfgPath -Value '{ not valid json' -Encoding UTF8
            $cfg = Get-BmcConfig -Path $script:cfgPath
            $cfg.scenarios.Home.proxy | Should -Be 'none'
            Should -Invoke Out-Warn -Exactly 1
        }
    }

    Context 'Test-BmcIsNexusUrl (strict signature)' {
        It 'Accepts URLs carrying the Sonatype /repository/ signature' {
            Test-BmcIsNexusUrl -Url 'http://nexus.corp.example.com:8180/nexus/repository/npm-group/' | Should -Be $true
        }

        It 'Accepts URLs carrying the /nexus/ signature' {
            Test-BmcIsNexusUrl -Url 'http://host:8180/nexus/content/groups/public/' | Should -Be $true
        }

        It 'Rejects the public npm registry' {
            Test-BmcIsNexusUrl -Url 'https://registry.npmjs.org/' | Should -Be $false
        }

        It 'Rejects the public PyPI index' {
            Test-BmcIsNexusUrl -Url 'https://pypi.org/simple' | Should -Be $false
        }

        It 'Rejects loopback and empty values' {
            Test-BmcIsNexusUrl -Url 'http://127.0.0.1:4873/' | Should -Be $false
            Test-BmcIsNexusUrl -Url '' | Should -Be $false
        }
    }

    Context 'Get-BmcNexusBaseUrl (context-preserving base cut)' {
        It 'Preserves a servlet context prefix such as /nexus' {
            Get-BmcNexusBaseUrl -RepositoryUrl 'http://host:8180/nexus/repository/npm-group/' |
                Should -Be 'http://host:8180/nexus'
        }

        It 'Cuts at /repository/ when the app is at the root' {
            Get-BmcNexusBaseUrl -RepositoryUrl 'https://host/repository/pypi-group/simple' |
                Should -Be 'https://host'
        }

        It 'Returns the trimmed input when there is no /repository/ token' {
            Get-BmcNexusBaseUrl -RepositoryUrl 'https://host:8081/nexus/' |
                Should -Be 'https://host:8081/nexus'
        }
    }

    Context 'Resolve-BmcNexusRepository (REST introspection)' {
        BeforeEach {
            # A representative /service/rest/v1/repositories payload with ties to exercise the
            # group > proxy > hosted priority and the deterministic name tie-break.
            $script:repoPayload = @(
                [PSCustomObject]@{ name = 'pypi-hosted'; format = 'pypi'; type = 'hosted' }
                [PSCustomObject]@{ name = 'pypi-proxy';  format = 'pypi'; type = 'proxy' }
                [PSCustomObject]@{ name = 'pypi-group';  format = 'pypi'; type = 'group' }
                [PSCustomObject]@{ name = 'npm-proxy';   format = 'npm';  type = 'proxy' }
                [PSCustomObject]@{ name = 'npm-group';   format = 'npm';  type = 'group' }
            )
        }

        It 'Returns $null when the status probe fails' {
            Mock Invoke-BmcNexusApi { return $null } -ParameterFilter { $Uri -like '*status*' }

            Resolve-BmcNexusRepository -BaseUrl 'http://nexus.corp.example.com:8180/nexus' |
                Should -BeNullOrEmpty
        }

        It 'Selects the group repositories and builds the usage URLs' {
            Mock Invoke-BmcNexusApi { return $true } -ParameterFilter { $Uri -like '*status*' }
            Mock Invoke-BmcNexusApi { return $script:repoPayload } -ParameterFilter { $Uri -like '*repositories*' }

            $result = Resolve-BmcNexusRepository -BaseUrl 'http://nexus.corp.example.com:8180/nexus'

            $result.PypiIndexUrl   | Should -Be 'http://nexus.corp.example.com:8180/nexus/repository/pypi-group/simple'
            $result.NpmRegistryUrl | Should -Be 'http://nexus.corp.example.com:8180/nexus/repository/npm-group/'
        }

        It 'Returns $null when the repository list is unavailable' {
            Mock Invoke-BmcNexusApi { return $true } -ParameterFilter { $Uri -like '*status*' }
            Mock Invoke-BmcNexusApi { return $null } -ParameterFilter { $Uri -like '*repositories*' }

            Resolve-BmcNexusRepository -BaseUrl 'http://nexus.corp.example.com:8180/nexus' |
                Should -BeNullOrEmpty
        }
    }

    Context 'Get-BmcInheritedNexus (primary discovery)' {
        BeforeEach {
            # A machine where bmc already ran in the office has UV_DEFAULT_INDEX/PIP_INDEX_URL
            # pointing at Nexus in every new shell; hide them so they cannot bleed into the tests.
            $script:savedIndexEnv = @{}
            foreach ($name in 'UV_DEFAULT_INDEX', 'UV_INDEX_URL', 'PIP_INDEX_URL') {
                $script:savedIndexEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
                [Environment]::SetEnvironmentVariable($name, $null, 'Process')
            }
        }

        AfterEach {
            foreach ($name in $script:savedIndexEnv.Keys) {
                [Environment]::SetEnvironmentVariable($name, $script:savedIndexEnv[$name], 'Process')
            }
        }

        It 'Inherits a Nexus npm registry from npm config' {
            Mock Get-Command { return [PSCustomObject]@{ Name = 'npm' } } -ParameterFilter { $Name -eq 'npm' }
            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'pip' }
            # Mock the mockable seam, never the npm executable itself.
            Mock Get-BmcToolConfigValue { return @('http://nexus.corp.example.com:8180/nexus/repository/npm-group/') } -ParameterFilter { $Tool -eq 'npm' }

            # Ensure no inherited PyPI env var bleeds in from the host.
            [Environment]::SetEnvironmentVariable('UV_INDEX_URL', $null, 'Process')
            [Environment]::SetEnvironmentVariable('PIP_INDEX_URL', $null, 'Process')

            $result = Get-BmcInheritedNexus
            $result.NpmRegistryUrl | Should -Be 'http://nexus.corp.example.com:8180/nexus/repository/npm-group/'
        }

        It 'Ignores a public npm registry (strict filter)' {
            Mock Get-Command { return [PSCustomObject]@{ Name = 'npm' } } -ParameterFilter { $Name -eq 'npm' }
            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'pip' }
            Mock Get-BmcToolConfigValue { return @('https://registry.npmjs.org/') } -ParameterFilter { $Tool -eq 'npm' }

            $result = Get-BmcInheritedNexus
            $result.NpmRegistryUrl | Should -BeNullOrEmpty
        }

        It 'Inherits a Nexus PyPI index from the UV_DEFAULT_INDEX environment variable' {
            Mock Get-Command { return $null } -ParameterFilter { $Name -in @('npm', 'pip') }
            [Environment]::SetEnvironmentVariable('UV_DEFAULT_INDEX', 'http://nexus.corp.example.com:8180/nexus/repository/pypi-group/simple', 'Process')
            try {
                (Get-BmcInheritedNexus).PypiIndexUrl | Should -Be 'http://nexus.corp.example.com:8180/nexus/repository/pypi-group/simple'
            }
            finally {
                [Environment]::SetEnvironmentVariable('UV_DEFAULT_INDEX', $null, 'Process')
            }
        }

        It 'Inherits a Nexus PyPI index from the UV_INDEX_URL environment variable' {
            Mock Get-Command { return $null } -ParameterFilter { $Name -in @('npm', 'pip') }
            [Environment]::SetEnvironmentVariable('UV_INDEX_URL', 'http://nexus.corp.example.com:8180/nexus/repository/pypi-group/simple', 'Process')
            try {
                $result = Get-BmcInheritedNexus
                $result.PypiIndexUrl | Should -Be 'http://nexus.corp.example.com:8180/nexus/repository/pypi-group/simple'
            }
            finally {
                [Environment]::SetEnvironmentVariable('UV_INDEX_URL', $null, 'Process')
            }
        }

        It 'Inherits a Nexus PyPI index from pip config list when env vars are unset' {
            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'npm' }
            Mock Get-Command { return [PSCustomObject]@{ Name = 'pip' } } -ParameterFilter { $Name -eq 'pip' }
            Mock Get-BmcToolConfigValue {
                return @("global.index-url='http://nexus.corp.example.com:8180/nexus/repository/pypi-group/simple'")
            } -ParameterFilter { $Tool -eq 'pip' }

            [Environment]::SetEnvironmentVariable('UV_INDEX_URL', $null, 'Process')
            [Environment]::SetEnvironmentVariable('PIP_INDEX_URL', $null, 'Process')

            $result = Get-BmcInheritedNexus
            $result.PypiIndexUrl | Should -Be 'http://nexus.corp.example.com:8180/nexus/repository/pypi-group/simple'
        }
    }

    Context 'Get-BmcNexusDiscovery (orchestration of discovery strategies)' {
        It 'Returns inherited URLs directly when both formats are present' {
            Mock Get-BmcInheritedNexus {
                [PSCustomObject]@{
                    PypiIndexUrl   = 'http://nexus.corp.example.com:8180/nexus/repository/pypi-group/simple'
                    NpmRegistryUrl = 'http://nexus.corp.example.com:8180/nexus/repository/npm-group/'
                }
            }
            Mock Resolve-BmcNexusRepository {}

            $result = Get-BmcNexusDiscovery -Interactive $false
            $result.PypiIndexUrl   | Should -Match 'pypi-group'
            $result.NpmRegistryUrl | Should -Match 'npm-group'
            Should -Invoke Resolve-BmcNexusRepository -Times 0 -Exactly
        }

        It 'Completes a partial inheritance via REST introspection' {
            Mock Get-BmcInheritedNexus {
                [PSCustomObject]@{
                    PypiIndexUrl   = $null
                    NpmRegistryUrl = 'http://nexus.corp.example.com:8180/nexus/repository/npm-group/'
                }
            }
            Mock Resolve-BmcNexusRepository {
                [PSCustomObject]@{
                    PypiIndexUrl   = 'http://nexus.corp.example.com:8180/nexus/repository/pypi-group/simple'
                    NpmRegistryUrl = 'http://nexus.corp.example.com:8180/nexus/repository/npm-group/'
                }
            }

            $result = Get-BmcNexusDiscovery -Interactive $false
            $result.PypiIndexUrl | Should -Match 'pypi-group'
            Should -Invoke Resolve-BmcNexusRepository -Times 1 -Exactly -ParameterFilter {
                $BaseUrl -eq 'http://nexus.corp.example.com:8180/nexus'
            }
        }

        It 'Does not prompt when the session is non-interactive' {
            Mock Get-BmcInheritedNexus { [PSCustomObject]@{ PypiIndexUrl = $null; NpmRegistryUrl = $null } }
            Mock Read-Host { 'should-not-be-called' }

            $result = Get-BmcNexusDiscovery -Interactive $false
            $result.PypiIndexUrl   | Should -BeNullOrEmpty
            $result.NpmRegistryUrl | Should -BeNullOrEmpty
            Should -Invoke Read-Host -Times 0 -Exactly
        }

        It 'Uses interactive input and REST introspection when nothing is inherited' {
            Mock Get-BmcInheritedNexus { [PSCustomObject]@{ PypiIndexUrl = $null; NpmRegistryUrl = $null } }
            Mock Read-Host { 'http://nexus.corp.example.com:8180/nexus' } -ParameterFilter { $Prompt -eq 'Nexus base URL' }
            Mock Resolve-BmcNexusRepository {
                [PSCustomObject]@{
                    PypiIndexUrl   = 'http://nexus.corp.example.com:8180/nexus/repository/pypi-group/simple'
                    NpmRegistryUrl = 'http://nexus.corp.example.com:8180/nexus/repository/npm-group/'
                }
            }

            $result = Get-BmcNexusDiscovery -Interactive $true
            $result.PypiIndexUrl   | Should -Match 'pypi-group'
            $result.NpmRegistryUrl | Should -Match 'npm-group'
        }

        It 'Falls back to asking for full URLs when introspection fails (option A)' {
            Mock Get-BmcInheritedNexus { [PSCustomObject]@{ PypiIndexUrl = $null; NpmRegistryUrl = $null } }
            Mock Read-Host { 'http://nexus.corp.example.com:8180/nexus' } -ParameterFilter { $Prompt -eq 'Nexus base URL' }
            Mock Resolve-BmcNexusRepository { return $null }
            Mock Read-Host { 'http://nexus.corp.example.com:8180/nexus/repository/pypi-group/simple' } -ParameterFilter { $Prompt -like 'Full Nexus PyPI*' }
            Mock Read-Host { 'http://nexus.corp.example.com:8180/nexus/repository/npm-group/' } -ParameterFilter { $Prompt -like 'Full Nexus npm*' }

            $result = Get-BmcNexusDiscovery -Interactive $true
            $result.PypiIndexUrl   | Should -Match 'pypi-group'
            $result.NpmRegistryUrl | Should -Match 'npm-group'
        }
    }

    Context 'Save-BmcInitialConfig (first-run materialisation)' {
        BeforeEach {
            $script:initCfgPath = Join-Path -Path $TestDrive -ChildPath 'bmc\bmc.config.json'
        }

        It 'Writes the config overlaying discovered Nexus URLs' {
            $discovery = [PSCustomObject]@{
                PypiIndexUrl   = 'http://nexus.corp.example.com:8180/nexus/repository/pypi-group/simple'
                NpmRegistryUrl = 'http://nexus.corp.example.com:8180/nexus/repository/npm-group/'
            }

            Save-BmcInitialConfig -Discovery $discovery -Path $script:initCfgPath

            Test-Path -LiteralPath $script:initCfgPath | Should -Be $true
            $written = Get-Content -LiteralPath $script:initCfgPath -Raw | ConvertFrom-Json
            $written.nexus.pypiIndexUrl   | Should -Be $discovery.PypiIndexUrl
            $written.nexus.npmRegistryUrl | Should -Be $discovery.NpmRegistryUrl
            Should -Invoke Out-Succ -Exactly 1
        }

        It 'Writes placeholders and warns when discovery yielded nothing' {
            $discovery = [PSCustomObject]@{ PypiIndexUrl = $null; NpmRegistryUrl = $null }

            Save-BmcInitialConfig -Discovery $discovery -Path $script:initCfgPath

            $written = Get-Content -LiteralPath $script:initCfgPath -Raw | ConvertFrom-Json
            $written.nexus.pypiIndexUrl | Should -Match 'example\.com'
            Should -Invoke Out-Warn -Exactly 1
        }
    }

    Context 'Get-BmcScenario' {
        BeforeEach {
            # Rebuild a fresh config object each test so one test mutating it (e.g. pacProbe=false)
            # cannot leak into the next.
            $script:cfg = Get-BmcTemplateConfig | ConvertTo-Json -Depth 6 | ConvertFrom-Json
        }

        It 'Returns Vpn when an active adapter matches the VPN pattern' {
            Mock Get-NetAdapter {
                return @([PSCustomObject]@{ Status = 'Up'; Name = 'F5 VPN'; InterfaceDescription = 'F5 Networks Virtual Adapter' })
            }
            Mock Get-DnsClient { return @() }

            Get-BmcScenario -Config $script:cfg | Should -Be 'Vpn'
        }

        It 'Returns Office when a DNS suffix matches the office pattern' {
            Mock Get-NetAdapter { return @() }
            Mock Get-DnsClient {
                return @([PSCustomObject]@{ ConnectionSpecificSuffix = 'corp.example.com' })
            }

            Get-BmcScenario -Config $script:cfg | Should -Be 'Office'
        }

        It 'Returns Home when nothing matches' {
            Mock Get-NetAdapter { return @() }
            Mock Get-DnsClient { return @([PSCustomObject]@{ ConnectionSpecificSuffix = 'lan' }) }

            Get-BmcScenario -Config $script:cfg | Should -Be 'Home'
        }

        It 'Returns Office when no pattern matches but the PAC endpoint is reachable without proxy' {
            Mock Get-NetAdapter { return @() }
            Mock Get-DnsClient { return @([PSCustomObject]@{ ConnectionSpecificSuffix = 'lan' }) }
            Mock Test-BmcPacEndpoint { return $true }

            Get-BmcScenario -Config $script:cfg -PacUrl 'http://pac.corp.local/proxy.pac' | Should -Be 'Office'
        }

        It 'Returns Home when the PAC endpoint is unreachable' {
            Mock Get-NetAdapter { return @() }
            Mock Get-DnsClient { return @() }
            Mock Test-BmcPacEndpoint { return $false }

            Get-BmcScenario -Config $script:cfg -PacUrl 'http://pac.corp.local/proxy.pac' | Should -Be 'Home'
        }

        It 'Does not probe the PAC endpoint when detection.pacProbe is false' {
            Mock Get-NetAdapter { return @() }
            Mock Get-DnsClient { return @() }
            Mock Test-BmcPacEndpoint { return $true }
            $script:cfg.detection.pacProbe = $false

            Get-BmcScenario -Config $script:cfg -PacUrl 'http://pac.corp.local/proxy.pac' | Should -Be 'Home'
            Should -Invoke Test-BmcPacEndpoint -Times 0 -Exactly
        }

        It 'Prefers Vpn over PAC reachability' {
            Mock Get-NetAdapter {
                return @([PSCustomObject]@{ Status = 'Up'; Name = 'F5 VPN'; InterfaceDescription = 'F5 Networks Virtual Adapter' })
            }
            Mock Test-BmcPacEndpoint { return $true }

            Get-BmcScenario -Config $script:cfg -PacUrl 'http://pac.corp.local/proxy.pac' | Should -Be 'Vpn'
            Should -Invoke Test-BmcPacEndpoint -Times 0 -Exactly
        }

        It 'Warns when the Office DNS pattern is still the template placeholder' {
            Mock Get-NetAdapter { return @() }
            Mock Get-DnsClient { return @() }

            $null = Get-BmcScenario -Config $script:cfg
            Should -Invoke Out-Warn -Times 1 -Exactly
        }
    }

    Context 'Get-BmcPxArgument' {
        It 'Includes --log=4 --idle=600 --socktimeout=600 by default' {
            $argsList = Get-BmcPxArgument -PacUrl 'http://pac.corp.local/proxy.pac' -LocalPort 3128
            $argsList | Should -Contain '--pac=http://pac.corp.local/proxy.pac'
            $argsList | Should -Contain '--listen=127.0.0.1'
            $argsList | Should -Contain '--port=3128'
            $argsList | Should -Contain '--log=4'
            $argsList | Should -Contain '--idle=600'
            $argsList | Should -Contain '--socktimeout=600'
        }
    }

    Context 'Test-BmcHttpAccess' {
        It 'Reports failure with a detail message when the endpoint refuses the connection' {
            $result = Test-BmcHttpAccess -Url 'http://127.0.0.1:65534/' -TimeoutSeconds 1
            $result.Success | Should -Be $false
            $result.Detail  | Should -Not -BeNullOrEmpty
        }
    }

    Context 'Get-BmcHttpVerdict' {
        It 'Counts <Code> as <Expected> in reachability mode' -TestCases @(
            @{ Code = 200; Expected = $true }
            @{ Code = 404; Expected = $true }
            @{ Code = 405; Expected = $true }
            @{ Code = 407; Expected = $false }
            @{ Code = 502; Expected = $false }
        ) {
            (Get-BmcHttpVerdict -StatusCode $Code).Success | Should -Be $Expected
        }

        It 'Counts <Code> as <Expected> in strict mode' -TestCases @(
            @{ Code = 200; Expected = $true }
            @{ Code = 204; Expected = $true }
            @{ Code = 401; Expected = $false }
            @{ Code = 403; Expected = $false }
            @{ Code = 404; Expected = $false }
            @{ Code = 503; Expected = $false }
        ) {
            (Get-BmcHttpVerdict -StatusCode $Code -RequireOk).Success | Should -Be $Expected
        }

        It 'Explains the status in the detail' {
            (Get-BmcHttpVerdict -StatusCode 404 -RequireOk).Detail | Should -Be 'HTTP 404 (not found)'
            (Get-BmcHttpVerdict -StatusCode 200).Detail            | Should -Be 'HTTP 200'
        }
    }

    Context 'Get-BmcIndexProbeUrl' {
        It 'Builds <index>/<project>/ with or without a trailing slash on the index' -TestCases @(
            @{ Index = 'http://nexus.corp.example.com:8180/nexus/repository/pypi-all/simple'  }
            @{ Index = 'http://nexus.corp.example.com:8180/nexus/repository/pypi-all/simple/' }
        ) {
            Get-BmcIndexProbeUrl -IndexUrl $Index -Package 'pip' |
                Should -Be 'http://nexus.corp.example.com:8180/nexus/repository/pypi-all/simple/pip/'
        }

        It 'Defaults to the pip project when no package is configured' {
            Get-BmcIndexProbeUrl -IndexUrl 'https://pypi.org/simple' -Package $null | Should -Be 'https://pypi.org/simple/pip/'
        }
    }

    Context 'Test-BmcToolAccess' {
        # -ThrottleLimit 1 keeps the probes in this runspace: Pester mocks do not reach the
        # separate runspaces that the parallel path uses.
        BeforeEach {
            $script:cfg = Get-BmcTemplateConfig | ConvertTo-Json -Depth 6 | ConvertFrom-Json
            Mock Get-Command { return [PSCustomObject]@{ Name = $Name } } -ParameterFilter { $Name -in @('git', 'npm', 'uv', 'scoop') }
            Mock Invoke-BmcCli { return 0 }
            Mock Test-BmcHttpAccess { return [PSCustomObject]@{ Success = $true; Detail = 'HTTP 200'; ElapsedMs = 5 } }
        }

        It 'Checks every available tool through the proxy against the public targets when Nexus is off' {
            $results = Test-BmcToolAccess -Config $script:cfg -ProxyUrl 'http://127.0.0.1:3128' -NexusEnabled $false -ThrottleLimit 1

            @($results).Count | Should -Be 4
            @($results | Where-Object { -not $_.Success }).Count | Should -Be 0
            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'git' -and $Arguments -contains 'ls-remote' -and $Arguments -contains 'https://github.com/octocat/Hello-World.git'
            }
            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'npm' -and $Arguments[0] -eq 'ping' -and $Arguments -contains 'https://registry.npmjs.org/'
            }
            # uv: a real project page on the public index, and only 2xx counts.
            Should -Invoke Test-BmcHttpAccess -Times 1 -Exactly -ParameterFilter {
                $Url -eq 'https://pypi.org/simple/pip/' -and $ProxyUrl -eq 'http://127.0.0.1:3128' -and
                $Method -eq 'GET' -and $RequireOk
            }
            Should -Invoke Test-BmcHttpAccess -Times 1 -Exactly -ParameterFilter {
                $Url -eq 'https://github.com' -and $ProxyUrl -eq 'http://127.0.0.1:3128'
            }
        }

        It 'Targets the Nexus mirrors when Nexus is enabled' {
            $null = Test-BmcToolAccess -Config $script:cfg -ProxyUrl 'http://127.0.0.1:3128' -NexusEnabled $true -ThrottleLimit 1

            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'npm' -and $Arguments -contains 'https://nexus.corp.example.com/repository/npm-group/'
            }
            Should -Invoke Test-BmcHttpAccess -Times 1 -Exactly -ParameterFilter {
                $Url -eq 'https://nexus.corp.example.com/repository/pypi-group/simple/pip/' -and $RequireOk
            }
        }

        It 'Keeps the Scoop probe in reachability mode' {
            $null = Test-BmcToolAccess -Config $script:cfg -ProxyUrl '' -ThrottleLimit 1

            Should -Invoke Test-BmcHttpAccess -Times 1 -Exactly -ParameterFilter {
                $Url -eq 'https://github.com' -and $Method -eq 'HEAD' -and -not $RequireOk
            }
        }

        It 'Reports uv as failed when its index answers 404' {
            Mock Test-BmcHttpAccess { return [PSCustomObject]@{ Success = $false; Detail = 'HTTP 404 (not found)'; ElapsedMs = 5 } } -ParameterFilter { $RequireOk }

            $results = Test-BmcToolAccess -Config $script:cfg -NexusEnabled $true -ThrottleLimit 1

            $uv = $results | Where-Object { $_.Tool -eq 'uv' }
            $uv.Success | Should -Be $false
            $uv.Detail  | Should -Match '404'
        }

        It 'Probes without proxy in Direct Access' {
            $null = Test-BmcToolAccess -Config $script:cfg -ProxyUrl '' -NexusEnabled $false -ThrottleLimit 1

            Should -Invoke Test-BmcHttpAccess -Times 2 -Exactly -ParameterFilter { -not $ProxyUrl }
        }

        It 'Reports the failing tool and warns' {
            Mock Invoke-BmcCli { return 128 } -ParameterFilter { $Tool -eq 'git' }

            $results = Test-BmcToolAccess -Config $script:cfg -ProxyUrl 'http://127.0.0.1:3128' -ThrottleLimit 1

            @($results | Where-Object { -not $_.Success }).Tool | Should -Be 'Git'
            Should -Invoke Out-Warn -Times 2 -Exactly   # the Git line and the summary
        }

        It 'Warns when no supported tool is installed' {
            Mock Get-Command { return $null } -ParameterFilter { $Name -in @('git', 'npm', 'uv', 'scoop') }

            $results = Test-BmcToolAccess -Config $script:cfg -ThrottleLimit 1
            @($results).Count | Should -Be 0
            Should -Invoke Out-Warn -Times 1 -Exactly
        }
    }

    Context 'Invoke-BmcParallel' {
        It 'Returns one result per item in input order, whatever order they finish in' {
            $results = Invoke-BmcParallel -ScriptBlock {
                param($n)
                Start-Sleep -Milliseconds (200 * $n)
                $n * 10
            } -InputObject @(3, 1, 2)

            $results.Input  | Should -Be @(3, 1, 2)
            $results.Output | Should -Be @(30, 10, 20)
        }

        It 'Runs the items concurrently' {
            $results = Invoke-BmcParallel -ScriptBlock {
                param($n)
                $start = Get-Date
                Start-Sleep -Milliseconds 2000
                [PSCustomObject]@{ Start = $start; End = Get-Date }
            } -InputObject @(1, 2, 3) -ThrottleLimit 3

            # Sort-Object, not Measure-Object: Measure-Object in Windows PowerShell 5.1 only
            # computes Maximum/Minimum for numbers, not for [datetime].
            $latestStart = $results.Output.Start | Sort-Object | Select-Object -Last 1
            $earliestEnd = $results.Output.End | Sort-Object | Select-Object -First 1
            $latestStart | Should -BeLessThan $earliestEnd
        }

        It 'Captures console output per item instead of printing it' {
            Mock Write-Host {}

            $results = Invoke-BmcParallel -ScriptBlock { param($n) Write-Host "item $n" } -InputObject @(1, 2)

            Should -Invoke Write-Host -Times 0 -Exactly
            $results[0].Log.MessageData.Message | Should -Be 'item 1'
            $results[1].Log.MessageData.Message | Should -Be 'item 2'
        }

        It 'Reports a failing item without affecting the others' {
            $results = Invoke-BmcParallel -ScriptBlock {
                param($n)
                if ($n -eq 1) { throw 'boom' }
                'ok'
            } -InputObject @(1, 2)

            $results[0].Error  | Should -Match 'boom'
            $results[0].Output | Should -BeNullOrEmpty
            $results[1].Output | Should -Be 'ok'
            $results[1].Error  | Should -BeNullOrEmpty
        }

        It 'Stops items that pass the deadline and flags them as timed out' {
            $results = Invoke-BmcParallel -ScriptBlock {
                param($n)
                if ($n -eq 2) { Start-Sleep -Seconds 30 }
                'ok'
            } -InputObject @(1, 2) -TimeoutSeconds 2

            $results[0].TimedOut | Should -Be $false
            $results[1].TimedOut | Should -Be $true
            $results[1].Error    | Should -Match 'timed out'
        }

        It 'Copies the listed bmc functions and shares the DEBUG switch with the workers' {
            Set-BmcDebugMode -Enabled $true
            try {
                $results = Invoke-BmcParallel -ScriptBlock {
                    param($text)
                    Out-Debug "worker got $text"
                    Hide-BmcSecret -Text $text
                } -InputObject @('http://u:p@h/', 'PX_PASSWORD=x') -FunctionName @('Out-Debug', 'Hide-BmcSecret', 'Test-BmcDebugMode')
            }
            finally {
                Set-BmcDebugMode -Enabled $false
            }

            $results[0].Output | Should -Be 'http://***:***@h/'
            $results[1].Output | Should -Be 'PX_PASSWORD=***'
            $results[0].Log.MessageData.Message | Should -Match '^\[DEBUG\] .* worker got http://\*\*\*:\*\*\*@h/$'
        }

        It 'Runs in-process (where mocks apply) when -ThrottleLimit is 1' {
            Mock Hide-BmcSecret { 'mocked' }

            $results = Invoke-BmcParallel -ScriptBlock { param($x) Hide-BmcSecret -Text $x } -InputObject @('a', 'b') -ThrottleLimit 1

            $results.Output | Should -Be @('mocked', 'mocked')
            @($results[0].Log).Count | Should -Be 0
        }

        It 'Returns an empty array for empty input' {
            @(Invoke-BmcParallel -ScriptBlock { 1 } -InputObject @()).Count | Should -Be 0
        }
    }

    Context 'Write-BmcCapturedLog' {
        It 'Replays captured Write-Host records with their text and color' {
            $results = Invoke-BmcParallel -ScriptBlock {
                param($n)
                Write-Host "line $n" -ForegroundColor Yellow
            } -InputObject @(1, 2)
            Mock Write-Host {}

            Write-BmcCapturedLog -Record $results[0].Log

            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
                $Object -eq 'line 1' -and $ForegroundColor -eq 'Yellow'
            }
        }

        It 'Accepts null and empty input' {
            Mock Write-Host {}

            Write-BmcCapturedLog -Record $null
            Write-BmcCapturedLog -Record @()

            Should -Invoke Write-Host -Times 0 -Exactly
        }
    }

    Context 'Test-BmcToolAccess (parallel wiring)' {
        BeforeEach {
            $script:cfg = Get-BmcTemplateConfig | ConvertTo-Json -Depth 6 | ConvertFrom-Json
            Mock Get-Command { return [PSCustomObject]@{ Name = $Name } } -ParameterFilter { $Name -in @('git', 'npm', 'uv', 'scoop') }
            Mock Write-BmcCapturedLog {}
        }

        It 'Runs the probes through Invoke-BmcParallel with the functions the workers need' {
            Mock Invoke-BmcParallel {
                foreach ($item in $InputObject) {
                    [PSCustomObject]@{ Input = $item; Output = [PSCustomObject]@{ Success = $true; Detail = 'ok'; ElapsedMs = 1 }; Error = $null; TimedOut = $false; Log = @() }
                }
            }

            $results = Test-BmcToolAccess -Config $script:cfg

            Should -Invoke Invoke-BmcParallel -Times 1 -Exactly -ParameterFilter {
                $ThrottleLimit -eq 4 -and
                $FunctionName -contains 'Invoke-BmcCli' -and $FunctionName -contains 'Test-BmcHttpAccess' -and
                @($InputObject).Count -eq 4
            }
            $results.Tool | Should -Be @('Git', 'npm', 'uv', 'Scoop')
        }

        It 'Reports a timed-out or failed worker as a failed tool' {
            Mock Invoke-BmcParallel {
                foreach ($item in $InputObject) {
                    if ($item.Tool -eq 'Git') {
                        [PSCustomObject]@{ Input = $item; Output = $null; Error = 'timed out after 40s'; TimedOut = $true; Log = @() }
                    } else {
                        [PSCustomObject]@{ Input = $item; Output = [PSCustomObject]@{ Success = $true; Detail = 'ok'; ElapsedMs = 1 }; Error = $null; TimedOut = $false; Log = @() }
                    }
                }
            }

            $results = Test-BmcToolAccess -Config $script:cfg

            $git = $results | Where-Object { $_.Tool -eq 'Git' }
            $git.Success | Should -Be $false
            $git.Detail  | Should -Be 'timed out after 40s'
        }

        It 'Replays each worker log as one block, in tool order' {
            Mock Invoke-BmcParallel {
                foreach ($item in $InputObject) {
                    [PSCustomObject]@{ Input = $item; Output = [PSCustomObject]@{ Success = $true; Detail = 'ok'; ElapsedMs = 1 }; Error = $null; TimedOut = $false; Log = @("log of $($item.Tool)") }
                }
            }
            $script:replayed = New-Object System.Collections.Generic.List[string]
            Mock Write-BmcCapturedLog { $script:replayed.Add("$Record") }

            $null = Test-BmcToolAccess -Config $script:cfg

            $script:replayed | Should -Be @('log of Git', 'log of npm', 'log of uv', 'log of Scoop')
        }

        It 'Restores GIT_TERMINAL_PROMPT after the batch' {
            $env:GIT_TERMINAL_PROMPT = 'previous'
            Mock Invoke-BmcParallel {
                $script:promptDuringRun = $env:GIT_TERMINAL_PROMPT
                @()
            }

            try {
                $null = Test-BmcToolAccess -Config $script:cfg
                $script:promptDuringRun   | Should -Be '0'
                $env:GIT_TERMINAL_PROMPT | Should -Be 'previous'
            }
            finally {
                Remove-Item -Path Env:\GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue
            }
        }
    }

    Context 'Invoke-BmcCli' {
        It 'Returns the exit code of the native command' -Skip:($env:OS -ne 'Windows_NT') {
            Invoke-BmcCli -Tool 'cmd.exe' -Arguments @('/c', 'exit 3') | Should -Be 3
        }

        It 'Does not throw on native stderr output even when ErrorActionPreference is Stop' -Skip:($env:OS -ne 'Windows_NT') {
            {
                $ErrorActionPreference = 'Stop'
                Invoke-BmcCli -Tool 'cmd.exe' -Arguments @('/c', 'echo boom 1>&2 & exit 0')
            } | Should -Not -Throw
        }

        It 'Restores the caller ErrorActionPreference' -Skip:($env:OS -ne 'Windows_NT') {
            $ErrorActionPreference = 'Stop'
            $null = Invoke-BmcCli -Tool 'cmd.exe' -Arguments @('/c', 'exit 0')
            $ErrorActionPreference | Should -Be 'Stop'
        }
    }

    Context 'Get-BmcToolConfigValue' {
        It 'Captures and returns the stdout lines of a native command' -Skip:($env:OS -ne 'Windows_NT') {
            $result = Get-BmcToolConfigValue -Tool 'cmd.exe' -Arguments @('/c', 'echo hello')
            @($result) -join '' | Should -Match 'hello'
        }

        It 'Returns an empty collection and does not throw when the tool is missing' {
            { Get-BmcToolConfigValue -Tool 'definitely-not-a-real-tool-xyz' -Arguments @('x') } | Should -Not -Throw
        }
    }

    Context 'Set-BmcToolProxy' {
        BeforeEach {
            # Every external CLI call goes through Invoke-BmcCli. Mocking it keeps the real
            # scoop/git/npm configuration of the machine untouched while the suite runs.
            Mock Invoke-BmcCli { return 0 }
        }

        It 'Configures Scoop with host:port and Git with full URL when proxy is set' {
            Mock Get-Command { return [PSCustomObject]@{ Name = 'scoop' } } -ParameterFilter { $Name -eq 'scoop' }
            Mock Get-Command { return [PSCustomObject]@{ Name = 'git' } }   -ParameterFilter { $Name -eq 'git' }
            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'npm' }
            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'uv' }

            Set-BmcToolProxy -ProxyUrl 'http://127.0.0.1:3128'

            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'scoop' -and ($Arguments -join ' ') -eq 'config proxy 127.0.0.1:3128'
            }
            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'git' -and ($Arguments -join ' ') -eq 'config --global http.proxy http://127.0.0.1:3128'
            }
            Should -Invoke Invoke-BmcCli -Times 0 -Exactly -ParameterFilter { $Tool -eq 'npm' }
        }

        It 'Never sets the non-existent Git key https.proxy, only removes stale copies of it' {
            Mock Get-Command { return $null } -ParameterFilter { $Name -in @('scoop', 'npm', 'uv') }
            Mock Get-Command { return [PSCustomObject]@{ Name = 'git' } } -ParameterFilter { $Name -eq 'git' }

            Set-BmcToolProxy -ProxyUrl 'http://127.0.0.1:3128'

            Should -Invoke Invoke-BmcCli -Times 0 -Exactly -ParameterFilter {
                $Tool -eq 'git' -and ($Arguments -contains 'https.proxy') -and ($Arguments -notcontains '--unset')
            }
            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'git' -and ($Arguments -join ' ') -eq 'config --global --unset https.proxy'
            }
        }

        It 'Clears Scoop and Git proxy when invoked with an empty URL (Direct Access)' {
            Mock Get-Command { return [PSCustomObject]@{ Name = 'scoop' } } -ParameterFilter { $Name -eq 'scoop' }
            Mock Get-Command { return [PSCustomObject]@{ Name = 'git' } }   -ParameterFilter { $Name -eq 'git' }
            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'npm' }
            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'uv' }

            Set-BmcToolProxy -ProxyUrl $null

            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'scoop' -and ($Arguments -join ' ') -eq 'config rm proxy'
            }
            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'git' -and ($Arguments -join ' ') -eq 'config --global --unset http.proxy'
            }
        }

        It 'Sets npm proxy and https-proxy when npm is available' {
            Mock Get-Command { return $null } -ParameterFilter { $Name -in @('scoop', 'git', 'uv') }
            Mock Get-Command { return [PSCustomObject]@{ Name = 'npm' } } -ParameterFilter { $Name -eq 'npm' }

            Set-BmcToolProxy -ProxyUrl 'http://127.0.0.1:3128'

            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'npm' -and ($Arguments -join ' ') -eq 'config set proxy http://127.0.0.1:3128'
            }
            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'npm' -and ($Arguments -join ' ') -eq 'config set https-proxy http://127.0.0.1:3128'
            }
        }

        It 'Clears npm proxy settings in Direct Access' {
            Mock Get-Command { return $null } -ParameterFilter { $Name -in @('scoop', 'git', 'uv') }
            Mock Get-Command { return [PSCustomObject]@{ Name = 'npm' } } -ParameterFilter { $Name -eq 'npm' }

            Set-BmcToolProxy -ProxyUrl ''

            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'npm' -and ($Arguments -join ' ') -eq 'config delete proxy'
            }
            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'npm' -and ($Arguments -join ' ') -eq 'config delete https-proxy'
            }
        }

        It 'Changes nothing under -WhatIf' {
            Mock Get-Command { return [PSCustomObject]@{ Name = $Name } } -ParameterFilter { $Name -in @('scoop', 'git', 'npm') }

            # ShouldProcess writes the "What if:" line straight to the host in Windows PowerShell 5.1
            # (it is NOT an Information-stream record there), so a plain 6>$null would not catch it.
            # Folding every stream (*>&1) into Out-Null consumes that host line while keeping the
            # build log clean. These -WhatIf tests assert only on invocation counts, never on a
            # return value, so discarding the merged output is safe.
            Set-BmcToolProxy -ProxyUrl 'http://127.0.0.1:3128' -WhatIf *>&1 | Out-Null

            Should -Invoke Invoke-BmcCli -Times 0 -Exactly
        }

        It 'Warns instead of reporting success when Scoop returns a non-zero exit code' {
            Mock Get-Command { return $null } -ParameterFilter { $Name -in @('git', 'npm', 'uv') }
            Mock Get-Command { return [PSCustomObject]@{ Name = 'scoop' } } -ParameterFilter { $Name -eq 'scoop' }
            Mock Invoke-BmcCli { return 1 } -ParameterFilter { $Tool -eq 'scoop' }

            Set-BmcToolProxy -ProxyUrl 'http://127.0.0.1:3128'

            Should -Invoke Out-Warn -Times 1 -Exactly
        }
    }

    Context 'Set-BmcNexusConfig' {
        BeforeEach {
            $script:cfg = Get-BmcTemplateConfig | ConvertTo-Json -Depth 6 | ConvertFrom-Json
            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'npm' }
        }

        AfterEach {
            foreach ($name in 'UV_DEFAULT_INDEX', 'UV_INDEX_URL', 'PIP_INDEX_URL') {
                [Environment]::SetEnvironmentVariable($name, $null, 'Process')
            }
        }

        It 'Points uv and pip at Nexus in the process and the user environment when enabled' {
            Set-BmcNexusConfig -Config $script:cfg -Enabled $true

            $nexus = $script:cfg.nexus.pypiIndexUrl
            [Environment]::GetEnvironmentVariable('UV_DEFAULT_INDEX', 'Process') | Should -Be $nexus
            [Environment]::GetEnvironmentVariable('PIP_INDEX_URL', 'Process')    | Should -Be $nexus
            Should -Invoke Set-BmcUserEnvironmentVariable -Times 1 -Exactly -ParameterFilter { $Name -eq 'UV_DEFAULT_INDEX' -and $Value -eq $nexus }
            Should -Invoke Set-BmcUserEnvironmentVariable -Times 1 -Exactly -ParameterFilter { $Name -eq 'PIP_INDEX_URL' -and $Value -eq $nexus }
        }

        It 'Points uv and pip explicitly at PyPI when disabled (a plain clear would let uv.toml win)' {
            Set-BmcNexusConfig -Config $script:cfg -Enabled $false

            [Environment]::GetEnvironmentVariable('UV_DEFAULT_INDEX', 'Process') | Should -Be 'https://pypi.org/simple'
            [Environment]::GetEnvironmentVariable('PIP_INDEX_URL', 'Process')    | Should -Be 'https://pypi.org/simple'
            Should -Invoke Set-BmcUserEnvironmentVariable -Times 1 -Exactly -ParameterFilter { $Name -eq 'UV_DEFAULT_INDEX' -and $Value -eq 'https://pypi.org/simple' }
        }

        It 'Uses publicIndex from the config when present' {
            $script:cfg.publicIndex.pypiIndexUrl = 'https://mirror.example.org/simple'

            Set-BmcNexusConfig -Config $script:cfg -Enabled $false

            [Environment]::GetEnvironmentVariable('UV_DEFAULT_INDEX', 'Process') | Should -Be 'https://mirror.example.org/simple'
        }

        It 'Falls back to the built-in public URLs for configs without publicIndex' {
            $legacy = '{ "nexus": { "pypiIndexUrl": "https://nexus.corp.example.com/simple" } }' | ConvertFrom-Json

            Set-BmcNexusConfig -Config $legacy -Enabled $false

            [Environment]::GetEnvironmentVariable('UV_DEFAULT_INDEX', 'Process') | Should -Be 'https://pypi.org/simple'
        }

        It 'Removes the legacy process UV_INDEX_URL set by older bmc versions' {
            [Environment]::SetEnvironmentVariable('UV_INDEX_URL', 'http://old', 'Process')

            Set-BmcNexusConfig -Config $script:cfg -Enabled $false

            [Environment]::GetEnvironmentVariable('UV_INDEX_URL', 'Process') | Should -BeNullOrEmpty
        }

        It 'Does not rewrite the user environment when the value is already right' {
            Mock Get-BmcUserEnvironmentVariable { return 'https://pypi.org/simple' } -ParameterFilter { $Name -in @('UV_DEFAULT_INDEX', 'PIP_INDEX_URL') }

            Set-BmcNexusConfig -Config $script:cfg -Enabled $false

            Should -Invoke Set-BmcUserEnvironmentVariable -Times 0 -Exactly
        }

        It 'Leaves uv/pip to their own configuration and warns when Nexus is on but the URL is empty' {
            $script:cfg.nexus.pypiIndexUrl = ''
            Mock Get-BmcUserEnvironmentVariable { return 'https://nexus.corp.example.com/simple' } -ParameterFilter { $Name -eq 'UV_DEFAULT_INDEX' }

            Set-BmcNexusConfig -Config $script:cfg -Enabled $true

            [Environment]::GetEnvironmentVariable('UV_DEFAULT_INDEX', 'Process') | Should -BeNullOrEmpty
            Should -Invoke Set-BmcUserEnvironmentVariable -Times 1 -Exactly -ParameterFilter { $Name -eq 'UV_DEFAULT_INDEX' -and -not $Value }
            Should -Invoke Out-Warn -Times 1 -Exactly
        }

        It 'Changes nothing under -WhatIf' {
            Set-BmcNexusConfig -Config $script:cfg -Enabled $false -WhatIf *>&1 | Out-Null

            [Environment]::GetEnvironmentVariable('UV_DEFAULT_INDEX', 'Process') | Should -BeNullOrEmpty
            Should -Invoke Set-BmcUserEnvironmentVariable -Times 0 -Exactly
        }
    }

    Context 'Get-BmcPublicIndex' {
        It 'Returns the tools defaults when the config has no publicIndex section' {
            $result = Get-BmcPublicIndex -Config ([PSCustomObject]@{})

            $result.PypiIndexUrl   | Should -Be 'https://pypi.org/simple'
            $result.NpmRegistryUrl | Should -Be 'https://registry.npmjs.org/'
        }
    }

    Context 'Set-BmcNexusConfig (npm registry)' {
        BeforeEach {
            $script:cfg = Get-BmcTemplateConfig | ConvertTo-Json -Depth 6 | ConvertFrom-Json
            Mock Get-Command { return [PSCustomObject]@{ Name = 'npm' } } -ParameterFilter { $Name -eq 'npm' }
            Mock Invoke-BmcCli { return 0 }
        }

        It 'Points npm at the Nexus registry when enabled' {
            Set-BmcNexusConfig -Config $script:cfg -Enabled $true

            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'npm' -and
                ($Arguments -join ' ') -eq 'config set registry https://nexus.corp.example.com/repository/npm-group/'
            }
        }

        It 'Changes nothing under -WhatIf' {
            # See the note in Set-BmcToolProxy's -WhatIf test: *>&1 | Out-Null swallows the
            # host-level "What if:" line that ShouldProcess emits under Windows PowerShell 5.1.
            Set-BmcNexusConfig -Config $script:cfg -Enabled $true -WhatIf *>&1 | Out-Null

            Should -Invoke Invoke-BmcCli -Times 0 -Exactly
        }

        It 'Sets the public npm registry explicitly when disabled' {
            Set-BmcNexusConfig -Config $script:cfg -Enabled $false

            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'npm' -and ($Arguments -join ' ') -eq 'config set registry https://registry.npmjs.org/'
            }
        }

        It 'Deletes the npm registry key when Nexus is on but its URL is empty' {
            $script:cfg.nexus.npmRegistryUrl = ''

            Set-BmcNexusConfig -Config $script:cfg -Enabled $true

            Should -Invoke Invoke-BmcCli -Times 1 -Exactly -ParameterFilter {
                $Tool -eq 'npm' -and ($Arguments -join ' ') -eq 'config delete registry'
            }
        }
    }

    Context 'Get-BmcPacUrlFromRegistry' {
        It 'Returns PAC URL when present in Windows Registry' {
            Mock Test-Path { return $true }
            Mock Get-ItemProperty {
                return [PSCustomObject]@{ AutoConfigURL = 'http://pac.corp.local/proxy.pac' }
            }

            $result = Get-BmcPacUrlFromRegistry
            $result | Should -Be 'http://pac.corp.local/proxy.pac'
        }

        It 'Returns $null when AutoConfigURL property is empty or missing' {
            Mock Test-Path { return $true }
            Mock Get-ItemProperty {
                return [PSCustomObject]@{ AutoConfigURL = $null }
            }

            $result = Get-BmcPacUrlFromRegistry
            $result | Should -BeNullOrEmpty
        }

        It 'Handles Registry access failures by returning $null and logging a warning' {
            Mock Test-Path { return $true }
            Mock Get-ItemProperty { throw "Registry access denied" }

            $result = Get-BmcPacUrlFromRegistry
            $result | Should -BeNullOrEmpty
            Should -Invoke Out-Warn -Exactly 1
        }
    }

    Context 'Get-BmcPxBinaryPath' {
        It 'Locates px.exe when present in system PATH' {
            Mock Get-Command {
                return [PSCustomObject]@{ Source = 'C:\Tools\px.exe' }
            } -ParameterFilter { $Name -eq 'px.exe' }

            $result = Get-BmcPxBinaryPath
            $result | Should -Be 'C:\Tools\px.exe'
        }

        It 'Locates px.exe in default Scoop directory if not in PATH' {
            Mock Get-Command { return $null }
            Mock Test-Path { return $true } -ParameterFilter { $LiteralPath -like '*scoop\apps\px\current\px.exe' }

            $result = Get-BmcPxBinaryPath
            $result | Should -Match 'px\.exe$'
        }

        It 'Returns $null when Px Proxy executable is not found' {
            Mock Get-Command { return $null }
            Mock Test-Path { return $false }

            $result = Get-BmcPxBinaryPath
            $result | Should -BeNullOrEmpty
        }
    }

    Context 'Install-BmcPxProxy' {
        It 'Returns path immediately if Px Proxy is already installed' {
            Mock Get-BmcPxBinaryPath { return 'C:\Scoop\apps\px\current\px.exe' }

            $path = Install-BmcPxProxy
            $path | Should -Be 'C:\Scoop\apps\px\current\px.exe'
            Should -Invoke Out-Info -Exactly 1
        }

        It 'Triggers Scoop installation when binary is missing' {
            $script:installed = $false
            Mock Get-BmcPxBinaryPath {
                if ($script:installed) { return 'C:\Users\Test\scoop\apps\px\current\px.exe' }
                return $null
            }
            Mock Get-Command { return [PSCustomObject]@{ Source = 'C:\Scoop\shims\scoop.cmd' } } -ParameterFilter { $Name -eq 'scoop' }
            Mock Start-Process {
                $script:installed = $true
                return [PSCustomObject]@{ ExitCode = 0 }
            }

            $path = Install-BmcPxProxy
            $path | Should -Be 'C:\Users\Test\scoop\apps\px\current\px.exe'
            Should -Invoke Start-Process -Exactly 1 -ParameterFilter { $FilePath -eq 'scoop' -and $ArgumentList -contains 'px' }
            Should -Invoke Out-Succ -Exactly 1
        }

        It 'Throws exception when Scoop is not installed on system' {
            Mock Get-BmcPxBinaryPath { return $null }
            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'scoop' }

            { Install-BmcPxProxy } | Should -Throw "*Scoop was not found*"
        }

        It 'Throws exception if Scoop installation fails with exit code' {
            Mock Get-BmcPxBinaryPath { return $null }
            Mock Get-Command { return [PSCustomObject]@{ Source = 'scoop' } } -ParameterFilter { $Name -eq 'scoop' }
            Mock Start-Process { return [PSCustomObject]@{ ExitCode = 1 } }

            { Install-BmcPxProxy } | Should -Throw "*Exit Code: 1*"
        }
    }

    Context 'Test-BmcPacEndpoint' {
        It 'Simulates connection failure and returns $false for unreachable PAC endpoints' {
            $result = Test-BmcPacEndpoint -PacUrl 'http://127.0.0.1:65534/nonexistent.pac' -TimeoutSeconds 1
            $result | Should -Be $false
        }
    }

    Context 'Get-BmcRunningPxProcess' {
        It 'Returns process object associated with listening port' {
            Mock Get-Process { return [PSCustomObject]@{ Id = 5678; ProcessName = 'px' } } -ParameterFilter { $Name -eq 'px' }
            Mock Get-NetTCPConnection { return [PSCustomObject]@{ OwningProcess = 5678; LocalPort = 3128 } } -ParameterFilter { $LocalPort -eq 3128 }

            $proc = Get-BmcRunningPxProcess -TargetPort 3128
            $proc.Id | Should -Be 5678
        }

        It 'Returns $null when no Px Proxy process is found' {
            Mock Get-Process { return $null } -ParameterFilter { $Name -eq 'px' }

            $proc = Get-BmcRunningPxProcess -TargetPort 3128
            $proc | Should -BeNullOrEmpty
        }
    }

    Context 'Get-BmcStatusReport and Invoke-BmcStatus' {
        It 'Reports scenario, Px Proxy state, and related environment variables' {
            Mock Get-BmcConfig { return (Get-BmcTemplateConfig | ConvertTo-Json -Depth 6 | ConvertFrom-Json) }
            Mock Get-BmcPacUrlFromRegistry { return 'http://pac.corp.local/proxy.pac' }
            Mock Get-BmcScenario { return 'Office' }
            Mock Get-BmcPxBinaryPath { return 'C:\scoop\apps\px\current\px.exe' }
            Mock Get-BmcRunningPxProcess { return [PSCustomObject]@{ Id = 4321; ProcessName = 'px' } }

            [Environment]::SetEnvironmentVariable('HTTP_PROXY', 'http://127.0.0.1:3128', 'Process')
            [Environment]::SetEnvironmentVariable('UV_INDEX_URL', 'https://nexus.corp.example.com/repository/pypi-group/simple', 'Process')
            try {
                $report = Invoke-BmcStatus -TargetPort 3128
                $report.Scenario | Should -Be 'Office'
                $report.PxRunning | Should -Be $true
                $report.PxPids | Should -Contain 4321
                $report.EnvironmentVars.HTTP_PROXY | Should -Be 'http://127.0.0.1:3128'
                $report.EnvironmentVars.UV_INDEX_URL | Should -Be 'https://nexus.corp.example.com/repository/pypi-group/simple'
            }
            finally {
                [Environment]::SetEnvironmentVariable('HTTP_PROXY', $null, 'Process')
                [Environment]::SetEnvironmentVariable('UV_INDEX_URL', $null, 'Process')
            }
        }
    }

    Context 'State Management and Environment Variables (Simulated I/O)' {
        BeforeEach {
            $script:testAppDataPath = Join-Path -Path $TestDrive -ChildPath 'bmc'
            $script:testStatePath   = Join-Path -Path $script:testAppDataPath -ChildPath 'state.json'

            # Neutralize tool reconfiguration side effects in these focused I/O tests.
            Mock Set-BmcToolProxy {}
        }

        It 'Enable-BmcDirectAccess removes process proxy variables and persists state' {
            [Environment]::SetEnvironmentVariable('HTTP_PROXY', 'http://127.0.0.1:3128', 'Process')

            Enable-BmcDirectAccess -AppDataPath $script:testAppDataPath -StatePath $script:testStatePath

            [Environment]::GetEnvironmentVariable('HTTP_PROXY', 'Process') | Should -BeNullOrEmpty
            Test-Path -LiteralPath $script:testStatePath | Should -Be $true
            Should -Invoke Out-Warn -Exactly 1
            Should -Invoke Out-Succ -Exactly 1
        }

        It 'Restore-BmcProxyEnvironment sets proxy environment variables pointing to configured port' {
            Restore-BmcProxyEnvironment -LocalPort 3128 -AppDataPath $script:testAppDataPath -StatePath $script:testStatePath

            [Environment]::GetEnvironmentVariable('HTTP_PROXY', 'Process') | Should -Be 'http://127.0.0.1:3128'
            [Environment]::GetEnvironmentVariable('HTTPS_PROXY', 'Process') | Should -Be 'http://127.0.0.1:3128'
            Should -Invoke Out-Succ -Exactly 1
        }
    }

    Context 'Main Orchestration Flow (Start-BmcOrchestration)' {
        BeforeEach {
            # Pin a deterministic scenario and neutralize tool/Nexus side effects by default.
            Mock Get-BmcScenario { return 'Office' }
            Mock Set-BmcNexusConfig {}
            Mock Set-BmcToolProxy {}
            Mock Test-BmcToolAccess { return @() }
            # Neutralize first-run discovery/materialisation unless a test opts in.
            Mock Get-BmcNexusDiscovery { return [PSCustomObject]@{ PypiIndexUrl = $null; NpmRegistryUrl = $null } }
            Mock Save-BmcInitialConfig {}
            # By default pretend the config file already exists so discovery does not run.
            Mock Test-Path { return $true } -ParameterFilter { $LiteralPath -eq $ConfigFilePath }
        }

        It 'Enables Direct Access when Registry does not contain PAC URL' {
            Mock Get-BmcPacUrlFromRegistry { return $null }
            Mock Enable-BmcDirectAccess {}

            Start-BmcOrchestration -LocalPort 3128

            Should -Invoke Enable-BmcDirectAccess -Exactly 1
        }

        It 'Enables Direct Access when PAC file is network unreachable' {
            Mock Get-BmcPacUrlFromRegistry { return 'http://pac.corp.local/proxy.pac' }
            Mock Test-BmcPacEndpoint { return $false }
            Mock Enable-BmcDirectAccess {}

            Start-BmcOrchestration -LocalPort 3128

            Should -Invoke Enable-BmcDirectAccess -Exactly 1
        }

        It 'Enables Direct Access when the active scenario requests proxy=none (Home)' {
            Mock Get-BmcScenario { return 'Home' }
            Mock Get-BmcPacUrlFromRegistry { return 'http://pac.corp.local/proxy.pac' }
            Mock Enable-BmcDirectAccess {}

            Start-BmcOrchestration -LocalPort 3128

            Should -Invoke Enable-BmcDirectAccess -Exactly 1
        }

        It 'Initializes Px Proxy by passing CLI parameters directly (--pac, --log, --idle, --socktimeout)' {
            Mock Get-BmcPacUrlFromRegistry { return 'http://pac.corp.local/proxy.pac' }
            Mock Test-BmcPacEndpoint { return $true }
            Mock Install-BmcPxProxy { return 'C:\scoop\apps\px\current\px.exe' }

            $script:pxStarted = $false
            Mock Get-BmcRunningPxProcess {
                if ($script:pxStarted) { return [PSCustomObject]@{ Id = 1010 } }
                return $null
            }
            Mock Start-Process {
                $script:pxStarted = $true
                return $null
            }
            Mock Restore-BmcProxyEnvironment {}

            Start-BmcOrchestration -LocalPort 3128

            Should -Invoke Start-Process -Exactly 1 -ParameterFilter {
                $FilePath -eq 'C:\scoop\apps\px\current\px.exe' -and
                $ArgumentList -contains '--pac=http://pac.corp.local/proxy.pac' -and
                $ArgumentList -contains '--listen=127.0.0.1' -and
                $ArgumentList -contains '--port=3128' -and
                $ArgumentList -contains '--log=4' -and
                $ArgumentList -contains '--idle=600' -and
                $ArgumentList -contains '--socktimeout=600'
            }
            Should -Invoke Restore-BmcProxyEnvironment -Exactly 1
        }

        It 'Takes Px runtime settings from the config when they are not explicit' {
            Mock Get-BmcPacUrlFromRegistry { return 'http://pac.corp.local/proxy.pac' }
            Mock Test-BmcPacEndpoint { return $true }
            Mock Install-BmcPxProxy { return 'C:\scoop\apps\px\current\px.exe' }
            Mock Get-BmcConfig {
                $c = Get-BmcTemplateConfig | ConvertTo-Json -Depth 6 | ConvertFrom-Json
                $c.proxy.logLevel = 2
                $c.proxy.idleSeconds = 30
                $c.proxy.sockTimeoutSeconds = 45
                return $c
            }
            Mock Write-BmcPxLaunchDebug {}
            $script:pxStarted = $false
            Mock Get-BmcRunningPxProcess {
                if ($script:pxStarted) { return [PSCustomObject]@{ Id = 1010 } }
                return $null
            }
            Mock Start-Process { $script:pxStarted = $true; return $null }
            Mock Restore-BmcProxyEnvironment {}

            Start-BmcOrchestration -LocalPort 3128

            Should -Invoke Start-Process -Exactly 1 -ParameterFilter {
                $ArgumentList -contains '--log=2' -and $ArgumentList -contains '--idle=30' -and $ArgumentList -contains '--socktimeout=45'
            }
            Should -Invoke Write-BmcPxLaunchDebug -Exactly 1 -ParameterFilter {
                $Setting['log level (--log)'].Source -eq 'config (proxy.logLevel)'
            }
        }

        It 'Lets an explicit -LogLevel win over the config and records its origin' {
            Mock Get-BmcPacUrlFromRegistry { return 'http://pac.corp.local/proxy.pac' }
            Mock Test-BmcPacEndpoint { return $true }
            Mock Install-BmcPxProxy { return 'C:\scoop\apps\px\current\px.exe' }
            Mock Write-BmcPxLaunchDebug {}
            $script:pxStarted = $false
            Mock Get-BmcRunningPxProcess {
                if ($script:pxStarted) { return [PSCustomObject]@{ Id = 1010 } }
                return $null
            }
            Mock Start-Process { $script:pxStarted = $true; return $null }
            Mock Restore-BmcProxyEnvironment {}

            Start-BmcOrchestration -LocalPort 3128 -LogLevel 1

            Should -Invoke Start-Process -Exactly 1 -ParameterFilter { $ArgumentList -contains '--log=1' }
            Should -Invoke Write-BmcPxLaunchDebug -Exactly 1 -ParameterFilter {
                $Setting['log level (--log)'].Source -eq 'command line'
            }
        }

        It 'Forced Home: Direct Access with public indexes, without running detection' {
            Mock Enable-BmcDirectAccess {}

            Start-BmcOrchestration -LocalPort 3128 -ForceScenario 'Home'

            Should -Invoke Get-BmcScenario -Times 0 -Exactly
            Should -Invoke Enable-BmcDirectAccess -Exactly 1
            Should -Invoke Set-BmcNexusConfig -Times 1 -Exactly -ParameterFilter { $Enabled -eq $false }
        }

        It 'Forced Office: Px and Nexus even without PAC, without running detection' {
            Mock Get-BmcPacUrlFromRegistry { return $null }
            Mock Install-BmcPxProxy { return 'C:\scoop\apps\px\current\px.exe' }
            Mock Get-BmcRunningPxProcess { return [PSCustomObject]@{ Id = 1010 } }
            Mock Restore-BmcProxyEnvironment {}

            Start-BmcOrchestration -LocalPort 3128 -ForceScenario 'Office'

            Should -Invoke Get-BmcScenario -Times 0 -Exactly
            Should -Invoke Restore-BmcProxyEnvironment -Exactly 1
            Should -Invoke Set-BmcNexusConfig -Times 1 -Exactly -ParameterFilter { $Enabled -eq $true }
            Should -Invoke Out-Warn -ParameterFilter { $Message -like 'No PAC URL in the registry*' }
        }

        It 'Rejects a forced scenario other than Office or Home' {
            { Start-BmcOrchestration -LocalPort 3128 -ForceScenario 'Vpn' } | Should -Throw
        }

        It 'Checks tool access through the local proxy after configuring the environment' {
            Mock Get-BmcPacUrlFromRegistry { return 'http://pac.corp.local/proxy.pac' }
            Mock Test-BmcPacEndpoint { return $true }
            Mock Install-BmcPxProxy { return 'C:\scoop\apps\px\current\px.exe' }
            Mock Get-BmcRunningPxProcess { return [PSCustomObject]@{ Id = 1010 } }
            Mock Restore-BmcProxyEnvironment {}

            Start-BmcOrchestration -LocalPort 3128

            Should -Invoke Test-BmcToolAccess -Times 1 -Exactly -ParameterFilter {
                $ProxyUrl -eq 'http://127.0.0.1:3128' -and $NexusEnabled -eq $true
            }
        }

        It 'Checks tool access without proxy after enabling Direct Access' {
            Mock Get-BmcPacUrlFromRegistry { return $null }
            Mock Enable-BmcDirectAccess {}

            Start-BmcOrchestration -LocalPort 3128

            Should -Invoke Test-BmcToolAccess -Times 1 -Exactly -ParameterFilter { -not $ProxyUrl }
        }

        It 'Skips the tool access check when -SkipToolCheck is set' {
            Mock Get-BmcPacUrlFromRegistry { return $null }
            Mock Enable-BmcDirectAccess {}

            Start-BmcOrchestration -LocalPort 3128 -SkipToolCheck

            Should -Invoke Test-BmcToolAccess -Times 0 -Exactly
        }

        It 'Passes the PAC URL to the scenario detection' {
            Mock Get-BmcPacUrlFromRegistry { return 'http://pac.corp.local/proxy.pac' }
            Mock Test-BmcPacEndpoint { return $false }
            Mock Enable-BmcDirectAccess {}

            Start-BmcOrchestration -LocalPort 3128

            Should -Invoke Get-BmcScenario -Times 1 -Exactly -ParameterFilter { $PacUrl -eq 'http://pac.corp.local/proxy.pac' }
        }

        It 'Runs first-run Nexus discovery only when config is absent and a PAC is present' {
            # Config absent + PAC present => discovery runs.
            Mock Test-Path { return $false } -ParameterFilter { $LiteralPath -eq $ConfigFilePath }
            Mock Get-BmcPacUrlFromRegistry { return 'http://pac.corp.local/proxy.pac' }
            Mock Test-BmcPacEndpoint { return $false }
            Mock Enable-BmcDirectAccess {}

            Start-BmcOrchestration -LocalPort 3128

            Should -Invoke Get-BmcNexusDiscovery -Times 1 -Exactly
            Should -Invoke Save-BmcInitialConfig -Times 1 -Exactly
        }

        It 'Does not run Nexus discovery when the config file already exists' {
            Mock Test-Path { return $true } -ParameterFilter { $LiteralPath -eq $ConfigFilePath }
            Mock Get-BmcPacUrlFromRegistry { return 'http://pac.corp.local/proxy.pac' }
            Mock Test-BmcPacEndpoint { return $false }
            Mock Enable-BmcDirectAccess {}

            Start-BmcOrchestration -LocalPort 3128

            Should -Invoke Get-BmcNexusDiscovery -Times 0 -Exactly
        }

        It 'Skips active Nexus discovery (no PAC) but still writes a placeholder config' {
            Mock Test-Path { return $false } -ParameterFilter { $LiteralPath -eq $ConfigFilePath }
            Mock Get-BmcPacUrlFromRegistry { return $null }
            Mock Enable-BmcDirectAccess {}

            Start-BmcOrchestration -LocalPort 3128

            # No PAC => discovery is not attempted, but a template config is still materialised.
            Should -Invoke Get-BmcNexusDiscovery -Times 0 -Exactly
            Should -Invoke Save-BmcInitialConfig -Times 1 -Exactly
        }
    }
}
