#Requires -Version 5.1

<#PSScriptInfo

.VERSION 4.0.1
.AUTHOR Yorga Babuscan
.COMPANYNAME Yorga Babuscan
.COPYRIGHT (c) Yorga Babuscan <yorgabr@gmail.com>. All rights reserved.
.TAGS proxy px pac corporate network windows scoop git npm uv nexus
.LICENSEURI https://github.com/yorgabr/BusterMyConnection/blob/main/LICENSE
.PROJECTURI https://github.com/yorgabr/BusterMyConnection
.ICONURI
.EXTERNALMODULEDEPENDENCIES
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
#>

<#
.SYNOPSIS
    BusterMyConnection (bmc) - Self-healing Px Proxy orchestrator for Windows.

.DESCRIPTION
    BusterMyConnection (bmc) is an orchestration layer designed to absorb corporate network instability on Windows environments.
    Instead of relying on rigid NTLM credentials or legacy proxy helpers like CNTLM, bmc integrates with Px Proxy—a modern HTTP proxy with automatic Windows Single Sign-On (SSO), Kerberos, NTLM, and PAC file evaluation support.

    Core Capabilities & Architecture:
    1. Registry-based PAC Discovery.
    2. Upstream health checks & endpoint validation.
    3. Automated scoop provisioning.
    4. Zero-config command line execution.
    5. Graceful fallback (direct access mode).
    6. State persistence & environmental symmetry.
    7. Scenario-aware tool reconfiguration (Scoop, Git, npm, uv) and Nexus mirror selection.
    8. First-run Nexus auto-discovery (inherits from existing npm/pip/uv config; interactive
       fallback with Sonatype Nexus REST API introspection).

.PARAMETER Status
    Reports the current scenario, Px Proxy status and the related proxy/Nexus environment
    variables, then exits without changing anything. The legacy positional form `bmc status`
    is still accepted.

.PARAMETER JustCheck
    Executes in read-only diagnostic mode. Never creates or mutates the configuration file.

.PARAMETER DotSourceOnly
    Exits execution immediately after loading function definitions into session scope.
    Used for unit testing with Pester.

.PARAMETER Port
    Specifies the local listening port for Px Proxy. Default is 3128.

.PARAMETER LogLevel
    Specifies the --log level passed to Px Proxy. Default is 4.

.PARAMETER IdleSeconds
    Specifies the --idle timeout in seconds passed to Px Proxy. Default is 600.

.PARAMETER SockTimeoutSeconds
    Specifies the --socktimeout value in seconds passed to Px Proxy. Default is 600.

.PARAMETER Scenario
    Skips network detection and applies a scenario directly:
    - Office: starts Px with the registry PAC (even if the PAC endpoint does not answer), routes
      the tools through it and points uv/pip/npm at the corporate Nexus.
    - Home: clears every proxy setting and points uv/pip/npm at the public indexes (PyPI and the
      npm registry), because the corporate Nexus is reachable only from the office.
    Omit it for automatic detection (which can also report Vpn).

.PARAMETER SkipToolCheck
    Skips the post-configuration access check of Git, Scoop, npm and uv.

.PARAMETER ConfigPath
    Path to the bmc JSON configuration file. Defaults to %LOCALAPPDATA%\bmc\bmc.config.json.
    When absent, the built-in template config (Get-BmcTemplateConfig) is used, and on the first
    orchestration run bmc attempts to auto-discover the corporate Nexus and materialise the file.

.PARAMETER Version
    Prints the bmc version and exits without touching the system.

.PARAMETER Help
    Prints the full help (same content as Get-Help) and exits.

.EXAMPLE
    bmc

.EXAMPLE
    bmc -Status

.EXAMPLE
    bmc -Scenario Home

.EXAMPLE
    bmc -JustCheck

.EXAMPLE
    bmc -Debug

    Runs the normal orchestration with DEBUG tracing: environment, parsed configuration, scenario
    detection evidence, every external command with its exit code, and the exact configuration
    (binary, arguments, effective values and where each came from) passed to Px Proxy.

.EXAMPLE
    bmc -Status -Debug

.EXAMPLE
    bmc -Debug *> "$env:TEMP\bmc-debug.log"

    Saves the whole run, DEBUG lines included, to a file (Write-Host output travels on the
    information stream, which *> redirects).

.NOTES
    DEBUG tracing uses the PowerShell common parameter -Debug (or $DebugPreference = 'Continue'
    in the calling session). Lines are prefixed with [DEBUG], a wall-clock timestamp and the
    milliseconds elapsed since the run started. Tracing never changes the behavior of the run.
    Secrets are redacted before printing (in every bmc message, not only DEBUG): credentials
    embedded in URLs (scheme://user:pass@host) and values that follow password, token, secret,
    apikey or authorization. In Windows PowerShell 5.1, -Debug would also make every cmdlet
    prompt (Inquire) on its own debug messages; bmc turns that off and uses the flag only for
    its own tracing.

    Package indexes: in Office bmc sets UV_DEFAULT_INDEX and PIP_INDEX_URL to the Nexus URLs;
    everywhere else it sets them to the public indexes (publicIndex.* in the config). Both are
    written to the current process and to the user environment (HKCU\Environment), so terminals
    opened afterwards inherit them. Environment variables take precedence over uv.toml and pip.ini,
    so a Nexus index kept in %APPDATA%\uv\uv.toml no longer applies at home; uv.toml itself is
    never modified. npm gets an explicit `registry` in the user .npmrc.

    Parameter names follow PowerShell conventions. Compatibility form still accepted:
    `bmc status` for -Status.
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    # Legacy positional subcommand (`bmc status`), kept for compatibility and hidden from
    # completion. -Status is the documented form.
    [Parameter(Position = 0, DontShow = $true)]
    [ValidateSet('status')]
    [string] $Command,

    # Read-only status report.
    [switch] $Status,

    # Read-only diagnostic mode. Alias -Check mirrors the common POSIX intent of a dry inspection.
    [Alias('Check')]
    [switch] $JustCheck,

    # Testing hook; no public alias on purpose (internal contract with the Pester suite).
    [switch] $DotSourceOnly,

    # Local Px listening port. -p is the conventional one-letter alias for a port.
    [Alias('p')]
    [int] $Port = 3128,

    # Px Proxy CLI runtime flags.
    [int] $LogLevel = 4,

    [int] $IdleSeconds = 600,

    [int] $SockTimeoutSeconds = 600,

    # Forced scenario; omit for automatic detection.
    [ValidateSet('Office', 'Home')]
    [string] $Scenario,

    # Explicit config path override. -c is the conventional one-letter alias for a config file.
    [Alias('c')]
    [string] $ConfigPath,

    [switch] $SkipToolCheck,

    # -v is the near-universal short form for a version query.
    [Alias('v')]
    [switch] $Version,

    # -h and -? are the near-universal short forms for a help query.
    [Alias('h', '?')]
    [switch] $Help
)

# Global Constants & Paths
$SCRIPT_VERSION = '4.0.1'
$BmcAppDataPath = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'bmc'
$StateFilePath   = Join-Path -Path $BmcAppDataPath -ChildPath 'state.json'
$ConfigFilePath  = Join-Path -Path $BmcAppDataPath -ChildPath 'bmc.config.json'
$RegSettingsKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'

# Console Logging Output Helpers
function Out-Info {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
    param([string] $Message)
    Write-Host "[INFO] $(Hide-BmcSecret -Text $Message)" -ForegroundColor Cyan
}

function Out-Warn {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
    param([string] $Message)
    Write-Host "[WARN] $(Hide-BmcSecret -Text $Message)" -ForegroundColor Yellow
}

function Out-Err {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
    param([string] $Message)
    Write-Host "[ERROR] $(Hide-BmcSecret -Text $Message)" -ForegroundColor Red
}

function Out-Succ {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
    param([string] $Message)
    Write-Host "[SUCCESS] $(Hide-BmcSecret -Text $Message)" -ForegroundColor Green
}

# --- DEBUG tracing (enabled with the common parameter -Debug) -----------------
# State lives in script scope and is changed only through Set-BmcDebugMode, so tests and the
# entrypoint share one switch. Every Out-Debug call is a no-op while the switch is off, so the
# tracing never alters behavior or cost of a normal run.
$script:BmcDebugEnabled = $false
$script:BmcDebugClock   = [System.Diagnostics.Stopwatch]::StartNew()

function Set-BmcDebugMode {
    <#
    .SYNOPSIS
        Turns bmc DEBUG tracing on or off and restarts the elapsed-time clock when turning it on.
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([bool] $Enabled)

    $script:BmcDebugEnabled = $Enabled
    if ($Enabled) {
        $script:BmcDebugClock = [System.Diagnostics.Stopwatch]::StartNew()
    }
}

function Test-BmcDebugMode {
    <#
    .SYNOPSIS
        Returns $true when DEBUG tracing is on. Use it to guard work that only exists to be traced.
    #>
    return [bool]$script:BmcDebugEnabled
}

function Hide-BmcSecret {
    <#
    .SYNOPSIS
        Redacts credentials from a text before it is traced.
    .DESCRIPTION
        - scheme://user:pass@host  becomes  scheme://***:***@host
        - scheme://token@host      becomes  scheme://***@host
        - password=..., token: ..., secret=..., apikey=..., authorization=... keep the key and
          mask the value that follows it.
        It is a safety net for diagnostics, not a guarantee: do not feed it free-form secrets.
    #>
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string] $Text
    )

    if ([string]::IsNullOrEmpty($Text)) {
        return $Text
    }

    $result = [regex]::Replace($Text, '(?i)(\b[a-z][a-z0-9+.\-]*://)([^/\s:@]+):([^/\s@]*)@', '${1}***:***@')
    $result = [regex]::Replace($result, '(?i)(\b[a-z][a-z0-9+.\-]*://)([^/\s:@]+)@', '${1}***@')
    # Authorization headers carry a scheme word before the secret (Bearer/Basic/Negotiate/NTLM).
    $result = [regex]::Replace($result, '(?i)(authorization\s*[=:]\s*)(?:(?:bearer|basic|negotiate|ntlm)\s+)?\S+', '${1}***')
    # The name part may carry a prefix or suffix (PX_PASSWORD=..., db-token: ...), so it is captured whole.
    $result = [regex]::Replace($result, '(?i)([A-Za-z0-9_.\-]*(?:password|passwd|pwd|token|secret|api[_-]?key|authorization)[A-Za-z0-9_.\-]*)(\s*[=:]\s*)(\S+)', '${1}${2}***')
    return $result
}

function Out-Debug {
    <#
    .SYNOPSIS
        Writes one DEBUG trace line: [DEBUG] HH:mm:ss.fff (+elapsed ms) message. Secrets are redacted.
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
    param([string] $Message)

    if (-not $script:BmcDebugEnabled) {
        return
    }

    $stamp   = (Get-Date).ToString('HH:mm:ss.fff')
    $elapsed = $script:BmcDebugClock.ElapsedMilliseconds
    Write-Host ("[DEBUG] {0} (+{1}ms) {2}" -f $stamp, $elapsed, (Hide-BmcSecret -Text $Message)) -ForegroundColor DarkGray
}

function Get-BmcFlatProperty {
    <#
    .SYNOPSIS
        Flattens an object tree into 'a.b.c = value' lines (lists become [x, y]), for config dumps.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $InputObject,

        [string] $Prefix = ''
    )

    foreach ($property in $InputObject.PSObject.Properties) {
        $name  = if ($Prefix) { "$Prefix.$($property.Name)" } else { $property.Name }
        $value = $property.Value

        if ($null -ne $value -and $value -is [System.Management.Automation.PSCustomObject]) {
            Get-BmcFlatProperty -InputObject $value -Prefix $name
        }
        elseif ($null -ne $value -and $value -is [System.Collections.IEnumerable] -and $value -isnot [string]) {
            '{0} = [{1}]' -f $name, ((@($value) | ForEach-Object { "$_" }) -join ', ')
        }
        else {
            '{0} = {1}' -f $name, $value
        }
    }
}

function Write-BmcConfigDebug {
    <#
    .SYNOPSIS
        Traces every effective configuration key (one line per key) with the source it came from.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $Config,

        [string] $Source = 'unknown'
    )

    if (-not (Test-BmcDebugMode)) { return }

    Out-Debug "Effective configuration (source: $Source):"
    foreach ($line in @(Get-BmcFlatProperty -InputObject $Config)) {
        Out-Debug "  $line"
    }
}

function Write-BmcStartupDebug {
    <#
    .SYNOPSIS
        Traces the execution environment once at startup (versions, host, user, parameters).
    #>
    param(
        [System.Collections.IDictionary] $BoundParameter
    )

    if (-not (Test-BmcDebugMode)) { return }

    Out-Debug "bmc version: $SCRIPT_VERSION"
    Out-Debug "Script path: $PSCommandPath"
    $clr = if ($PSVersionTable.CLRVersion) { ", CLR $($PSVersionTable.CLRVersion)" } else { '' }
    Out-Debug "PowerShell: $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))$clr"
    Out-Debug "OS: $([Environment]::OSVersion.VersionString), 64-bit process: $([Environment]::Is64BitProcess)"
    Out-Debug "User: $env:USERDOMAIN\$env:USERNAME on $env:COMPUTERNAME; current directory: $((Get-Location).Path)"
    Out-Debug "Host: $($Host.Name) $($Host.Version); user interactive: $([Environment]::UserInteractive)"
    try {
        Out-Debug "Execution policy (effective): $(Get-ExecutionPolicy)"
    }
    catch {
        Out-Debug "Execution policy: unavailable ($($_.Exception.Message))"
    }
    Out-Debug "Data folder: $BmcAppDataPath"
    Out-Debug "Default config path: $ConfigFilePath"
    Out-Debug "State file path: $StateFilePath"

    if ($BoundParameter -and $BoundParameter.Count -gt 0) {
        $pairs = foreach ($key in $BoundParameter.Keys) {
            $value = $BoundParameter[$key]
            if ($value -is [System.Management.Automation.SwitchParameter]) { $value = $value.IsPresent }
            "$key=$value"
        }
        Out-Debug "Bound parameters: $($pairs -join '; ')"
    }
    else {
        Out-Debug "Bound parameters: (none)"
    }

    foreach ($name in 'HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy', 'https_proxy', 'ALL_PROXY', 'NO_PROXY', 'UV_DEFAULT_INDEX', 'UV_INDEX_URL', 'PIP_INDEX_URL') {
        $value = [Environment]::GetEnvironmentVariable($name, 'Process')
        if ($value) { Out-Debug "Process env at start: $name=$value" }
    }
}

# Configuration Template Provider
function Get-BmcTemplateConfig {
    <#
    .SYNOPSIS
        Returns the canonical configuration template as an ordered hashtable, consumed by the build
        pipeline to emit bmc.config.sample.json.
    .DESCRIPTION
        Uses [ordered] to guarantee deterministic key ordering in the serialized JSON artifact.
        The placeholder domain is the IANA-reserved example.com so it never collides with a real
        corporate suffix while still signalling that the user must customise it.
    #>
    return [ordered]@{
        detection = [ordered]@{
            vpnAdapterPattern      = 'F5|BIG-IP'
            officeDnsSuffixPattern = '(^|\.)corp\.example\.com$'
            pacProbe               = $true
        }
        scenarios = [ordered]@{
            Office = [ordered]@{ proxy = 'auto'; nexus = $true }
            # The corporate Nexus answers only on the office network.
            Vpn    = [ordered]@{ proxy = 'auto'; nexus = $false }
            Home   = [ordered]@{ proxy = 'none'; nexus = $false }
        }
        proxy = [ordered]@{
            overrideUrl        = 'http://127.0.0.1:3128'
            noProxy            = 'localhost,127.0.0.1,.corp.example.com'
            logLevel           = 4
            idleSeconds        = 600
            sockTimeoutSeconds = 600
        }
        nexus = [ordered]@{
            pypiIndexUrl   = 'https://nexus.corp.example.com/repository/pypi-group/simple'
            npmRegistryUrl = 'https://nexus.corp.example.com/repository/npm-group/'
        }
        # Used whenever Nexus is off. These are the tools' own defaults, set explicitly so they
        # override a Nexus index persisted in uv.toml, pip.ini or a global .npmrc.
        publicIndex = [ordered]@{
            pypiIndexUrl   = 'https://pypi.org/simple'
            npmRegistryUrl = 'https://registry.npmjs.org/'
        }
        git = [ordered]@{
            useCurrentUserCredentials = $true
        }
        probes = [ordered]@{
            git   = 'https://github.com/octocat/Hello-World.git'
            scoop = 'https://github.com'
            # Project page requested from the active PyPI index (PEP 503: <index>/<project>/).
            pypiPackage = 'pip'
        }
        tools = @('Git', 'Scoop', 'Uv', 'Npm', 'Environment')
    }
}

# Configuration Loader
function Get-BmcConfig {
    <#
    .SYNOPSIS
        Loads the bmc JSON configuration file, falling back to the built-in template when the file
        is absent or unreadable. Always returns a PSCustomObject with the canonical topology.
    #>
    param(
        [string] $Path = $ConfigFilePath
    )

    Out-Debug "Config: requested path '$Path'"

    if ($Path -and (Test-Path -LiteralPath $Path)) {
        try {
            $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
            $loaded = ($raw | ConvertFrom-Json)
            Write-BmcConfigDebug -Config $loaded -Source "file $Path ($($raw.Length) chars)"
            return $loaded
        }
        catch {
            Out-Warn "Failed to parse config file ($Path): $_. Falling back to built-in template."
            Out-Debug "Config parse failure: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
        }
    }
    else {
        Out-Debug "Config: file not found; using the built-in template."
    }

    # Normalize the ordered hashtable template into a PSCustomObject for uniform property access.
    $template = (Get-BmcTemplateConfig | ConvertTo-Json -Depth 6 | ConvertFrom-Json)
    Write-BmcConfigDebug -Config $template -Source 'built-in template'
    return $template
}

# --- Nexus Auto-Discovery (first-run) ---------------------------------------

function Get-BmcToolConfigValue {
    <#
    .SYNOPSIS
        Mockable seam that captures stdout from a tool's configuration query (e.g.
        'npm config get registry', 'pip config list') and returns the output lines.
    .DESCRIPTION
        Unlike Invoke-BmcCli, which discards output and returns only the exit code, this seam
        RETURNS the captured stdout. It exists as its own PowerShell function so Pester can mock it
        reliably: native executables (npm.cmd, pip.exe) cannot be mocked directly, so routing every
        config read through here keeps the discovery logic fully testable without ever running the
        real tools during the suite.

        stderr is redirected to $null and $ErrorActionPreference is forced to 'Continue' so a tool
        writing diagnostics to stderr never turns into a terminating error under a strict caller.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $Tool,
        [string[]] $Arguments = @()
    )

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        Out-Debug "Tool config read: $Tool $($Arguments -join ' ')"
        $output = & $Tool @Arguments 2>$null
        $lines = @($output | Where-Object { $_ })
        Out-Debug "Tool config read: $Tool returned $($lines.Count) line(s): $($lines -join ' | ')"
        return $lines
    }
    catch {
        Out-Debug "Tool config read: $Tool failed: $($_.Exception.Message)"
        return @()
    }
    finally {
        $ErrorActionPreference = $previous
    }
}

function Test-BmcIsNexusUrl {
    <#
    .SYNOPSIS
        Strict signature test: returns $true only for URLs that look like a Sonatype Nexus
        repository endpoint (path contains /repository/ or /nexus/). Public registries such as
        registry.npmjs.org and pypi.org, as well as localhost, are rejected.
    #>
    param([string] $Url)

    if ([string]::IsNullOrWhiteSpace($Url)) { return $false }

    # Reject the well-known public indexes and loopback outright.
    if ($Url -match 'registry\.npmjs\.org|(^|\.)pypi\.org|127\.0\.0\.1|localhost') { return $false }

    # Require the Sonatype path signature so we never persist an unrelated mirror.
    return [bool]($Url -match '/repository/|/nexus/')
}

function Get-BmcNexusBaseUrl {
    <#
    .SYNOPSIS
        Derives the Nexus application base URL from a repository URL by cutting at the '/repository/'
        token. This preserves any servlet context prefix (e.g. '/nexus'), so the REST API can be
        reached at '{base}/service/rest/v1/...'.
    .EXAMPLE
        http://host:8180/nexus/repository/npm-group/  ->  http://host:8180/nexus
        https://host/repository/pypi-group/simple     ->  https://host
    #>
    param([Parameter(Mandatory = $true)][string] $RepositoryUrl)

    $idx = $RepositoryUrl.IndexOf('/repository/', [System.StringComparison]::OrdinalIgnoreCase)
    if ($idx -lt 0) {
        # No '/repository/' token: treat the input as already being the base (strip trailing slash).
        return $RepositoryUrl.TrimEnd('/')
    }
    return $RepositoryUrl.Substring(0, $idx)
}

function Invoke-BmcNexusApi {
    <#
    .SYNOPSIS
        Issues a direct (NO_PROXY) GET against the Nexus REST API and returns the parsed JSON, or
        $null on any failure. Corporate Nexus is whitelisted (NO_PROXY), so the request must never
        traverse the local Px proxy.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $Uri,
        [int] $TimeoutSeconds = 5
    )

    Out-Debug "Nexus API: GET $Uri (direct, timeout ${TimeoutSeconds}s, default credentials)"
    try {
        # Match Test-BmcHttpAccess: force TLS 1.2 on the .NET Framework stack behind PS 5.1.
        [System.Net.ServicePointManager]::SecurityProtocol =
            [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

        $request = [System.Net.WebRequest]::Create($Uri)
        $request.Method  = 'GET'
        $request.Timeout = $TimeoutSeconds * 1000
        # Whitelisted host: go direct, bypassing any system/Px proxy.
        $request.Proxy   = $null
        $request.UseDefaultCredentials = $true

        $response = $request.GetResponse()
        # Read the status before Close(): a disposed HttpWebResponse throws on StatusCode.
        $statusCode = [int]$response.StatusCode
        try {
            $stream = $response.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream)
            $body   = $reader.ReadToEnd()
            $reader.Close()
        }
        finally {
            $response.Close()
        }

        Out-Debug "Nexus API: $Uri answered HTTP $statusCode, $($body.Length) char(s)"
        if ([string]::IsNullOrWhiteSpace($body)) { return $true }  # 200 with empty body (status probe)
        return ($body | ConvertFrom-Json)
    }
    catch {
        Out-Debug "Nexus API: $Uri failed: $($_.Exception.GetType().Name): $($_.Exception.Message)"
        return $null
    }
}

function Resolve-BmcNexusRepository {
    <#
    .SYNOPSIS
        Introspects a Nexus instance via its REST API and returns the preferred pypi index URL and
        npm registry URL, or $null when the host is not a reachable/healthy Nexus.
    .DESCRIPTION
        1. Validates the instance with GET {base}/service/rest/v1/status (expects a 200).
        2. Lists repositories with GET {base}/service/rest/v1/repositories.
        3. Selects, per format, by priority group > proxy > hosted; ties broken by the first entry
           after an ordinal sort on the repository name (deterministic).
        4. Builds usage URLs: {base}/repository/{name}/simple (pypi) and {base}/repository/{name}/ (npm).
    #>
    param(
        [Parameter(Mandatory = $true)][string] $BaseUrl,
        [int] $TimeoutSeconds = 5
    )

    $base = $BaseUrl.TrimEnd('/')
    Out-Debug "Nexus introspection: base URL '$base'"

    # 1. Health probe: a non-$null return means the status endpoint answered 200.
    $status = Invoke-BmcNexusApi -Uri "$base/service/rest/v1/status" -TimeoutSeconds $TimeoutSeconds
    if ($null -eq $status) {
        return $null
    }

    # 2. Enumerate repositories.
    $repos = Invoke-BmcNexusApi -Uri "$base/service/rest/v1/repositories" -TimeoutSeconds $TimeoutSeconds
    if ($null -eq $repos -or $repos -isnot [System.Array]) {
        return $null
    }

    # Rank maps the Nexus repository 'type' to a selection priority (higher wins).
    $rank = @{ 'group' = 3; 'proxy' = 2; 'hosted' = 1 }

    $pick = {
        param($Format)
        $candidates = @($repos | Where-Object { $_.format -eq $Format })
        if ($candidates.Count -eq 0) { return $null }
        # Order by priority desc, then by name asc for a deterministic tie-break.
        $best = $candidates |
            Sort-Object -Property @{ Expression = { $rank[$_.type] }; Descending = $true },
                                  @{ Expression = { $_.name }; Descending = $false } |
            Select-Object -First 1
        return $best.name
    }

    $pypiRepo = & $pick 'pypi'
    $npmRepo  = & $pick 'npm'

    Out-Debug "Nexus introspection: $(@($repos).Count) repositories listed; picked pypi='$pypiRepo', npm='$npmRepo'"

    if (-not $pypiRepo -and -not $npmRepo) {
        return $null
    }

    return [PSCustomObject]@{
        PypiIndexUrl   = if ($pypiRepo) { "$base/repository/$pypiRepo/simple" } else { $null }
        NpmRegistryUrl = if ($npmRepo)  { "$base/repository/$npmRepo/" }        else { $null }
    }
}

function Get-BmcInheritedNexus {
    <#
    .SYNOPSIS
        Primary discovery: reads npm/pip/uv configuration and returns any corporate Nexus URLs that
        pass the strict Sonatype signature test. Returns an object with PypiIndexUrl/NpmRegistryUrl
        (either may be $null when not found).
    .DESCRIPTION
        All tool reads go through the mockable Get-BmcToolConfigValue seam so the suite never runs
        the real npm/pip and never inherits the developer machine's live corporate configuration.
    #>
    $pypi = $null
    $npm  = $null

    # --- npm registry ---
    if (Get-Command -Name 'npm' -ErrorAction SilentlyContinue) {
        $value = (Get-BmcToolConfigValue -Tool 'npm' -Arguments @('config', 'get', 'registry') | Select-Object -First 1)
        if ($value) { $value = $value.Trim() }
        $isNexus = Test-BmcIsNexusUrl -Url $value
        Out-Debug "Nexus inheritance: npm registry '$value' -> Nexus signature: $isNexus"
        if ($isNexus) { $npm = $value }
    }

    # --- uv / pip index (environment variables take precedence) ---
    foreach ($var in @('UV_DEFAULT_INDEX', 'UV_INDEX_URL', 'PIP_INDEX_URL')) {
        $candidate = [Environment]::GetEnvironmentVariable($var, 'Process')
        Out-Debug "Nexus inheritance: env $var = '$candidate'"
        if (Test-BmcIsNexusUrl -Url $candidate) { $pypi = $candidate.Trim(); break }
    }

    # --- pip config list (fallback when the env vars are unset) ---
    if (-not $pypi -and (Get-Command -Name 'pip' -ErrorAction SilentlyContinue)) {
        $lines = Get-BmcToolConfigValue -Tool 'pip' -Arguments @('config', 'list')
        foreach ($line in $lines) {
            # Expected form: global.index-url='http://nexus.../simple'
            if ($line -match "index-url\s*=\s*'?`"?([^'`"]+)'?`"?") {
                $candidate = $Matches[1].Trim()
                if (Test-BmcIsNexusUrl -Url $candidate) { $pypi = $candidate; break }
            }
        }
    }

    return [PSCustomObject]@{ PypiIndexUrl = $pypi; NpmRegistryUrl = $npm }
}

function Get-BmcNexusDiscovery {
    <#
    .SYNOPSIS
        Resolves the corporate Nexus pypi/npm URLs on first run, without a config file present.
    .DESCRIPTION
        Strategy (in order):
          1. Inherit from existing npm/pip/uv config (strict Sonatype signature).
          2. If a base host is known but a format is missing, complete it via REST introspection
             (Resolve-BmcNexusRepository), direct/NO_PROXY.
          3. Interactive fallback (only when the host is interactive): ask for the Nexus base URL;
             a full /repository/ URL is used as-is, otherwise introspect the base. If introspection
             fails, prompt for the full pypi and npm URLs (option A).
        Returns an object with PypiIndexUrl and NpmRegistryUrl; either may remain $null, in which
        case the caller keeps the template placeholders and warns.
    .PARAMETER Interactive
        Overridable gate for testing; defaults to [Environment]::UserInteractive.
    #>
    param(
        [bool] $Interactive = [Environment]::UserInteractive
    )

    # 1. Primary: inherit from tool configuration.
    $inherited = Get-BmcInheritedNexus
    $pypi = $inherited.PypiIndexUrl
    $npm  = $inherited.NpmRegistryUrl

    if ($pypi -and $npm) {
        Out-Succ "Nexus auto-discovered from existing tool configuration."
        return [PSCustomObject]@{ PypiIndexUrl = $pypi; NpmRegistryUrl = $npm }
    }

    # 2. Partial inheritance: complete the missing format via REST introspection on the known base.
    if ($pypi -or $npm) {
        $knownUrl = if ($npm) { $npm } else { $pypi }
        $base = Get-BmcNexusBaseUrl -RepositoryUrl $knownUrl
        Out-Info "Completing Nexus discovery via REST introspection at $base ..."
        $resolved = Resolve-BmcNexusRepository -BaseUrl $base
        if ($resolved) {
            if (-not $pypi -and $resolved.PypiIndexUrl)   { $pypi = $resolved.PypiIndexUrl }
            if (-not $npm  -and $resolved.NpmRegistryUrl) { $npm  = $resolved.NpmRegistryUrl }
        }
        if ($pypi -and $npm) {
            Out-Succ "Nexus auto-discovered (inheritance + REST introspection)."
            return [PSCustomObject]@{ PypiIndexUrl = $pypi; NpmRegistryUrl = $npm }
        }
    }

    # 3. Interactive fallback.
    if (-not $Interactive) {
        Out-Warn "Nexus could not be auto-discovered and the session is non-interactive."
        return [PSCustomObject]@{ PypiIndexUrl = $pypi; NpmRegistryUrl = $npm }
    }

    Out-Info "Nexus not found automatically. Enter the corporate Nexus base URL (blank to skip):"
    $answer = (Read-Host -Prompt 'Nexus base URL')
    if ([string]::IsNullOrWhiteSpace($answer)) {
        Out-Warn "No Nexus URL provided; keeping placeholders."
        return [PSCustomObject]@{ PypiIndexUrl = $pypi; NpmRegistryUrl = $npm }
    }
    $answer = $answer.Trim()

    # If the user pasted a full repository URL, use it directly for its matching format.
    if ($answer -match '/repository/') {
        if ($answer -match '/repository/[^/]*pypi' -or $answer -match 'simple') { $pypi = $answer }
        else { $npm = $answer }
    }

    # Introspect the base to fill whatever is still missing.
    if (-not ($pypi -and $npm)) {
        $base = Get-BmcNexusBaseUrl -RepositoryUrl $answer
        $resolved = Resolve-BmcNexusRepository -BaseUrl $base
        if ($resolved) {
            if (-not $pypi -and $resolved.PypiIndexUrl)   { $pypi = $resolved.PypiIndexUrl }
            if (-not $npm  -and $resolved.NpmRegistryUrl) { $npm  = $resolved.NpmRegistryUrl }
        }
    }

    # Option A: if introspection could not complete, ask for the full URLs explicitly.
    if (-not $pypi) {
        $p = (Read-Host -Prompt 'Full Nexus PyPI index URL (blank to skip)')
        if (-not [string]::IsNullOrWhiteSpace($p)) { $pypi = $p.Trim() }
    }
    if (-not $npm) {
        $n = (Read-Host -Prompt 'Full Nexus npm registry URL (blank to skip)')
        if (-not [string]::IsNullOrWhiteSpace($n)) { $npm = $n.Trim() }
    }

    if ($pypi -or $npm) {
        Out-Succ "Nexus configured from interactive input."
    } else {
        Out-Warn "Nexus still unresolved; keeping placeholders."
    }
    return [PSCustomObject]@{ PypiIndexUrl = $pypi; NpmRegistryUrl = $npm }
}

function Save-BmcInitialConfig {
    <#
    .SYNOPSIS
        Materialises the first %LOCALAPPDATA%\bmc\bmc.config.json from the template, overlaying the
        discovered Nexus URLs (when present). Writes UTF-8 without BOM, matching the state file.
    #>
    param(
        [Parameter(Mandatory = $true)] $Discovery,
        [string] $Path = $ConfigFilePath
    )

    $config = Get-BmcTemplateConfig
    if ($Discovery.PypiIndexUrl)   { $config.nexus.pypiIndexUrl   = $Discovery.PypiIndexUrl }
    if ($Discovery.NpmRegistryUrl) { $config.nexus.npmRegistryUrl = $Discovery.NpmRegistryUrl }

    $dir = Split-Path -Path $Path -Parent
    $resolvedDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($dir)
    if (-not (Test-Path -LiteralPath $resolvedDir)) {
        $null = New-Item -ItemType Directory -Path $resolvedDir -Force
    }

    $json = $config | ConvertTo-Json -Depth 6
    $resolvedPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    [System.IO.File]::WriteAllText($resolvedPath, $json + "`r`n", (New-Object System.Text.UTF8Encoding($false)))

    if ($Discovery.PypiIndexUrl -and $Discovery.NpmRegistryUrl) {
        Out-Succ "Wrote initial configuration with auto-discovered Nexus to: $Path"
    } else {
        Out-Warn "Wrote initial configuration to $Path with placeholder Nexus URLs. Edit the 'nexus' block with your corporate Nexus (pypiIndexUrl, npmRegistryUrl)."
    }
}

# Scenario Detection (Office / Vpn / Home)
function Get-BmcScenario {
    <#
    .SYNOPSIS
        Determines the active network scenario using the detection patterns in the config:
        - 'Vpn'    when an active network adapter matches detection.vpnAdapterPattern.
        - 'Office' when a connection-specific DNS suffix matches detection.officeDnsSuffixPattern.
        - 'Office' when no pattern matched but the corporate PAC endpoint (from the registry) is
          reachable without any proxy: that server is only reachable from inside the corporate
          network, so reaching it is strong evidence of being on it. Disable it with
          detection.pacProbe = false.
        - 'Home'   otherwise.
    .PARAMETER PacUrl
        PAC URL found in the registry. Optional; enables the reachability-based Office detection.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $Config,

        [string] $PacUrl
    )

    $vpnPattern    = $Config.detection.vpnAdapterPattern
    $officePattern = $Config.detection.officeDnsSuffixPattern

    Out-Debug "Scenario detection: vpnAdapterPattern='$vpnPattern', officeDnsSuffixPattern='$officePattern', pacProbe=$($Config.detection.pacProbe), PAC URL='$PacUrl'"

    # 1. VPN detection: inspect active adapter interface descriptions.
    if ($vpnPattern) {
        try {
            $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue |
                Where-Object { $_.Status -eq 'Up' })
            Out-Debug "Scenario detection [1/3 VPN]: $($adapters.Count) active adapter(s)"
            foreach ($adapter in $adapters) {
                $matched = ($adapter.InterfaceDescription -match $vpnPattern -or $adapter.Name -match $vpnPattern)
                Out-Debug "  adapter '$($adapter.Name)' / '$($adapter.InterfaceDescription)' -> matches VPN pattern: $matched"
                if ($matched) {
                    Out-Debug "Scenario decision: Vpn (adapter '$($adapter.Name)' matched '$vpnPattern')"
                    return 'Vpn'
                }
            }
        }
        catch {
            Out-Warn "VPN adapter detection failed: $_"
        }
    }

    # 2. Office detection: inspect connection-specific DNS suffixes.
    if ($officePattern) {
        # The shipped template uses the reserved example.com domain as a placeholder. Warn the user
        # that it cannot match a real corporate network until they replace it. The test is a literal
        # wildcard (-like), NOT a regex: the pattern itself contains regex escapes ('\.'), so a
        # regex -match of 'example\.com' would look for 'example' + one literal dot + 'com' and miss
        # the escaped 'example\.com' present in the stored pattern. '*example*' is unambiguous.
        if ($officePattern -like '*example*') {
            Out-Warn "detection.officeDnsSuffixPattern still holds the template placeholder ($officePattern); it cannot match your real network. Set the real DNS suffix in your bmc config."
        }
        try {
            $suffixes = @((Get-DnsClient -ErrorAction SilentlyContinue).ConnectionSpecificSuffix |
                Where-Object { $_ })
            Out-Debug "Scenario detection [2/3 Office DNS]: suffix(es) seen: $($suffixes -join ', ')"
            foreach ($suffix in $suffixes) {
                $matched = ($suffix -match $officePattern)
                Out-Debug "  DNS suffix '$suffix' -> matches office pattern: $matched"
                if ($matched) {
                    Out-Debug "Scenario decision: Office (DNS suffix '$suffix' matched '$officePattern')"
                    return 'Office'
                }
            }
        }
        catch {
            Out-Warn "Office DNS suffix detection failed: $_"
        }
    }

    # 3. Office detection by PAC reachability (works even when no DNS suffix pattern is configured).
    if ($PacUrl -and ($Config.detection.pacProbe -ne $false)) {
        $pacReachable = Test-BmcPacEndpoint -PacUrl $PacUrl -TimeoutSeconds 3
        Out-Debug "Scenario detection [3/3 PAC probe]: $PacUrl reachable without proxy: $pacReachable"
        if ($pacReachable) {
            Out-Info "Corporate PAC endpoint is reachable without proxy: assuming the corporate network."
            Out-Debug "Scenario decision: Office (PAC endpoint reachable without proxy)"
            return 'Office'
        }
    }
    else {
        Out-Debug "Scenario detection [3/3 PAC probe]: skipped (PAC URL empty or detection.pacProbe = false)"
    }

    Out-Debug "Scenario decision: Home (no VPN adapter, no DNS suffix match, no PAC evidence)"
    return 'Home'
}

# Native CLI Invocation Wrapper
function Invoke-BmcCli {
    <#
    .SYNOPSIS
        Single seam for every external CLI call (scoop, git, npm). Returns the process exit code.
    .DESCRIPTION
        Keeping native calls in one function makes them reliably mockable in Pester (mocking
        executables and shims directly let the real scoop/git run during the test suite).

        Native tools such as `scoop config` and `npm config set` print confirmation lines
        ("'proxy' has been set to '127.0.0.1:3128'") straight to the host output stream, not to
        the pipeline. Capturing only the function return value therefore let those lines pollute
        the terminal and the build transcript. Redirecting every stream (*>&1) into a discarded
        variable keeps the console clean while the exit code remains the single source of truth.

        Windows PowerShell 5.1 detail: with the merged stream the native stderr lines become
        ErrorRecord objects, and $ErrorActionPreference = 'Stop' turns the first one into a
        terminating error even when the tool succeeded. Output is therefore consumed under
        'Continue' and the exit code is the single source of truth.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string] $Tool,

        [string[]] $Arguments = @()
    )

    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $debugOn = Test-BmcDebugMode
        if ($debugOn) {
            $resolved = Get-Command -Name $Tool -ErrorAction SilentlyContinue | Select-Object -First 1
            $location = if ($resolved -and $resolved.Source) { $resolved.Source } else { '(not resolved)' }
            Out-Debug "CLI exec: $Tool $($Arguments -join ' ')   [resolved: $location]"
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
        }

        # *>&1 folds success, error, warning, verbose, debug and information streams into one
        # pipeline so none of them reach the host. The lines are kept only to be traced.
        $output = & $Tool @Arguments *>&1
        $exitCode = $LASTEXITCODE

        if ($debugOn) {
            foreach ($line in @($output)) {
                if ($null -ne $line -and "$line".Trim()) { Out-Debug "CLI out: $line" }
            }
            Out-Debug "CLI exit code: $exitCode ($($clock.ElapsedMilliseconds) ms) for '$Tool $($Arguments -join ' ')'"
        }
        return $exitCode
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }
}

# Nexus Index Reconfiguration (pip/uv + npm registries)
function Get-BmcPublicIndex {
    <#
    .SYNOPSIS
        Returns the public package indexes (PyPI and the npm registry) used whenever Nexus is off:
        publicIndex.* from the config, or the tools' own defaults for configs written before
        that section existed.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $Config
    )

    $pypi = 'https://pypi.org/simple'
    $npm  = 'https://registry.npmjs.org/'
    if ($Config.publicIndex) {
        if ($Config.publicIndex.pypiIndexUrl)   { $pypi = $Config.publicIndex.pypiIndexUrl }
        if ($Config.publicIndex.npmRegistryUrl) { $npm  = $Config.publicIndex.npmRegistryUrl }
    }
    return [PSCustomObject]@{ PypiIndexUrl = $pypi; NpmRegistryUrl = $npm }
}

# User-scope environment seams: the only code that touches HKCU\Environment, so tests can mock it.
function Get-BmcUserEnvironmentVariable {
    param([Parameter(Mandatory = $true)] [string] $Name)
    return [Environment]::GetEnvironmentVariable($Name, 'User')
}

function Set-BmcUserEnvironmentVariable {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param(
        [Parameter(Mandatory = $true)] [string] $Name,
        [AllowNull()] [AllowEmptyString()] [string] $Value
    )
    # .NET writes HKCU\Environment and broadcasts WM_SETTINGCHANGE so processes started later
    # (Explorer, new terminals) inherit the change. $null deletes the variable.
    $effective = if ([string]::IsNullOrEmpty($Value)) { $null } else { $Value }
    [Environment]::SetEnvironmentVariable($Name, $effective, 'User')
}

function Set-BmcIndexVariable {
    <#
    .SYNOPSIS
        Sets (or, with an empty value, removes) an index variable in the current process and in
        the user environment. The user scope is written only when the value changes, because each
        write broadcasts a settings change to every top-level window.
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param(
        [Parameter(Mandatory = $true)] [string] $Name,
        [AllowNull()] [AllowEmptyString()] [string] $Value
    )

    $effective = if ([string]::IsNullOrEmpty($Value)) { $null } else { $Value }
    [Environment]::SetEnvironmentVariable($Name, $effective, 'Process')

    $current = Get-BmcUserEnvironmentVariable -Name $Name
    if ("$current" -ceq "$effective") {
        Out-Debug "Index env: $Name already '$effective' in the user environment (no write)."
        return
    }
    Set-BmcUserEnvironmentVariable -Name $Name -Value $effective
    Out-Debug "Index env: $Name = '$effective' (process + user; was '$current' in the user environment)"
}

function Set-BmcNexusConfig {
    <#
    .SYNOPSIS
        Points uv, pip and npm at the corporate Nexus (enabled) or at the public indexes (disabled).
    .DESCRIPTION
        Nexus answers only on the office network, so "disabled" does not mean "clear": it writes
        the public URLs explicitly. A plain clear would let a Nexus index persisted elsewhere win
        again (uv.toml, pip.ini, a global .npmrc), and uv/pip would fail on DNS at home.
        - uv  : UV_DEFAULT_INDEX. Environment variables take precedence over uv.toml, and
                UV_DEFAULT_INDEX also wins over the legacy UV_INDEX_URL (checked with uv 0.11).
        - pip : PIP_INDEX_URL (environment variables take precedence over pip.ini).
        - npm : `npm config set registry <url>` in the user .npmrc.
        Variables go to the process and to the user environment (see Set-BmcIndexVariable).
        When Nexus is enabled but a URL is missing from the config, that tool is left to its own
        configuration (bmc's variable is removed / the registry key is deleted).
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]
        $Config,

        [Parameter(Mandatory = $true)]
        [bool] $Enabled
    )

    $nexusAction = if ($Enabled) { 'Point package managers at Nexus' } else { 'Point package managers at the public indexes' }
    if (-not $PSCmdlet.ShouldProcess('uv/pip/npm index configuration', $nexusAction)) {
        return
    }

    $public = Get-BmcPublicIndex -Config $Config
    if ($Enabled) {
        $pypiIndex = $Config.nexus.pypiIndexUrl
        $npmReg    = $Config.nexus.npmRegistryUrl
        $label     = 'Nexus'
    } else {
        $pypiIndex = $public.PypiIndexUrl
        $npmReg    = $public.NpmRegistryUrl
        $label     = 'public'
    }
    Out-Debug "Index config: nexus=$Enabled -> pypi='$pypiIndex', npm='$npmReg'"

    # --- uv / pip ---
    # Older bmc versions set UV_INDEX_URL in the process; UV_DEFAULT_INDEX replaces it.
    [Environment]::SetEnvironmentVariable('UV_INDEX_URL', $null, 'Process')
    $userLegacy = Get-BmcUserEnvironmentVariable -Name 'UV_INDEX_URL'
    if ($userLegacy) {
        Out-Debug "Index env: user UV_INDEX_URL='$userLegacy' is left alone; UV_DEFAULT_INDEX takes precedence over it."
    }

    Set-BmcIndexVariable -Name 'UV_DEFAULT_INDEX' -Value $pypiIndex
    Set-BmcIndexVariable -Name 'PIP_INDEX_URL' -Value $pypiIndex
    if ($pypiIndex) {
        Out-Info "uv/pip index ($label): $pypiIndex"
    } else {
        Out-Warn "Nexus is enabled but nexus.pypiIndexUrl is empty; uv/pip keep their own configuration."
    }

    # --- npm registry ---
    $npmAvailable = [bool](Get-Command -Name 'npm' -ErrorAction SilentlyContinue)
    Out-Debug "Index config: npm available: $npmAvailable"
    if ($npmAvailable) {
        try {
            if ($npmReg) {
                $exitCode = Invoke-BmcCli -Tool 'npm' -Arguments @('config', 'set', 'registry', $npmReg)
                if ($exitCode -ne 0) {
                    Out-Warn "npm exited with code $exitCode while setting the registry."
                } else {
                    Out-Info "npm registry ($label): $npmReg"
                }
            } else {
                # Exit code intentionally ignored: deleting an unset key is not an error.
                $null = Invoke-BmcCli -Tool 'npm' -Arguments @('config', 'delete', 'registry')
                Out-Warn "Nexus is enabled but nexus.npmRegistryUrl is empty; npm keeps its own configuration."
            }
        }
        catch {
            Out-Warn "Failed to reconfigure npm registry: $_"
        }
    }
}

# Tool-Specific Proxy Reconfiguration
function Set-BmcToolProxy {
    <#
    .SYNOPSIS
        Reconfigures external tools (Scoop, Git, npm, uv) to use the local Px proxy, or clears them
        when in Direct Access. POSIX environment variables alone are insufficient: each tool has its
        own proxy configuration mechanism.
    .PARAMETER ProxyUrl
        Local proxy URL (e.g. http://127.0.0.1:3128). Pass $null/'' to clear (Direct Access).
    .PARAMETER UseCurrentUserCredentials
        When set, Git credential handling is left to the current Windows user; no proxy credentials
        are embedded in the Git config (Px handles SSO upstream).
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string] $ProxyUrl,
        [bool] $UseCurrentUserCredentials = $true
    )

    $isDirect = [string]::IsNullOrWhiteSpace($ProxyUrl)

    $proxyAction = if ($isDirect) { 'Clear proxy settings (Direct Access)' } else { "Set proxy to $ProxyUrl" }
    if (-not $PSCmdlet.ShouldProcess('Scoop, Git and npm proxy settings', $proxyAction)) {
        return
    }

    Out-Debug "Tool proxy: target='$ProxyUrl' (direct=$isDirect), useCurrentUserCredentials=$UseCurrentUserCredentials"
    if (Test-BmcDebugMode) {
        $present = foreach ($toolName in 'scoop', 'git', 'npm', 'uv') {
            '{0}={1}' -f $toolName, [bool](Get-Command -Name $toolName -ErrorAction SilentlyContinue)
        }
        Out-Debug "Tool proxy: tools present -> $($present -join ', ')"
    }

    # --- Scoop ---
    if (Get-Command -Name 'scoop' -ErrorAction SilentlyContinue) {
        try {
            if ($isDirect) {
                # Exit code intentionally ignored: removing an unset key is not an error.
                $null = Invoke-BmcCli -Tool 'scoop' -Arguments @('config', 'rm', 'proxy')
                Out-Info "Scoop proxy configuration cleared (Direct Access)."
            } else {
                # Scoop expects host:port (no scheme). Strip the http(s):// prefix.
                $scoopProxy = $ProxyUrl -replace '^https?://', ''
                $exitCode = Invoke-BmcCli -Tool 'scoop' -Arguments @('config', 'proxy', $scoopProxy)
                if ($exitCode -ne 0) {
                    Out-Warn "Scoop exited with code $exitCode while setting the proxy."
                } else {
                    Out-Info "Scoop proxy set to: $scoopProxy"
                }
            }
        }
        catch {
            Out-Warn "Failed to reconfigure Scoop proxy: $_"
        }
    }

    # --- Git ---
    if (Get-Command -Name 'git' -ErrorAction SilentlyContinue) {
        try {
            # Git only honours http.proxy (it applies to https:// remotes too); 'https.proxy' is not
            # a Git setting. Always drop it so entries written by earlier bmc versions are cleaned up.
            # Exit codes of --unset are ignored: Git returns 5 when the key does not exist.
            $null = Invoke-BmcCli -Tool 'git' -Arguments @('config', '--global', '--unset', 'https.proxy')
            if ($isDirect) {
                $null = Invoke-BmcCli -Tool 'git' -Arguments @('config', '--global', '--unset', 'http.proxy')
                Out-Info "Git proxy configuration cleared (Direct Access)."
            } else {
                $exitCode = Invoke-BmcCli -Tool 'git' -Arguments @('config', '--global', 'http.proxy', $ProxyUrl)
                if ($UseCurrentUserCredentials) {
                    # Px performs SSO upstream; ensure no stale embedded proxy credentials remain.
                    $null = Invoke-BmcCli -Tool 'git' -Arguments @('config', '--global', '--unset', 'http.proxyAuthMethod')
                }
                if ($exitCode -ne 0) {
                    Out-Warn "Git exited with code $exitCode while setting the proxy."
                } else {
                    Out-Info "Git proxy set to: $ProxyUrl"
                }
            }
        }
        catch {
            Out-Warn "Failed to reconfigure Git proxy: $_"
        }
    }

    # --- npm ---
    if (Get-Command -Name 'npm' -ErrorAction SilentlyContinue) {
        try {
            if ($isDirect) {
                $null = Invoke-BmcCli -Tool 'npm' -Arguments @('config', 'delete', 'proxy')
                $null = Invoke-BmcCli -Tool 'npm' -Arguments @('config', 'delete', 'https-proxy')
                Out-Info "npm proxy configuration cleared (Direct Access)."
            } else {
                $exitCode = Invoke-BmcCli -Tool 'npm' -Arguments @('config', 'set', 'proxy', $ProxyUrl)
                if ($exitCode -eq 0) {
                    $exitCode = Invoke-BmcCli -Tool 'npm' -Arguments @('config', 'set', 'https-proxy', $ProxyUrl)
                }
                if ($exitCode -ne 0) {
                    Out-Warn "npm exited with code $exitCode while setting the proxy."
                } else {
                    Out-Info "npm proxy set to: $ProxyUrl"
                }
            }
        }
        catch {
            Out-Warn "Failed to reconfigure npm proxy: $_"
        }
    }

    # --- uv (relies on HTTP_PROXY/HTTPS_PROXY process variables, managed elsewhere) ---
    if (Get-Command -Name 'uv' -ErrorAction SilentlyContinue) {
        if ($isDirect) {
            Out-Info "uv relies on process proxy variables; cleared via Direct Access."
        } else {
            Out-Info "uv relies on process proxy variables; set to: $ProxyUrl"
        }
    }
}

# Windows Registry PAC Discovery
function Get-BmcPacUrlFromRegistry {
    <#
    .SYNOPSIS
        Retrieves the corporate PAC file URL from Windows Internet Settings registry key.
    #>
    try {
        if (Test-Path -Path $RegSettingsKey) {
            $regProps = Get-ItemProperty -Path $RegSettingsKey -ErrorAction Stop
            if ($regProps.AutoConfigURL) {
                Out-Debug "PAC registry: $RegSettingsKey\AutoConfigURL = '$($regProps.AutoConfigURL.Trim())'"
                return $regProps.AutoConfigURL.Trim()
            }
            Out-Debug "PAC registry: $RegSettingsKey exists but AutoConfigURL is empty or missing."
        }
        else {
            Out-Debug "PAC registry: key $RegSettingsKey not found."
        }
    }
    catch {
        Out-Warn "Failed to read Windows Registry ($RegSettingsKey): $_"
        Out-Debug "PAC registry failure: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
    }
    return $null
}

# Scoop & Px Proxy Binary Provisioning
function Get-BmcPxBinaryPath {
    <#
    .SYNOPSIS
        Locates px.exe in PATH or Scoop directories.
    #>
    $pxCommand = Get-Command -Name 'px.exe' -ErrorAction SilentlyContinue
    if ($pxCommand) {
        Out-Debug "Px binary: found in PATH at '$($pxCommand.Source)'"
        return $pxCommand.Source
    }
    Out-Debug "Px binary: px.exe is not in PATH."

    $scoopPx = Join-Path -Path $env:USERPROFILE -ChildPath 'scoop\apps\px\current\px.exe'
    $scoopPxExists = Test-Path -LiteralPath $scoopPx
    Out-Debug "Px binary: Scoop default location '$scoopPx' exists: $scoopPxExists"
    if ($scoopPxExists) {
        return $scoopPx
    }

    return $null
}

function Install-BmcPxProxy {
    <#
    .SYNOPSIS
        Installs Px Proxy using Scoop if not already available.
    #>
    $existingPath = Get-BmcPxBinaryPath
    if ($existingPath) {
        Out-Info "Px Proxy located at: $existingPath"
        return $existingPath
    }

    Out-Info "Px Proxy not found on system. Attempting installation via Scoop..."

    $scoopCmd = Get-Command -Name 'scoop' -ErrorAction SilentlyContinue
    if (-not $scoopCmd) {
        throw "Scoop was not found in PATH. Install Scoop first to enable automated Px Proxy provisioning."
    }

    Out-Debug "Px install: running 'scoop install px' (scoop at '$($scoopCmd.Source)')"
    $process = Start-Process -FilePath 'scoop' -ArgumentList 'install', 'px' -Wait -NoNewWindow -PassThru
    Out-Debug "Px install: scoop exited with code $($process.ExitCode)"
    if ($process.ExitCode -ne 0) {
        throw "Failed to install Px Proxy via Scoop (Exit Code: $($process.ExitCode))."
    }

    $newPath = Get-BmcPxBinaryPath
    if (-not $newPath) {
        throw "Px Proxy was installed via Scoop, but the px.exe executable was not found."
    }

    Out-Succ "Px Proxy successfully installed via Scoop at: $newPath"
    return $newPath
}

function Get-BmcPxArgument {
    <#
    .SYNOPSIS
        Builds the CLI argument array passed to px.exe.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string] $PacUrl,

        [Parameter(Mandatory = $true)]
        [int] $LocalPort,

        [int] $LogLevel = 4,

        [int] $IdleSeconds = 600,

        [int] $SockTimeoutSeconds = 600
    )

    $arguments = @(
        "--pac=$PacUrl",
        "--listen=127.0.0.1",
        "--port=$LocalPort",
        "--log=$LogLevel",
        "--idle=$IdleSeconds",
        "--socktimeout=$SockTimeoutSeconds"
    )
    Out-Debug "Px arguments built: $($arguments -join ' ')"
    return $arguments
}

function Resolve-BmcPxSetting {
    <#
    .SYNOPSIS
        Resolves one Px runtime setting by precedence and reports where the value came from.
    .DESCRIPTION
        Precedence: explicit command-line value, then proxy.<ConfigKey> in the configuration, then
        the built-in default. Returns Value and Source; Source feeds the DEBUG trace so the log
        shows why Px received each number.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string] $ConfigKey,

        [Parameter(Mandatory = $true)]
        $Config,

        [Parameter(Mandatory = $true)]
        [int] $Default,

        [bool] $IsExplicit = $false,

        [int] $ExplicitValue = 0
    )

    if ($IsExplicit) {
        return [PSCustomObject]@{ Value = $ExplicitValue; Source = 'command line' }
    }
    if ($Config.proxy -and ($null -ne $Config.proxy.$ConfigKey)) {
        return [PSCustomObject]@{ Value = [int]$Config.proxy.$ConfigKey; Source = "config (proxy.$ConfigKey)" }
    }
    return [PSCustomObject]@{ Value = $Default; Source = 'built-in default' }
}

function Write-BmcPxLaunchDebug {
    <#
    .SYNOPSIS
        Traces exactly what is about to be handed to Px Proxy: binary, full command line, every
        effective setting with its origin, and the state of the listening port beforehand.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string] $Binary,

        [Parameter(Mandatory = $true)]
        [string[]] $ArgumentList,

        [Parameter(Mandatory = $true)]
        [int] $LocalPort,

        [string] $PacUrl,

        [System.Collections.IDictionary] $Setting
    )

    if (-not (Test-BmcDebugMode)) { return }

    $binaryExists = Test-Path -LiteralPath $Binary
    Out-Debug "Px launch: binary '$Binary' (exists: $binaryExists)"
    if ($binaryExists) {
        try {
            $info = (Get-Item -LiteralPath $Binary -ErrorAction Stop).VersionInfo
            Out-Debug "Px launch: file version '$($info.FileVersion)', product version '$($info.ProductVersion)'"
        }
        catch {
            Out-Debug "Px launch: version info unavailable ($($_.Exception.Message))"
        }
    }

    Out-Debug "Px launch: command line: `"$Binary`" $($ArgumentList -join ' ')"
    Out-Debug "Px launch: Start-Process -WindowStyle Hidden, working directory '$((Get-Location).Path)', $($ArgumentList.Count) argument(s):"
    foreach ($argument in $ArgumentList) {
        Out-Debug "  arg: $argument"
    }

    $pacText = if ($PacUrl) { "'$PacUrl'" } else { "(none: Px receives an empty --pac)" }
    Out-Debug "Px launch: PAC URL = $pacText"
    Out-Debug "Px launch: Px will listen on 127.0.0.1:$LocalPort (loopback only)"

    if ($Setting) {
        foreach ($key in $Setting.Keys) {
            Out-Debug "Px launch: $key = $($Setting[$key].Value)  [from $($Setting[$key].Source)]"
        }
    }

    try {
        $listeners = @(Get-NetTCPConnection -LocalPort $LocalPort -State Listen -ErrorAction SilentlyContinue | Where-Object { $_ })
        if ($listeners.Count -gt 0) {
            Out-Debug "Px launch: port $LocalPort is ALREADY listening (owning PID(s): $(($listeners | ForEach-Object { $_.OwningProcess }) -join ', '))"
        }
        else {
            Out-Debug "Px launch: port $LocalPort is free before launch."
        }
    }
    catch {
        Out-Debug "Px launch: could not inspect port $LocalPort ($($_.Exception.Message))"
    }

    $pxEnv = @(Get-ChildItem -Path Env: -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'PX_*' })
    if ($pxEnv.Count -gt 0) {
        foreach ($entry in $pxEnv) { Out-Debug "Px launch: environment $($entry.Name)=$($entry.Value) (inherited by Px)" }
    }
    else {
        Out-Debug "Px launch: no PX_* environment variables set."
    }
}

function Write-BmcPxStateDebug {
    <#
    .SYNOPSIS
        Traces the Px process state (PIDs, start time, port ownership) at a named moment.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string] $Label,

        [Parameter(Mandatory = $true)]
        [int] $LocalPort,

        $Process
    )

    if (-not (Test-BmcDebugMode)) { return }

    if (-not $Process) {
        Out-Debug "Px state ($Label): no Px process detected on port $LocalPort."
        return
    }

    foreach ($item in @($Process)) {
        $started = 'unknown'
        try { $started = $item.StartTime.ToString('HH:mm:ss') } catch { $started = 'unknown' }
        Out-Debug "Px state ($Label): PID $($item.Id), started $started"
    }
}

# Health Checks
function Get-BmcHttpVerdict {
    <#
    .SYNOPSIS
        Classifies an HTTP status code for a probe. Returns Success and Detail.
    .DESCRIPTION
        Reachability mode (default): any answer proves the server is reachable, except 407 and
        502/503/504, which come from a proxy or a failed upstream.
        Strict mode (-RequireOk): only 2xx counts. Use it when the probe requests the resource the
        tool itself needs, so a 404 (wrong repository or path) or 401/403 (credentials) is reported
        as the failure it is. Redirects never reach here: WebRequest follows them.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [int] $StatusCode,

        [switch] $RequireOk
    )

    $reason = switch ($StatusCode) {
        401     { ' (authentication required)' }
        403     { ' (forbidden)' }
        404     { ' (not found)' }
        407     { ' (proxy authentication required)' }
        { $_ -in 502, 503, 504 } { ' (proxy or upstream failure)' }
        default { '' }
    }

    if ($StatusCode -ge 200 -and $StatusCode -lt 300) {
        $success = $true
    }
    elseif ($RequireOk) {
        $success = $false
    }
    else {
        $success = $StatusCode -notin 407, 502, 503, 504
    }

    return [PSCustomObject]@{ Success = $success; Detail = "HTTP $StatusCode$reason" }
}

function Get-BmcIndexProbeUrl {
    <#
    .SYNOPSIS
        Builds the PEP 503 project-page URL (<index>/<project>/) that pip and uv request first.
    .DESCRIPTION
        The index root (<index>/ alone) is not a page the tools need, and repository managers do
        not always serve it, so probing it says nothing about whether installs will work.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string] $IndexUrl,

        [string] $Package = 'pip'
    )

    if ([string]::IsNullOrWhiteSpace($Package)) { $Package = 'pip' }
    return '{0}/{1}/' -f $IndexUrl.TrimEnd('/'), $Package.Trim('/')
}

function Test-BmcHttpAccess {
    <#
    .SYNOPSIS
        HEAD request that reports whether a URL answers, optionally through a proxy.
    .DESCRIPTION
        By default any HTTP answer counts as network reachability (a server that replies 404/405
        to HEAD is reachable), except 407 and 502/503/504. With -RequireOk only 2xx counts (see
        Get-BmcHttpVerdict). Without -ProxyUrl the request goes direct (no system/PAC proxy), so it
        measures what the local network itself can reach. Returns Success, Detail and ElapsedMs.
    .PARAMETER Method
        HEAD (default) or GET. GET reads only the status and headers; the body is not downloaded.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string] $Url,

        [string] $ProxyUrl,

        [int] $TimeoutSeconds = 10,

        [ValidateSet('HEAD', 'GET')]
        [string] $Method = 'HEAD',

        [switch] $RequireOk
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $success = $false
    $detail  = ''

    try {
        # .NET Framework behind Windows PowerShell 5.1 may default to legacy TLS versions.
        [System.Net.ServicePointManager]::SecurityProtocol =
            [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

        $request = [System.Net.WebRequest]::Create($Url)
        $request.Timeout = $TimeoutSeconds * 1000
        $request.Method = $Method
        $route = if ($ProxyUrl) { "via proxy $ProxyUrl" } else { 'direct (no proxy)' }
        Out-Debug "HTTP probe: $Method $Url $route, timeout ${TimeoutSeconds}s, requireOk=$($RequireOk.IsPresent)"
        if ($ProxyUrl) {
            $webProxy = New-Object System.Net.WebProxy($ProxyUrl, $false)
            $webProxy.UseDefaultCredentials = $true
            $request.Proxy = $webProxy
        } else {
            $request.Proxy = $null
        }

        $response = $request.GetResponse()
        $statusCode = [int]$response.StatusCode
        $response.Close()
        $verdict = Get-BmcHttpVerdict -StatusCode $statusCode -RequireOk:$RequireOk
        $success = $verdict.Success
        $detail  = $verdict.Detail
    }
    catch [System.Net.WebException] {
        $webResponse = $_.Exception.Response
        if ($webResponse) {
            $statusCode = [int]$webResponse.StatusCode
            $webResponse.Close()
            $verdict = Get-BmcHttpVerdict -StatusCode $statusCode -RequireOk:$RequireOk
            $success = $verdict.Success
            $detail  = $verdict.Detail
        } else {
            $detail = $_.Exception.Message
        }
    }
    catch {
        $detail = $_.Exception.Message
    }

    $stopwatch.Stop()
    Out-Debug "HTTP probe: $Url -> success=$success, $detail ($($stopwatch.ElapsedMilliseconds) ms)"
    return [PSCustomObject]@{
        Success   = $success
        Detail    = $detail
        ElapsedMs = $stopwatch.ElapsedMilliseconds
    }
}

function Test-BmcPacEndpoint {
    param(
        [Parameter(Mandatory = $true)]
        [string] $PacUrl,

        [int] $TimeoutSeconds = 5
    )

    return [bool](Test-BmcHttpAccess -Url $PacUrl -TimeoutSeconds $TimeoutSeconds).Success
}

function Invoke-BmcParallel {
    <#
    .SYNOPSIS
        Runs a script block once per input item, concurrently, and returns one result per item in
        INPUT order, with everything the item wrote to the console captured instead of printed.
    .DESCRIPTION
        Windows PowerShell 5.1 has no ForEach-Object -Parallel, so this uses a RunspacePool: one
        in-process runspace per concurrent item (no new powershell.exe, unlike Start-Job).

        Logging stays ordered because the runspaces get NO host: Write-Host inside a worker (and
        therefore Out-Info/Out-Debug) lands in that worker's Information stream instead of the
        console. The caller replays each item's records afterwards with Write-BmcCapturedLog, so
        lines from different items never interleave and each keeps the timestamp it was written.

        Runspaces start empty: the bmc functions the script block needs are listed in
        -FunctionName and copied in, and the DEBUG switch and clock are shared with them.

        Falls back to sequential, in-process execution (live console output, Pester mocks apply)
        when -ThrottleLimit is 1 or less, when there is a single item, when the session is not in
        FullLanguage mode (e.g. AppLocker/WDAC Constrained Language) or when the pool cannot be
        created.
    .OUTPUTS
        PSCustomObject per item: Input, Output, Error (string or $null), TimedOut, Log
        (InformationRecord[]; empty when the item ran sequentially).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [scriptblock] $ScriptBlock,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]] $InputObject,

        [int] $ThrottleLimit = 4,

        [string[]] $FunctionName = @(),

        # Overall deadline for the whole batch; items still running are stopped and reported.
        [int] $TimeoutSeconds = 60
    )

    $items = @($InputObject)
    if ($items.Count -eq 0) {
        return @()
    }

    $newResult = {
        param($Item, $Output, $ErrorText, $TimedOut, $Log)
        [PSCustomObject]@{ Input = $Item; Output = $Output; Error = $ErrorText; TimedOut = [bool]$TimedOut; Log = @($Log) }
    }

    $runSequential = {
        Out-Debug "Parallel runner: running $($items.Count) item(s) sequentially."
        foreach ($item in $items) {
            try {
                $output = & $ScriptBlock $item
                & $newResult $item $output $null $false @()
            }
            catch {
                & $newResult $item $null "$_" $false @()
            }
        }
    }

    $languageMode = "$($ExecutionContext.SessionState.LanguageMode)"
    if ($ThrottleLimit -le 1 -or $items.Count -eq 1 -or $languageMode -ne 'FullLanguage') {
        if ($languageMode -ne 'FullLanguage') {
            Out-Debug "Parallel runner: language mode is $languageMode; runspaces are not allowed."
        }
        return @(& $runSequential)
    }

    # --- Build the pool --------------------------------------------------------------------
    try {
        $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
        foreach ($name in $FunctionName) {
            $definition = (Get-Item -LiteralPath "Function:\$name" -ErrorAction Stop).Definition
            $iss.Commands.Add((New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry($name, $definition)))
        }
        # Functions copied into a runspace read $script:X, which there resolves to the global scope.
        $iss.Variables.Add((New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry('BmcDebugEnabled', [bool]$script:BmcDebugEnabled, 'bmc DEBUG switch')))
        $iss.Variables.Add((New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry('BmcDebugClock', $script:BmcDebugClock, 'bmc DEBUG clock')))

        # No PSHost is passed on purpose: host-less runspaces keep Write-Host off the console.
        $pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool($iss)
        [void]$pool.SetMinRunspaces(1)
        [void]$pool.SetMaxRunspaces([Math]::Min($ThrottleLimit, $items.Count))
        $pool.Open()
    }
    catch {
        Out-Debug "Parallel runner: could not create the runspace pool ($($_.Exception.Message)); falling back to sequential."
        return @(& $runSequential)
    }

    Out-Debug "Parallel runner: $($items.Count) item(s), up to $([Math]::Min($ThrottleLimit, $items.Count)) at a time, deadline ${TimeoutSeconds}s."

    $jobs = New-Object System.Collections.Generic.List[object]
    $results = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($item in $items) {
            $ps = [System.Management.Automation.PowerShell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($ScriptBlock.ToString()).AddArgument($item)
            $jobs.Add([PSCustomObject]@{ Item = $item; PowerShell = $ps; Handle = $ps.BeginInvoke() })
        }

        # Collect in input order. Waiting on item N while N+1 already finished is harmless: its
        # output and log simply wait in its own buffers.
        $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        foreach ($job in $jobs) {
            $remaining = [int][Math]::Max(0, ($deadline - [DateTime]::UtcNow).TotalMilliseconds)
            $finished  = $job.Handle.AsyncWaitHandle.WaitOne($remaining)

            $output = $null
            $errorText = $null
            if ($finished) {
                try {
                    $output = $job.PowerShell.EndInvoke($job.Handle)
                    if ($job.PowerShell.Streams.Error.Count -gt 0) {
                        $errorText = ($job.PowerShell.Streams.Error | ForEach-Object { "$_" }) -join '; '
                    }
                }
                catch {
                    $errorText = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
                }
            }
            else {
                # Stopping the pipeline also ends a native command it is waiting on.
                $job.PowerShell.Stop()
                $errorText = "timed out after ${TimeoutSeconds}s"
            }

            $log = @($job.PowerShell.Streams.Information)
            $results.Add((& $newResult $job.Item $output $errorText (-not $finished) $log))
        }
    }
    finally {
        foreach ($job in $jobs) { $job.PowerShell.Dispose() }
        $pool.Close()
        $pool.Dispose()
    }

    return $results.ToArray()
}

function Write-BmcCapturedLog {
    <#
    .SYNOPSIS
        Replays Information records captured by Invoke-BmcParallel on the console, keeping the
        original text and colors (Write-Host stores both in a HostInformationMessage).
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Record
    )

    foreach ($entry in @($Record)) {
        if ($null -eq $entry) { continue }

        $data = $entry.MessageData
        if ($data -is [System.Management.Automation.HostInformationMessage]) {
            $splat = @{ Object = $data.Message }
            if ($null -ne $data.ForegroundColor) { $splat['ForegroundColor'] = $data.ForegroundColor }
            if ($null -ne $data.BackgroundColor) { $splat['BackgroundColor'] = $data.BackgroundColor }
            if ($data.NoNewLine) { $splat['NoNewline'] = $true }
            Write-Host @splat
        }
        else {
            Write-Host "$data"
        }
    }
}

function Test-BmcToolAccess {
    <#
    .SYNOPSIS
        Verifies, after the environment was configured for the scenario, that each tool can really
        reach its network target. Reports per tool and returns the result objects.
    .DESCRIPTION
        - Git : git ls-remote against probes.git (uses the global http.proxy just configured).
        - npm : npm ping against the active registry (Nexus when enabled, public otherwise).
        - uv  : GET of a project page (probes.pypiPackage, default pip) on the active PyPI index,
                the same <index>/<project>/ request uv makes first; only 2xx counts. uv has no ping
                command; it honours HTTP(S)_PROXY, which the probe reproduces with -ProxyUrl.
        - Scoop: HTTP probe of probes.scoop through the same proxy Scoop is configured with
                (Scoop has no connectivity command and `scoop update` would change state).
        Read-only: nothing is installed or modified.

        The probes are independent, so they run in parallel (Invoke-BmcParallel): the check takes
        about as long as the slowest probe instead of the sum, which matters most when the network
        is down and every probe waits for its timeout. Each tool's log lines are printed as one
        block, in the fixed order Git, npm, uv, Scoop.
    .PARAMETER ThrottleLimit
        Maximum number of probes running at once. 1 runs them sequentially in-process.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $Config,

        [string] $ProxyUrl,

        [bool] $NexusEnabled = $false,

        [int] $TimeoutSeconds = 15,

        [int] $ThrottleLimit = 4
    )

    $route = if ($ProxyUrl) { "via $ProxyUrl" } else { 'direct' }

    # The index uv actually uses: the same choice Set-BmcNexusConfig makes.
    $public     = Get-BmcPublicIndex -Config $Config
    $pypiTarget = $public.PypiIndexUrl
    $npmTarget  = $public.NpmRegistryUrl
    if ($NexusEnabled) {
        if ($Config.nexus.pypiIndexUrl)   { $pypiTarget = $Config.nexus.pypiIndexUrl }
        if ($Config.nexus.npmRegistryUrl) { $npmTarget  = $Config.nexus.npmRegistryUrl }
    }
    $pypiProbe   = Get-BmcIndexProbeUrl -IndexUrl $pypiTarget -Package $Config.probes.pypiPackage
    $gitTarget   = if ($Config.probes.git)   { $Config.probes.git }   else { 'https://github.com/octocat/Hello-World.git' }
    $scoopTarget = if ($Config.probes.scoop) { $Config.probes.scoop } else { 'https://github.com' }

    Out-Debug "Tool access targets: git='$gitTarget', npm='$npmTarget', uv(pypi)='$pypiProbe', scoop='$scoopTarget' (nexus=$NexusEnabled, route $route, timeout ${TimeoutSeconds}s)"

    # One probe description per available tool, in the order the results are reported.
    $probes = New-Object System.Collections.Generic.List[object]
    if (Get-Command -Name 'git' -ErrorAction SilentlyContinue) {
        $probes.Add([PSCustomObject]@{ Tool = 'Git'; Target = $gitTarget; Kind = 'Cli'; Command = 'git'; Arguments = @(
            '-c', 'http.lowSpeedLimit=1', '-c', "http.lowSpeedTime=$TimeoutSeconds",
            'ls-remote', '--exit-code', $gitTarget, 'HEAD') })
    }
    if (Get-Command -Name 'npm' -ErrorAction SilentlyContinue) {
        $probes.Add([PSCustomObject]@{ Tool = 'npm'; Target = $npmTarget; Kind = 'Cli'; Command = 'npm'; Arguments = @(
            'ping', '--registry', $npmTarget, '--fetch-retries=0', "--fetch-timeout=$($TimeoutSeconds * 1000)") })
    }
    if (Get-Command -Name 'uv' -ErrorAction SilentlyContinue) {
        $probes.Add([PSCustomObject]@{ Tool = 'uv'; Target = $pypiProbe; Kind = 'Http'; Method = 'GET'; RequireOk = $true; ProxyUrl = $ProxyUrl; TimeoutSeconds = $TimeoutSeconds })
    }
    if (Get-Command -Name 'scoop' -ErrorAction SilentlyContinue) {
        $probes.Add([PSCustomObject]@{ Tool = 'Scoop'; Target = $scoopTarget; Kind = 'Http'; Method = 'HEAD'; RequireOk = $false; ProxyUrl = $ProxyUrl; TimeoutSeconds = $TimeoutSeconds })
    }

    # Runs in a separate runspace: it may only use its argument and the functions listed below.
    $probeWorker = {
        param($Probe)
        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        if ($Probe.Kind -eq 'Cli') {
            try {
                $exitCode = Invoke-BmcCli -Tool $Probe.Command -Arguments $Probe.Arguments
                $detail = "exit code $exitCode"
            }
            catch {
                $exitCode = -1
                $detail = "$_"
            }
            [PSCustomObject]@{ Success = ($exitCode -eq 0); Detail = $detail; ElapsedMs = $stopwatch.ElapsedMilliseconds }
        }
        else {
            $probe = Test-BmcHttpAccess -Url $Probe.Target -ProxyUrl $Probe.ProxyUrl -TimeoutSeconds $Probe.TimeoutSeconds `
                -Method $Probe.Method -RequireOk:([bool]$Probe.RequireOk)
            [PSCustomObject]@{ Success = $probe.Success; Detail = "$($probe.Detail) [HTTP probe]"; ElapsedMs = $probe.ElapsedMs }
        }
    }

    $results = New-Object System.Collections.Generic.List[object]

    Out-Info "Checking tool access ($route)..."

    # GIT_TERMINAL_PROMPT is process-wide, so it is set once around the whole batch instead of
    # inside the Git worker, where concurrent workers could observe a half-restored value.
    $previousPrompt = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = '0'   # never block waiting for credentials
    try {
        # Deadline: per-probe timeout plus margin for process start-up and TCP connect, which
        # git and npm do not bound with their own timeouts.
        $runs = Invoke-BmcParallel -ScriptBlock $probeWorker -InputObject $probes.ToArray() `
            -ThrottleLimit $ThrottleLimit -TimeoutSeconds (($TimeoutSeconds * 2) + 10) `
            -FunctionName @('Invoke-BmcCli', 'Test-BmcHttpAccess', 'Get-BmcHttpVerdict', 'Test-BmcDebugMode', 'Out-Debug', 'Hide-BmcSecret',
                'Out-Info', 'Out-Warn', 'Out-Err', 'Out-Succ')
    }
    finally {
        $env:GIT_TERMINAL_PROMPT = $previousPrompt
    }

    foreach ($run in @($runs)) {
        $probe = $run.Input
        if (@($run.Log).Count -gt 0) {
            Out-Debug "Tool access [$($probe.Tool)]: worker log ($(@($run.Log).Count) line(s)):"
            Write-BmcCapturedLog -Record $run.Log
        }

        $outcome = @($run.Output) | Select-Object -Last 1
        if ($outcome) {
            $results.Add([PSCustomObject]@{ Tool = $probe.Tool; Target = $probe.Target; Success = [bool]$outcome.Success; Detail = $outcome.Detail; ElapsedMs = $outcome.ElapsedMs })
        }
        else {
            $reason = if ($run.Error) { $run.Error } else { 'no result returned' }
            $results.Add([PSCustomObject]@{ Tool = $probe.Tool; Target = $probe.Target; Success = $false; Detail = $reason; ElapsedMs = 0 })
        }
    }

    foreach ($result in $results) {
        $line = "{0,-5} {1} - {2} ({3} ms)" -f $result.Tool, $result.Target, $result.Detail, $result.ElapsedMs
        if ($result.Success) { Out-Succ $line } else { Out-Warn $line }
    }

    $failed = @($results | Where-Object { -not $_.Success })
    if ($results.Count -eq 0) {
        Out-Warn "No supported tool (git, npm, uv, scoop) found to check."
    } elseif ($failed.Count -eq 0) {
        Out-Succ "All $($results.Count) tool(s) can reach their targets ($route)."
    } else {
        Out-Warn "$($failed.Count) of $($results.Count) tool(s) cannot reach their targets ($route): $(($failed | ForEach-Object { $_.Tool }) -join ', ')."
    }

    return $results.ToArray()
}

function Get-BmcNetworkEvidence {
    <#
    .SYNOPSIS
        Lists the signals the scenario detection looks at (active adapters, DNS suffixes), so the
        detection patterns in the bmc config can be written from real data.
    #>
    $adapters = @()
    $suffixes = @()
    try {
        $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue |
            Where-Object { $_.Status -eq 'Up' } |
            ForEach-Object { '{0} ({1})' -f $_.Name, $_.InterfaceDescription })
        $suffixes = @((Get-DnsClient -ErrorAction SilentlyContinue).ConnectionSpecificSuffix |
            Where-Object { $_ } | Sort-Object -Unique)
    }
    catch {
        Out-Warn "Network evidence collection failed: $_"
    }
    return [PSCustomObject]@{ Adapters = $adapters; DnsSuffixes = $suffixes }
}

function Get-BmcRunningPxProcess {
    param([int] $TargetPort = 3128)

    $processes = Get-Process -Name 'px' -ErrorAction SilentlyContinue
    if (-not $processes) {
        Out-Debug "Px process lookup: no process named 'px' is running."
        return $null
    }
    Out-Debug "Px process lookup: 'px' PID(s) running: $(($processes | ForEach-Object { $_.Id }) -join ', ')"

    $activeConnection = Get-NetTCPConnection -LocalPort $TargetPort -State Listen -ErrorAction SilentlyContinue
    if ($activeConnection) {
        $listeningProcess = $processes | Where-Object { $_.Id -in $activeConnection.OwningProcess }
        if ($listeningProcess) {
            Out-Debug "Px process lookup: PID(s) $(($listeningProcess | ForEach-Object { $_.Id }) -join ', ') own the listener on port $TargetPort."
            return $listeningProcess
        }
        Out-Debug "Px process lookup: port $TargetPort is listening but not owned by a 'px' process (owner PID(s): $($activeConnection.OwningProcess -join ', '))."
    }
    else {
        Out-Debug "Px process lookup: nothing is listening on port $TargetPort yet."
    }

    return $processes
}

# State Management & Environment Variables
function Save-BmcState {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Mode,

        [hashtable] $SavedEnvironment,

        [string] $AppDataPath = $BmcAppDataPath,

        [string] $StatePath = $StateFilePath
    )

    $resolvedDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($AppDataPath)
    if (-not (Test-Path -LiteralPath $resolvedDir)) {
        $null = New-Item -ItemType Directory -Path $resolvedDir -Force
    }

    $stateData = @{
        Timestamp   = (Get-Date).ToString('o')
        Mode        = $Mode
        Environment = $SavedEnvironment
    }

    $json = $stateData | ConvertTo-Json -Depth 4
    Out-Debug "State: writing mode '$Mode' with $(@($SavedEnvironment.Keys).Count) saved variable(s) to '$StatePath'"
    $resolvedPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($StatePath)
    $encoding = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($resolvedPath, $json, $encoding)

    Out-Info "Environment state saved to: $StatePath"
}

function Get-BmcState {
    param(
        [string] $StatePath = $StateFilePath
    )

    if (Test-Path -LiteralPath $StatePath) {
        try {
            $rawJson = Get-Content -LiteralPath $StatePath -Raw -ErrorAction Stop
            return ($rawJson | ConvertFrom-Json)
        }
        catch {
            Out-Warn "Failed to load state file ($StatePath): $_"
        }
    }
    return $null
}

function Enable-BmcDirectAccess {
    param(
        [string] $AppDataPath = $BmcAppDataPath,
        [string] $StatePath = $StateFilePath
    )

    Out-Warn "Enabling Direct Access mode (removing proxy variables from process)..."

    $proxyVars = @('HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy', 'https_proxy', 'ALL_PROXY', 'all_proxy', 'NO_PROXY', 'no_proxy')
    $savedVars = @{}

    foreach ($var in $proxyVars) {
        $currentVal = [Environment]::GetEnvironmentVariable($var, 'Process')
        if ($currentVal) {
            $savedVars[$var] = $currentVal
            [Environment]::SetEnvironmentVariable($var, $null, 'Process')
            Out-Debug "Direct Access: removed process env $var (was '$currentVal')"
        }
    }

    Save-BmcState -Mode 'DirectAccess' -SavedEnvironment $savedVars -AppDataPath $AppDataPath -StatePath $StatePath

    # Beyond clearing environment variables, clear the tools' proxy configuration too.
    Set-BmcToolProxy -ProxyUrl $null
    Out-Succ "Direct Access mode configured successfully."
}

function Restore-BmcProxyEnvironment {
    param(
        [int] $LocalPort = 3128,
        [string] $AppDataPath = $BmcAppDataPath,
        [string] $StatePath = $StateFilePath
    )

    $localProxyUrl = "http://127.0.0.1:$LocalPort"
    Out-Info "Configuring proxy environment variables for: $localProxyUrl"

    [Environment]::SetEnvironmentVariable('HTTP_PROXY', $localProxyUrl, 'Process')
    [Environment]::SetEnvironmentVariable('HTTPS_PROXY', $localProxyUrl, 'Process')
    [Environment]::SetEnvironmentVariable('http_proxy', $localProxyUrl, 'Process')
    [Environment]::SetEnvironmentVariable('https_proxy', $localProxyUrl, 'Process')
    Out-Debug "Proxy env: HTTP_PROXY, HTTPS_PROXY, http_proxy, https_proxy set to '$localProxyUrl' (process scope)"

    Save-BmcState -Mode 'Proxy' -SavedEnvironment @{
        HTTP_PROXY  = $localProxyUrl
        HTTPS_PROXY = $localProxyUrl
    } -AppDataPath $AppDataPath -StatePath $StatePath
    Out-Succ "Proxy environment variables updated in process."

    # Reconfigure external tools so they route through the local Px proxy.
    Set-BmcToolProxy -ProxyUrl $localProxyUrl
}

# Status Mode
function Get-BmcStatusReport {
    param(
        [int] $TargetPort = 3128,
        [string] $Path = $ConfigFilePath
    )

    $config   = Get-BmcConfig -Path $Path
    $pacUrl   = Get-BmcPacUrlFromRegistry
    $scenario = Get-BmcScenario -Config $config -PacUrl $pacUrl
    $pxPath   = Get-BmcPxBinaryPath
    $pxProc   = Get-BmcRunningPxProcess -TargetPort $TargetPort

    $envVars = @(
        'HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy', 'https_proxy',
        'ALL_PROXY', 'all_proxy', 'NO_PROXY', 'no_proxy',
        'UV_DEFAULT_INDEX', 'UV_INDEX_URL', 'PIP_INDEX_URL'
    )
    $envMap = [ordered]@{}
    foreach ($name in $envVars) {
        $envMap[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    }

    $pxRunning = [bool]$pxProc
    $pxPids    = if ($pxProc) { @($pxProc | ForEach-Object { $_.Id }) } else { @() }

    return [PSCustomObject]@{
        Scenario        = $scenario
        PxRunning       = $pxRunning
        PxPids          = $pxPids
        PxPort          = $TargetPort
        PxBinaryPath    = $pxPath
        EnvironmentVars = [PSCustomObject]$envMap
    }
}

function Invoke-BmcStatus {
    param(
        [int] $TargetPort = 3128,
        [string] $Path = $ConfigFilePath
    )

    $status = Get-BmcStatusReport -TargetPort $TargetPort -Path $Path

    Out-Info "--- BusterMyConnection v$SCRIPT_VERSION [Status] ---"
    Out-Info "Current scenario: $($status.Scenario)"

    if ($status.PxRunning) {
        Out-Succ "Px Proxy: running on port $($status.PxPort) (PID: $($status.PxPids -join ', '))"
    } else {
        Out-Warn "Px Proxy: stopped on port $($status.PxPort)"
    }
    if ($status.PxBinaryPath) {
        Out-Info "Px Proxy binary: $($status.PxBinaryPath)"
    }

    Out-Info "Environment variables:"
    foreach ($prop in $status.EnvironmentVars.PSObject.Properties) {
        $valDisplay = if ([string]::IsNullOrEmpty($prop.Value)) { '<unset>' } else { $prop.Value }
        Out-Info "  $($prop.Name) = $valDisplay"
    }

    return $status
}

# Diagnostic Check Mode
function Invoke-BmcDiagnosticCheck {
    param([int] $TargetPort = 3128)

    Out-Info "--- BusterMyConnection v$SCRIPT_VERSION [Diagnostic Check Mode] ---"

    $config   = Get-BmcConfig
    $pacUrl   = Get-BmcPacUrlFromRegistry
    $scenario = Get-BmcScenario -Config $config -PacUrl $pacUrl
    Out-Info "Detected network scenario: $scenario"

    $evidence = Get-BmcNetworkEvidence
    Out-Info "Active adapters: $($evidence.Adapters -join '; ')"
    Out-Info "DNS suffixes: $($evidence.DnsSuffixes -join ', ')"

    if ($pacUrl) {
        Out-Succ "PAC File URL located in Registry: $pacUrl"
        $pacReachable = Test-BmcPacEndpoint -PacUrl $pacUrl
        if ($pacReachable) {
            Out-Succ "PAC file endpoint is reachable."
        } else {
            Out-Warn "Unable to connect to PAC file endpoint ($pacUrl)."
        }
    } else {
        Out-Warn "No PAC File URL found in $RegSettingsKey."
    }

    $pxPath = Get-BmcPxBinaryPath
    if ($pxPath) {
        Out-Succ "Px Proxy binary found: $pxPath"
    } else {
        Out-Warn "Px Proxy binary not found on system."
    }

    $runningProcess = Get-BmcRunningPxProcess -TargetPort $TargetPort
    if ($runningProcess) {
        Out-Succ "Px Proxy process detected running (PID: $($runningProcess.Id -join ', '))."
    } else {
        Out-Warn "Px Proxy process is not currently running on port $TargetPort."
    }

    $savedState = Get-BmcState
    if ($savedState) {
        Out-Info "Last recorded state: $($savedState.Mode) at $($savedState.Timestamp)"
    }

    Out-Info "Diagnostic check completed without modifying system state."
}

# Main Execution Flow Orchestrator
function Start-BmcOrchestration {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [int] $LocalPort = 3128,
        [int] $LogLevel = 4,
        [int] $IdleSeconds = 600,
        [int] $SockTimeoutSeconds = 600,
        [ValidateSet('Office', 'Home')]
        [string] $ForceScenario,
        [string] $ConfigPath = $ConfigFilePath,
        [switch] $SkipToolCheck
    )

    if (-not $PSCmdlet.ShouldProcess("Local System", "Orchestrate Px Proxy and environment state")) {
        return
    }

    Out-Info "--- BusterMyConnection v$SCRIPT_VERSION ---"
    Out-Debug "Orchestration: port=$LocalPort, forceScenario='$ForceScenario', configPath='$ConfigPath', skipToolCheck=$($SkipToolCheck.IsPresent)"

    # 0. Read the PAC URL first; it is the signal that we are in a corporate environment.
    $pacUrl = Get-BmcPacUrlFromRegistry

    # 0a. First-run Nexus auto-discovery: only when the config file does not yet exist AND a PAC is
    #     present (corporate indicator). Home-without-PAC skips discovery because the whitelisted
    #     corporate Nexus is unreachable from outside the network anyway. -JustCheck never gets here.
    if (($ConfigPath -eq $ConfigFilePath) -and (-not (Test-Path -LiteralPath $ConfigPath))) {
        Out-Debug "First run: default config '$ConfigPath' is missing; PAC present: $([bool]$pacUrl)."
        if ($pacUrl) {
            Out-Info "No configuration found. Attempting first-run Nexus auto-discovery..."
            $discovery = Get-BmcNexusDiscovery
            Save-BmcInitialConfig -Discovery $discovery -Path $ConfigPath
        } else {
            Out-Warn "No configuration and no corporate PAC detected; writing a template config with placeholder Nexus URLs."
            Save-BmcInitialConfig -Discovery ([PSCustomObject]@{ PypiIndexUrl = $null; NpmRegistryUrl = $null }) -Path $ConfigPath
        }
    }

    # 0b. Load configuration (reads the file just materialised, or a preexisting one).
    $config = Get-BmcConfig -Path $ConfigPath
    Out-Info "Configuration loaded from $ConfigPath"

    # Px runtime settings: command line > config (proxy.*) > built-in default. The source of each
    # value is kept for the DEBUG trace of the Px launch.
    $pxLogLevel = Resolve-BmcPxSetting -ConfigKey 'logLevel' -Config $config -Default 4 `
        -IsExplicit $PSBoundParameters.ContainsKey('LogLevel') -ExplicitValue $LogLevel
    $pxIdle = Resolve-BmcPxSetting -ConfigKey 'idleSeconds' -Config $config -Default 600 `
        -IsExplicit $PSBoundParameters.ContainsKey('IdleSeconds') -ExplicitValue $IdleSeconds
    $pxSockTimeout = Resolve-BmcPxSetting -ConfigKey 'sockTimeoutSeconds' -Config $config -Default 600 `
        -IsExplicit $PSBoundParameters.ContainsKey('SockTimeoutSeconds') -ExplicitValue $SockTimeoutSeconds

    $effectiveLogLevel    = $pxLogLevel.Value
    $effectiveIdle        = $pxIdle.Value
    $effectiveSockTimeout = $pxSockTimeout.Value
    $pxSettings = [ordered]@{
        'log level (--log)'              = $pxLogLevel
        'idle seconds (--idle)'          = $pxIdle
        'socket timeout (--socktimeout)' = $pxSockTimeout
    }

    if ($ForceScenario) {
        # Forced: detection (and its PAC probe) is skipped entirely.
        $scenario = $ForceScenario
        Out-Info "Network scenario forced: $scenario"
    } else {
        $scenario = Get-BmcScenario -Config $config -PacUrl $pacUrl
        Out-Info "Detected network scenario: $scenario"
    }
    $scenarioConfig = $config.scenarios.$scenario
    Out-Debug "Scenario '$scenario' settings: proxy='$($scenarioConfig.proxy)', nexus=$($scenarioConfig.nexus)"

    # Verifies every tool once the environment is configured (read-only; see Test-BmcToolAccess).
    $checkTools = {
        param([string] $EffectiveProxy, [bool] $NexusOn, [bool] $Skip)
        if (-not $Skip) {
            $null = Test-BmcToolAccess -Config $config -ProxyUrl $EffectiveProxy -NexusEnabled $NexusOn
        }
    }

    if ($ForceScenario -eq 'Home') {
        Out-Debug "Decision: -Scenario Home -> Direct Access, public package indexes."
        Enable-BmcDirectAccess
        Set-BmcNexusConfig -Config $config -Enabled $false
        & $checkTools '' $false $SkipToolCheck.IsPresent
        return
    }

    if ($ForceScenario -eq 'Office') {
        Out-Debug "Decision: -Scenario Office -> start Px without probing the PAC endpoint (PAC may be empty)."
        if (-not $pacUrl) {
            Out-Warn "No PAC URL in the registry; Px starts with an empty --pac and relies on its own proxy discovery."
        }
        $targetPac = if ($pacUrl) { $pacUrl } else { '' }
        $pxBinary = Install-BmcPxProxy
        $pxProcess = Get-BmcRunningPxProcess -TargetPort $LocalPort
        Write-BmcPxStateDebug -Label 'before launch' -LocalPort $LocalPort -Process $pxProcess
        if (-not $pxProcess) {
            Out-Info "Starting Px Proxy process..."
            $startArgs = Get-BmcPxArgument -PacUrl $targetPac -LocalPort $LocalPort `
                -LogLevel $effectiveLogLevel -IdleSeconds $effectiveIdle -SockTimeoutSeconds $effectiveSockTimeout
            Write-BmcPxLaunchDebug -Binary $pxBinary -ArgumentList $startArgs -LocalPort $LocalPort `
                -PacUrl $targetPac -Setting $pxSettings
            Start-Process -FilePath $pxBinary -ArgumentList $startArgs -WindowStyle Hidden
            Start-Sleep -Seconds 2

            $pxProcess = Get-BmcRunningPxProcess -TargetPort $LocalPort
            Write-BmcPxStateDebug -Label 'after launch (2s)' -LocalPort $LocalPort -Process $pxProcess
            if (-not $pxProcess) {
                Out-Err "Failed to start Px Proxy."
                Enable-BmcDirectAccess
                Set-BmcNexusConfig -Config $config -Enabled $false
                & $checkTools '' $false $SkipToolCheck.IsPresent
                return
            }
        }

        Out-Succ "Px Proxy is running and operational."
        if ($pxProcess -and ($null -eq $startArgs)) {
            Out-Debug "Px was already running; nothing was passed to it by this run (it keeps the settings it started with)."
        }
        Restore-BmcProxyEnvironment -LocalPort $LocalPort
        $nexusEnabled = if ($scenarioConfig) { [bool]$scenarioConfig.nexus } else { $false }
        Set-BmcNexusConfig -Config $config -Enabled $nexusEnabled
        & $checkTools "http://127.0.0.1:$LocalPort" $nexusEnabled $SkipToolCheck.IsPresent
        return
    }

    # 1. Corporate PAC File from the Windows Registry
    if (-not $pacUrl) {
        Out-Debug "Decision: no PAC URL in the registry -> Direct Access (Nexus off)."
        Out-Warn "No corporate PAC file detected in Windows Registry."
        Enable-BmcDirectAccess
        Set-BmcNexusConfig -Config $config -Enabled $false
        & $checkTools '' $false $SkipToolCheck.IsPresent
        return
    }

    Out-Info "PAC File located: $pacUrl"

    # Home-like scenarios explicitly request direct access regardless of PAC presence.
    if ($scenarioConfig -and $scenarioConfig.proxy -eq 'none') {
        Out-Debug "Decision: scenario '$scenario' has proxy='none' -> Direct Access (Nexus off), Px is not started."
        Out-Info "Scenario '$scenario' requests direct access (proxy=none)."
        if ($scenario -eq 'Home') {
            Out-Warn "A corporate PAC file is configured but the corporate network was not detected. If you are on it, set detection.officeDnsSuffixPattern in $ConfigFilePath (run bmc -JustCheck to list the DNS suffixes and adapters seen)."
        }
        Enable-BmcDirectAccess
        # Invariant: Direct Access implies the corporate Nexus mirror is unreachable, so package
        # managers must fall back to the public indexes regardless of the scenario's 'nexus' flag.
        # This keeps pip/uv/npm working off-network even if the JSON leaves nexus=true for Home.
        Set-BmcNexusConfig -Config $config -Enabled $false
        & $checkTools '' $false $SkipToolCheck.IsPresent
        return
    }

    # 2. Test PAC Endpoint Reachability
    $isPacAlive = Test-BmcPacEndpoint -PacUrl $pacUrl
    Out-Debug "PAC endpoint reachability check for '$pacUrl': $isPacAlive"
    if (-not $isPacAlive) {
        Out-Debug "Decision: PAC endpoint unreachable -> Direct Access (Nexus off)."
        Out-Warn "PAC file endpoint is unreachable. Corporate proxy might be unavailable."
        Enable-BmcDirectAccess
        Set-BmcNexusConfig -Config $config -Enabled $false
        & $checkTools '' $false $SkipToolCheck.IsPresent
        return
    }

    # 3. Provision Px Proxy via Scoop if necessary
    $pxBinary = Install-BmcPxProxy

    # 4. Ensure Px Proxy is Running (Passing --pac directly via CLI)
    Out-Debug "Decision: scenario '$scenario' uses the corporate proxy -> ensure Px is running on port $LocalPort."
    $pxProcess = Get-BmcRunningPxProcess -TargetPort $LocalPort
    Write-BmcPxStateDebug -Label 'before launch' -LocalPort $LocalPort -Process $pxProcess
    if (-not $pxProcess) {
        Out-Info "Starting Px Proxy process with direct PAC file support..."
        $startArgs = Get-BmcPxArgument -PacUrl $pacUrl -LocalPort $LocalPort `
            -LogLevel $effectiveLogLevel -IdleSeconds $effectiveIdle -SockTimeoutSeconds $effectiveSockTimeout
        Write-BmcPxLaunchDebug -Binary $pxBinary -ArgumentList $startArgs -LocalPort $LocalPort `
            -PacUrl $pacUrl -Setting $pxSettings
        Start-Process -FilePath $pxBinary -ArgumentList $startArgs -WindowStyle Hidden
        Start-Sleep -Seconds 2

        $pxProcess = Get-BmcRunningPxProcess -TargetPort $LocalPort
        Write-BmcPxStateDebug -Label 'after launch (2s)' -LocalPort $LocalPort -Process $pxProcess
        if (-not $pxProcess) {
            Out-Err "Failed to start Px Proxy."
            Enable-BmcDirectAccess
            Set-BmcNexusConfig -Config $config -Enabled $false
            & $checkTools '' $false $SkipToolCheck.IsPresent
            return
        }
    }

    Out-Succ "Px Proxy is running and operational."
    if ($pxProcess -and ($null -eq $startArgs)) {
        Out-Debug "Px was already running; nothing was passed to it by this run (it keeps the settings it started with)."
    }

    # 5. Set Environment Variables (and reconfigure tools via Restore-BmcProxyEnvironment).
    Restore-BmcProxyEnvironment -LocalPort $LocalPort

    # 6. Reconfigure Nexus mirrors according to the active scenario.
    $nexusEnabled = if ($scenarioConfig) { [bool]$scenarioConfig.nexus } else { $false }
    Set-BmcNexusConfig -Config $config -Enabled $nexusEnabled

    # 7. Verify that every tool reaches its target through the configured route.
    & $checkTools "http://127.0.0.1:$LocalPort" $nexusEnabled $SkipToolCheck.IsPresent
}

function Get-BmcOrchestrationArgument {
    <#
    .SYNOPSIS
        Builds the splat passed to Start-BmcOrchestration from the script-level parameters.
    .DESCRIPTION
        LogLevel, IdleSeconds and SockTimeoutSeconds are included ONLY when the user passed them
        explicitly. They have defaults in this script, so always forwarding them made every value
        look explicit and the proxy.* settings of the configuration file were never applied.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary] $BoundParameter,

        [int] $Port = 3128,
        [int] $LogLevel = 4,
        [int] $IdleSeconds = 600,
        [int] $SockTimeoutSeconds = 600,
        [string] $Scenario,
        [string] $ConfigPath,
        [bool] $SkipToolCheck = $false
    )

    # Windows PowerShell 5.1: $PSBoundParameters is a Dictionary[string, object] whose
    # Contains(key) is an explicit interface member that PS 5.1 cannot call (PS 7 can). Testing
    # the Keys collection works for every IDictionary on both versions.
    $bound = @($BoundParameter.Keys)

    $result = @{
        LocalPort     = $Port
        SkipToolCheck = $SkipToolCheck
    }
    if ($bound -contains 'LogLevel')           { $result['LogLevel'] = $LogLevel }
    if ($bound -contains 'IdleSeconds')        { $result['IdleSeconds'] = $IdleSeconds }
    if ($bound -contains 'SockTimeoutSeconds') { $result['SockTimeoutSeconds'] = $SockTimeoutSeconds }
    # ValidateSet accepts any casing ('office'); pass the canonical name on.
    if ($Scenario) {
        $result['ForceScenario'] = if ($Scenario -eq 'Office') { 'Office' } else { 'Home' }
    }
    if ($ConfigPath) { $result['ConfigPath'] = $ConfigPath }
    return $result
}

# --- DotSource Guard ---
if ($DotSourceOnly) {
    return
}

# --- DEBUG mode (handled before any orchestration or side effect) ---
# Enabled by the common parameter -Debug (-Debug:$false disables it) or, as with any advanced
# command, by a caller whose $DebugPreference already asks for debug output. In Windows
# PowerShell 5.1 -Debug sets $DebugPreference = 'Inquire', which would make cmdlets prompt on
# their own debug messages; bmc only wants the flag, so the preference is reset.
$debugRequested = if ($PSBoundParameters.ContainsKey('Debug')) {
    [bool]$PSBoundParameters['Debug']
} else {
    $DebugPreference -in 'Continue', 'Inquire', 'Stop'
}

if ($debugRequested) {
    $DebugPreference = 'SilentlyContinue'
    Set-BmcDebugMode -Enabled $true
    Write-BmcStartupDebug -BoundParameter $PSBoundParameters
    Out-Debug "DEBUG tracing enabled."
}

# Legacy positional form `bmc status` maps to -Status.
if ($Command -eq 'status') {
    $Status = [switch]$true
}

# --- Informational switches (handled before any orchestration or side effect) ---
if ($Version) {
    # Emit the raw version to stdout so it is scriptable (e.g. $v = bmc -Version).
    Write-Output $SCRIPT_VERSION
    return
}

if ($Help) {
    # Render the comment-based help of this very script. Get-Help reads the help block above;
    # $PSCommandPath resolves to the running bmc.ps1 regardless of the install location.
    Get-Help -Name $PSCommandPath -Detailed
    return
}

# Core Logic Execution Entrypoint
if ($Status) {
    $statusArgs = @{ TargetPort = $Port }
    if ($ConfigPath) {
        $statusArgs['Path'] = $ConfigPath
    }
    $null = Invoke-BmcStatus @statusArgs
} elseif ($JustCheck) {
    Invoke-BmcDiagnosticCheck -TargetPort $Port
} else {
    try {
        $orchestrationArgs = Get-BmcOrchestrationArgument -BoundParameter $PSBoundParameters `
            -Port $Port -LogLevel $LogLevel -IdleSeconds $IdleSeconds -SockTimeoutSeconds $SockTimeoutSeconds `
            -Scenario $Scenario -ConfigPath $ConfigPath -SkipToolCheck $SkipToolCheck.IsPresent
        Out-Debug "Orchestration arguments: $((($orchestrationArgs.Keys | Sort-Object | ForEach-Object { "$_=$($orchestrationArgs[$_])" }) -join '; '))"
        Start-BmcOrchestration @orchestrationArgs
        Out-Debug "Finished successfully after $($script:BmcDebugClock.ElapsedMilliseconds) ms."
    }
    catch {
        Out-Err "A critical error occurred during orchestration: $_"
        Out-Debug "Exception type: $($_.Exception.GetType().FullName)"
        Out-Debug "At: $($_.InvocationInfo.PositionMessage)"
        Out-Debug "Stack trace: $($_.ScriptStackTrace)"
        Out-Debug "Finished with error after $($script:BmcDebugClock.ElapsedMilliseconds) ms (exit code 1)."
        exit 1
    }
}
