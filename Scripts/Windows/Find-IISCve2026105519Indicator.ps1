#Requires -Version 5.1
#Requires -RunAsAdministrator

<#
.SYNOPSIS
Read-only triage for the IIS vulnerability CVE-2026-105519.

.DESCRIPTION
Shows a report that tells an engineer what to do. Every item has one of these statuses:

ACTION      - do this now, for example install the update.
INVESTIGATE - a person has to look at this. It is not proof of compromise.
INCOMPLETE  - something could not be checked.
OK          - this check found nothing that needs work.
INFO        - background and limits of the scan.

The checks:

1. WindowsBuildStatus - does the OS build meet the 10 December 2026 out-of-band update revision?
2. Exposure-*         - web.config files that use Forms authentication or deny rules.
3. Log-*              - IIS and HTTPERR log lines that resemble the pattern in Microsoft's
                        Azure WAF rule for this CVE (adapted to the log format).
4. WebRootChange      - new or changed server-side files in the IIS web roots.

The script never reports a server as safe. The best result is NO ACTION FOUND.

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

.PARAMETER PassThru
Return one object per item instead of showing the report, for CSV export or filtering.

.EXAMPLE
.\Find-IISCve2026105519Indicator.ps1

Shows the report on screen.

.EXAMPLE
.\Find-IISCve2026105519Indicator.ps1 -PassThru | Export-Csv -Path .\triage.csv -NoTypeInformation

Runs the triage and exports all items to CSV.

.EXAMPLE
.\Find-IISCve2026105519Indicator.ps1 -Since '2026-11-01' -LogPath 'D:\IISLogs' -Verbose

Checks a custom log folder from 1 November onwards and shows progress.

.OUTPUTS
None by default; the report is written to the host. With -PassThru: PSCustomObject with the
properties Computer, Status, Check, Path, Detail, Action and Reference. Log items do not
include the full source log line; use Path to review it under the appropriate access controls.

.NOTES
Requires: Windows PowerShell 5.1 or later, local administrator rights.
Read-only: no -WhatIf needed, nothing is modified.

Version: 2.0
Last modified on: 2026-12-11
By Marco Janse and Claude

Version history:
1.0 - Initial version
1.1 - Report incomplete scans, reduce log I/O, and avoid returning full log lines
1.2 - Warn that IIS can log a rewritten path; ignore a missing default HTTPERR folder
1.3 - Scan all distinct web roots and remove duplicate findings from output
1.4 - Fix log search that never matched: both patterns were joined into one;
      remove duplicate findings that differ only in letter case
2.0 - Readable report with a verdict, actions and references; objects only with -PassThru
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
    ),

    [Parameter()]
    [switch]$PassThru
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

# One assessed item: a finding plus what to do with it.
function Get-IISCveRow {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [string]$ComputerName,
        [string]$Status,
        [string]$Check,
        [string]$Path,
        [string]$Detail,
        [string]$Action,
        [string]$Reference
    )

    [PSCustomObject]@{
        Computer  = $ComputerName
        Status    = $Status
        Check     = $Check
        Path      = $Path
        Detail    = $Detail
        Action    = $Action
        Reference = $Reference
    }
}

# Turns raw findings into statuses and actions, and adds a row for checks that found nothing.
function Get-IISCveAssessment {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter()]
        [AllowEmptyCollection()]
        [PSCustomObject[]]$Finding,

        [Parameter(Mandatory)]
        [ValidateSet('Current', 'Outdated', 'Unknown')]
        [string]$BuildState,

        [Parameter()]
        [string]$Kb,

        [Parameter()]
        [bool]$IisFound,

        [Parameter()]
        [int]$LogFileCount,

        [Parameter()]
        [string]$ComputerName
    )

    $advisory = 'https://msrc.microsoft.com/update-guide/vulnerability/CVE-2026-105519'
    $guidance = 'https://www.microsoft.com/en-us/msrc/blog/2026/12/customer-guidance-for-the-out-of-band-iis-security-update-cve-2026-105519'
    $catalog = "https://www.catalog.update.microsoft.com/Search.aspx?q=$Kb"
    $logCaveat = 'IIS can log a rewritten path, so an attack may not show here. Also review status 200 without a user name on protected pages.'

    foreach ($item in $Finding) {
        $status = 'INVESTIGATE'
        $action = 'Review this item.'
        $reference = $guidance

        switch -Wildcard ($item.Check) {
            'WindowsBuildStatus' {
                if ($BuildState -eq 'Current') {
                    $status = 'OK'
                    $action = 'No update needed for this CVE. Make sure the server restarted after installing.'
                    $reference = $advisory
                }
                elseif ($BuildState -eq 'Outdated') {
                    $status = 'ACTION'
                    $action = "Install $Kb (or a later cumulative update), restart, and run this script again."
                    $reference = $catalog
                }
                else {
                    $action = 'Look up the required update for this Windows build in the advisory.'
                    $reference = $advisory
                }
            }
            'Exposure-*' {
                if ($BuildState -eq 'Outdated') {
                    $status = 'ACTION'
                    $action = 'This app uses a feature the vulnerability targets. Patch first; restrict internet access until then.'
                }
                else {
                    $status = 'INFO'
                    $action = 'This app uses a targeted feature. Check access to protected pages from before the update was installed.'
                }
            }
            'WebRootChange' {
                $action = 'Confirm each file belongs to a known deployment. Treat an unknown script or DLL as a possible web shell.'
            }
            'Log-WafPattern' {
                $action = 'Open these log lines. Check the source IP, status code and what it requested next.'
            }
            'Log-CookielessNested' {
                $action = 'Open these log lines. Legitimate cookieless sessions can also match.'
            }
            'ScanError' {
                $status = 'INCOMPLETE'
                $action = 'Fix the path or permission problem and run the script again.'
            }
        }

        Get-IISCveRow -ComputerName $item.Computer -Status $status -Check $item.Check -Path $item.Path -Detail $item.Detail -Action $action -Reference $reference
    }

    $checks = @($Finding | ForEach-Object -Process { $_.Check })
    $common = @{ ComputerName = $ComputerName; Reference = $guidance }

    if (-not $IisFound) {
        Get-IISCveRow @common -Status 'INFO' -Check 'IIS' -Detail 'IIS configuration not found; web checks were skipped.' -Action 'Confirm that IIS is not installed. Keep Windows up to date.'
    }
    elseif ($checks -notcontains 'ScanError') {
        if (-not ($checks -like 'Exposure-*')) {
            Get-IISCveRow @common -Status 'OK' -Check 'Exposure' -Detail 'No Forms authentication or deny rule in web.config files under the web roots.' -Action 'Install the update anyway; settings stored elsewhere are not checked.'
        }
        if ($checks -notcontains 'WebRootChange') {
            Get-IISCveRow @common -Status 'OK' -Check 'WebRootChange' -Detail 'No new or changed server-side files in the web roots.' -Action 'None.'
        }
    }

    if ($LogFileCount -eq 0) {
        Get-IISCveRow @common -Status 'INCOMPLETE' -Check 'Logs' -Detail 'No log files found for the selected period.' -Action 'Check where IIS writes its logs and pass that folder with -LogPath.'
    }
    elseif (-not ($checks -like 'Log-*')) {
        Get-IISCveRow @common -Status 'INFO' -Check 'Logs' -Detail "No pattern matches in $LogFileCount log file(s)." -Action $logCaveat
    }

    Get-IISCveRow @common -Status 'INFO' -Check 'NotChecked' -Detail 'Not checked: .NET Framework update of 8 December (NemesIIS, CVE-2026-142748), EDR alerts, and successful access bypasses.' -Action 'Check these separately.'
}

# The most urgent status decides the verdict. There is deliberately no "safe" verdict.
function Get-IISCveVerdict {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject[]]$Assessment
    )

    $statuses = @($Assessment | ForEach-Object -Process { $_.Status })
    if ($statuses -contains 'ACTION') {
        'ACTION REQUIRED'
    }
    elseif ($statuses -contains 'INVESTIGATE') {
        'INVESTIGATION NEEDED'
    }
    elseif ($statuses -contains 'INCOMPLETE') {
        'SCAN INCOMPLETE'
    }
    else {
        'NO ACTION FOUND'
    }
}

# Writes the report to the host, most urgent items first.
function Show-IISCveReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject[]]$Assessment,

        [Parameter()]
        [int]$MaxItem = 10
    )

    $order = @{ ACTION = 1; INVESTIGATE = 2; INCOMPLETE = 3; OK = 4; INFO = 5 }
    $color = @{ ACTION = 'Red'; INVESTIGATE = 'Yellow'; INCOMPLETE = 'Magenta'; OK = 'Green'; INFO = 'Gray' }
    $title = @{
        'WindowsBuildStatus'   = 'Windows update'
        'Exposure-FormsAuth'   = 'Forms authentication in use'
        'Exposure-AccessRule'  = 'Access deny rules in use'
        'Exposure'             = 'Exposure settings'
        'WebRootChange'        = 'New or changed web files'
        'Log-WafPattern'       = 'Log lines matching the attack pattern'
        'Log-CookielessNested' = 'Log lines with an unusual cookieless path'
        'Logs'                 = 'Log search'
        'ScanError'            = 'Could not be checked'
        'IIS'                  = 'IIS'
        'NotChecked'           = 'Limits of this scan'
    }

    $verdict = Get-IISCveVerdict -Assessment $Assessment
    $verdictColor = switch ($verdict) {
        'ACTION REQUIRED' { 'Red' }
        'INVESTIGATION NEEDED' { 'Yellow' }
        'SCAN INCOMPLETE' { 'Magenta' }
        default { 'Green' }
    }

    Write-Host ''
    Write-Host "CVE-2026-105519 triage - $($Assessment[0].Computer)"
    Write-Host "RESULT: $verdict" -ForegroundColor $verdictColor

    $groups = $Assessment |
        Group-Object -Property Status, Check |
        Sort-Object -Property @{ Expression = { $order[$_.Group[0].Status] } }, @{ Expression = { $_.Group[0].Check } }

    foreach ($group in $groups) {
        $first = $group.Group[0]
        Write-Host ''
        Write-Host "[$($first.Status)] $($title[$first.Check])" -ForegroundColor $color[$first.Status]
        foreach ($row in ($group.Group | Select-Object -First $MaxItem)) {
            if ($row.Check -like 'Log-*') {
                Write-Host "  $($row.Path)"
            }
            elseif ($row.Check -eq 'WindowsBuildStatus') {
                Write-Host "  Build $($row.Path): $($row.Detail)"
            }
            elseif ($row.Path) {
                Write-Host "  $($row.Path) - $($row.Detail)"
            }
            else {
                Write-Host "  $($row.Detail)"
            }
        }
        if ($group.Count -gt $MaxItem) {
            Write-Host "  ... and $($group.Count - $MaxItem) more (use -PassThru to see all)"
        }
        Write-Host "  Do: $($first.Action)"
    }

    if ($Assessment | Where-Object -Property Status -EQ -Value 'INVESTIGATE') {
        Write-Host ''
        Write-Host 'If anything turns out to be suspicious: isolate the server, keep the logs and involve your security team.'
        Write-Host 'Rotate ASP.NET machine keys and other secrets after cleanup or rebuild.'
    }
    if ($verdict -eq 'NO ACTION FOUND') {
        Write-Host ''
        Write-Host 'NO ACTION FOUND does not prove that the server is clean.'
    }

    Write-Host ''
    Write-Host 'References:'
    $references = @($Assessment | ForEach-Object -Process { $_.Reference })
    $references += 'https://msrc.microsoft.com/update-guide/vulnerability/CVE-2026-105519'
    $references += 'https://www.microsoft.com/en-us/security/blog/2025/02/06/code-injection-attacks-using-publicly-disclosed-asp-net-machine-keys/'
    foreach ($reference in ($references | Select-Object -Unique)) {
        Write-Host "  $reference"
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

# Update package per build. Hotpatch-enrolled servers receive their own package automatically.
$kbByBuild = @{
    14393 = 'KB5143581'; 17763 = 'KB5143582'; 19044 = 'KB5143583'; 19045 = 'KB5143583'
    20348 = 'KB5143584'; 28000 = 'KB5143578'; 26100 = 'KB5143579'; 26200 = 'KB5143579'; 26300 = 'KB5143579'
}
if ($build -eq 26100 -and $isServer) {
    $kbByBuild[26100] = 'KB5143580'
}

$buildState = 'Unknown'
if ($minimum.ContainsKey($build)) {
    $buildState = 'Outdated'
    if ($revision -ge $minimum[$build] -or ($hotpatch -and $revision -eq $hotpatch)) {
        $buildState = 'Current'
    }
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
$iisFound = Test-Path -LiteralPath $configPath -PathType Leaf
if ($iisFound) {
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
        Get-IISCveHit -Check 'ScanError' -Path $configPath -Detail "Could not read IIS configuration: $($_.Exception.Message)"
    }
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

$unique = @(Get-IISCveUniqueFinding -Finding $script:Findings.ToArray())
$assessment = @(
    Get-IISCveAssessment -Finding $unique -BuildState $buildState -Kb $kbByBuild[$build] -IisFound $iisFound -LogFileCount $logCount -ComputerName $env:COMPUTERNAME
)

if ($PassThru) {
    $assessment
}
else {
    Show-IISCveReport -Assessment $assessment
}