#Requires -Version 5.1
#Requires -RunAsAdministrator

<#
.SYNOPSIS
Read-only triage for the IIS vulnerability CVE-2026-105519.

.DESCRIPTION
Checks four things and emits one object per finding to the pipeline:

1. WindowsBuildStatus - does the OS build meet the 10 December 2026 out-of-band update revision?
2. Exposure-*    - web.config files that use Forms authentication or deny rules.
3. Log-*         - IIS and HTTPERR log lines that resemble the pattern in Microsoft's
                   Azure WAF rule for this CVE (adapted to the log format).
4. WebRootChange - new or changed server-side files in the IIS web roots.

ScanError findings identify paths that could not be enumerated or read. Review these
before treating the scan as complete. WindowsBuildStatus checks the OS build revision
only; it does not verify update installation state or restart completion.

Microsoft has published WAF request-pattern guidance and Defender detections, but this
script does not query Defender telemetry or provide comprehensive compromise detection.
A hit needs investigation. No hits does NOT prove the server is clean, and an access
bypass can leave no file or process behind.

The Log-* checks are weak. In a lab test on Windows Server 2022 (IIS 10.0), a request
for /lab/(A(x))/admin/.. was written to the IIS log as /lab/, so neither pattern could
match it. Review requests to protected paths separately, for example status 200 with
no user name.

.PARAMETER Since
Only log files written since this date, and web root files created or modified since this
date, are checked. Default 2026-12-01. The start of exploitation is not known.

.PARAMETER LogPath
One or more folders that contain IIS or HTTPERR logs. Defaults to the standard IIS and
HTTPERR log folders.

.EXAMPLE
.\Find-IISCve2026105519Indicator.ps1 | Export-Csv -Path .\triage.csv -NoTypeInformation

Runs the triage with default settings and exports the findings to CSV.

.EXAMPLE
.\Find-IISCve2026105519Indicator.ps1 -Since '2026-11-01' -LogPath 'D:\IISLogs' -Verbose

Checks a custom log folder from 1 November onwards and shows progress.

.OUTPUTS
PSCustomObject with the properties Computer, Check, Path and Detail. Log findings do not
include the full source log line; use Path to review it under the appropriate access controls.

.NOTES
Requires: Windows PowerShell 5.1 or later, local administrator rights.
Read-only: no -WhatIf needed, nothing is modified.

Version: 1.4
Last modified on: 2026-12-11
By Marco Janse and Claude

Version history:
1.0 - Initial version
1.1 - Report incomplete scans, reduce log I/O, and avoid returning full log lines
1.2 - Warn that IIS can log a rewritten path; ignore a missing default HTTPERR folder
1.3 - Scan all distinct web roots and remove duplicate findings from output
1.4 - Fix log search that never matched: both patterns were joined into one;
      remove duplicate findings that differ only in letter case
#>
[CmdletBinding()]
[OutputType([PSCustomObject])]
param(
    [Parameter()]
    [datetime]$Since = '2026-12-01',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string[]]$LogPath = @(
        (Join-Path -Path $env:SystemDrive -ChildPath 'inetpub\logs\LogFiles'),
        (Join-Path -Path $env:SystemRoot -ChildPath 'System32\LogFiles\HTTPERR')
    )
)

# Findings are buffered so overlapping roots can be scanned without duplicating output.
$script:Findings = [System.Collections.Generic.List[object]]::new()

# Creates a consistent pipeline finding; this helper does not change system state.
function Get-IISCveHit {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [string]$Check,

        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Detail
    )

    $finding = [PSCustomObject]@{
        Computer = $env:COMPUTERNAME
        Check    = $Check
        Path     = $Path
        Detail   = $Detail
    }
    [void]$script:Findings.Add($finding)
}

# Keep nested roots so reparse points or other traversal boundaries cannot hide their contents.
function Get-IISCveScanRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()]
        [AllowEmptyCollection()]
        [string[]]$Root
    )

    $Root |
        Where-Object -FilterScript { -not [string]::IsNullOrWhiteSpace($_) } |
        Select-Object -Unique
}

# Windows paths ignore case, so compare findings case-insensitively. Select-Object -Unique does not.
function Get-IISCveUniqueFinding {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter()]
        [AllowEmptyCollection()]
        [PSCustomObject[]]$Finding
    )

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $Finding) {
        $key = $item.Computer, $item.Check, $item.Path, $item.Detail -join '|'
        # HashSet.Add returns $false when the key was seen before; the first spelling is kept.
        if ($seen.Add($key)) {
            $item
        }
    }
}

# Reads XML with DTDs and external entity lookups disabled. The IIS configuration files
# are only parsed in memory; no configuration is written back.
function Read-SafeXmlFile {
    [CmdletBinding()]
    [OutputType([System.Xml.XmlDocument])]
    param(
        [Parameter(Mandatory)]
        [string]$LiteralPath
    )

    # These .NET settings prevent XML input from declaring entities or resolving external resources.
    $settings = [System.Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null

    # XmlReader opens the file for parsing with the restrictions above.
    $reader = [System.Xml.XmlReader]::Create($LiteralPath, $settings)
    try {
        # XmlDocument is used for XPath queries; keep its resolver disabled as well.
        $document = [System.Xml.XmlDocument]::new()
        $document.XmlResolver = $null
        $document.Load($reader)
        $document
    }
    finally {
        # Release the file handle whether parsing succeeds or throws.
        $reader.Dispose()
    }
}

# 1. OS build status. This does not verify update installation or restart completion.
$versionKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$version = Get-ItemProperty -LiteralPath $versionKey
$build = [int]$version.CurrentBuild
$revision = [int]$version.UBR
$isServer = $version.InstallationType -ne 'Client'

# Minimum update build revision per OS build (10 December 2026 out-of-band updates).
$minimum = @{ 14393 = 9784; 17763 = 9625; 19044 = 7943; 19045 = 7943; 20348 = 6019; 28000 = 3782 }
$hotpatch = $null
if ($build -eq 26100 -and $isServer) {
    $minimum[26100] = 34034
    $hotpatch = 33922
}
elseif ($build -in 26100, 26200, 26300) {
    $minimum[$build] = 10251
    $hotpatch = 10187
}

$status = if (-not $minimum.ContainsKey($build)) {
    'UNKNOWN build - check the Microsoft advisory'
}
elseif ($revision -ge $minimum[$build] -or ($hotpatch -and $revision -eq $hotpatch)) {
    'Build meets the known update revision; installation and restart are not verified'
}
else {
    "Build is below the known update revision $($minimum[$build]); installation and restart are not verified"
}
Get-IISCveHit -Check 'WindowsBuildStatus' -Path "$build.$revision" -Detail $status

# 2. Web roots from applicationHost.config.
$roots = @()
$configPath = Join-Path -Path $env:SystemRoot -ChildPath 'System32\inetsrv\config\applicationHost.config'
if (Test-Path -LiteralPath $configPath -PathType Leaf) {
    try {
        $xml = Read-SafeXmlFile -LiteralPath $configPath
        $roots = @(
            $xml.SelectNodes('//sites/site/application/virtualDirectory') |
                # IIS stores paths with variables such as %SystemDrive%; expand them before scanning.
                ForEach-Object -Process { [Environment]::ExpandEnvironmentVariables($_.physicalPath) } |
                Sort-Object
        )
    }
    catch {
        Write-Error -Message "Could not read '$configPath': $($_.Exception.Message)"
    }
}
else {
    Write-Warning -Message 'applicationHost.config not found; web roots not checked.'
}

$scanRoots = @(Get-IISCveScanRoot -Root $roots)

$extensions = '.aspx', '.ashx', '.asmx', '.asp', '.config', '.dll'
foreach ($root in $scanRoots) {
    Write-Verbose -Message "Checking web root: $root"
    # Stream files to avoid holding the whole web tree in memory. Capture access errors
    # so they can be reported as ScanError findings after enumeration completes.
    $enumerationErrors = @()
    Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue -ErrorVariable +enumerationErrors |
        ForEach-Object -Process {
            $file = $_

            if ($file.Name -ieq 'web.config') {
                try {
                    $webConfig = Read-SafeXmlFile -LiteralPath $file.FullName
                    # local-name() makes these XPath checks independent of XML namespace prefixes.
                    if ($webConfig.SelectSingleNode("//*[local-name()='authentication' and @mode='Forms']")) {
                        Get-IISCveHit -Check 'Exposure-FormsAuth' -Path $file.FullName -Detail 'authentication mode="Forms"'
                    }
                    if ($webConfig.SelectSingleNode("//*[local-name()='authorization']/*[local-name()='deny']")) {
                        Get-IISCveHit -Check 'Exposure-AccessRule' -Path $file.FullName -Detail 'authorization deny rule'
                    }
                }
                catch {
                    Get-IISCveHit -Check 'ScanError' -Path $file.FullName -Detail "Could not read or parse web.config: $($_.Exception.Message)"
                }
            }

            if (
                $file.Extension -in $extensions -and
                ($file.CreationTime -ge $Since -or $file.LastWriteTime -ge $Since)
            ) {
                Get-IISCveHit -Check 'WebRootChange' -Path $file.FullName -Detail "Created $($file.CreationTime), modified $($file.LastWriteTime)"
            }
        }

    foreach ($scanError in $enumerationErrors) {
        $errorPath = if ($scanError.TargetObject) { [string]$scanError.TargetObject } else { $root }
        Get-IISCveHit -Check 'ScanError' -Path $errorPath -Detail "Could not enumerate web root '$root': $($scanError.Exception.Message)"
    }
}

# 3. Log patterns. The first is adapted from Microsoft's WAF rule: a "/(x(" segment and a
#    path ending in "/..". In W3C logs a space or "?" follows the path.
$patterns = [ordered]@{
    'Log-WafPattern'       = '(?i)(/|\\|%2f|%5c)(\(|%28)[a-z](\(|%28)[^ ?]*(/|\\|%2f|%5c)(\.|%2e){2}( |\?)'
    'Log-CookielessNested' = '(?i)(/|%2f)(\(|%28)[a-z](\(|%28)'
}

Write-Warning -Message 'IIS can log a rewritten path. No Log-* findings does not rule out exploitation.'
Write-Verbose -Message "Searching log files in: $($LogPath -join ', ')"
$logCount = 0
$logEnumerationErrors = @()
# Capture discovery errors instead of discarding them; report them as ScanError findings below.
Get-ChildItem -LiteralPath $LogPath -Filter '*.log' -Recurse -File -ErrorAction SilentlyContinue -ErrorVariable +logEnumerationErrors |
    Where-Object -FilterScript { $_.LastWriteTime -ge $Since } |
    ForEach-Object -Process {
        $log = $_
        $logCount++
        $searchErrors = @()
        # Select-String reads the log once for either pattern; only matching lines are tested further.
        $logMatches = @(
            Select-String -LiteralPath $log.FullName -Pattern @($patterns.Values) -Encoding UTF8 -ErrorAction SilentlyContinue -ErrorVariable +searchErrors
        )

        foreach ($match in $logMatches) {
            foreach ($name in $patterns.Keys) {
                if ($match.Line -match $patterns[$name]) {
                    Get-IISCveHit -Check $name -Path "$($match.Path):$($match.LineNumber)" -Detail 'Matched the configured request pattern; inspect the source log securely.'
                }
            }
        }

        foreach ($searchError in $searchErrors) {
            Get-IISCveHit -Check 'ScanError' -Path $log.FullName -Detail "Could not search log file: $($searchError.Exception.Message)"
        }
    }

foreach ($scanError in $logEnumerationErrors) {
    # A new server may have no HTTPERR folder yet. A missing custom -LogPath is still reported.
    if (
        -not $PSBoundParameters.ContainsKey('LogPath') -and
        $scanError.Exception -is [System.Management.Automation.ItemNotFoundException] -and
        [string]$scanError.TargetObject -like '*\HTTPERR'
    ) {
        Write-Verbose -Message "Default log folder not found: $($scanError.TargetObject)"
        continue
    }

    $errorPath = if ($scanError.TargetObject) { [string]$scanError.TargetObject } else { ($LogPath -join ', ') }
    Get-IISCveHit -Check 'ScanError' -Path $errorPath -Detail "Could not enumerate log path: $($scanError.Exception.Message)"
}

if ($logCount -eq 0) {
    Write-Warning -Message "No log files found since $Since. Check -LogPath (custom log folders)."
}

Get-IISCveUniqueFinding -Finding $script:Findings.ToArray()