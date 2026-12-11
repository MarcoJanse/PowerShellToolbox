#Requires -Version 5.1
#Requires -RunAsAdministrator

<#
.SYNOPSIS
Read-only triage for the IIS vulnerability CVE-2026-105519.

.DESCRIPTION
Checks four things and emits one object per finding to the pipeline:

1. PatchStatus   - is the OS build at or above the 10 December 2026 out-of-band update?
2. Exposure-*    - web.config files that use Forms authentication or deny rules.
3. Log-*         - IIS and HTTPERR log lines that resemble the pattern in Microsoft's
                   Azure WAF rule for this CVE (adapted to the log format).
4. WebRootChange - new or changed server-side files in the IIS web roots.

Microsoft has published no indicators of compromise for this CVE. A hit needs
investigation. No hits does NOT prove the server is clean: IIS may log a rewritten
path, and an access bypass can leave no file or process behind.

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
PSCustomObject with the properties Computer, Check, Path and Detail.

.NOTES
Requires: Windows PowerShell 5.1 or later, local administrator rights.
Read-only: no -WhatIf needed, nothing is modified.

Version: 1.0
Last modified on: 2026-12-11
By Marco Janse and Claude

Version history:
1.0 - Initial version
#>
[CmdletBinding()]
[OutputType([pscustomobject])]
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

function Get-IISCveHit {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string]$Check,

        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Detail
    )

    [pscustomobject]@{
        Computer = $env:COMPUTERNAME
        Check    = $Check
        Path     = $Path
        Detail   = $Detail
    }
}

# 1. Patch status. Always emits one object, also when the server is patched.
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
    'Patched'
}
else {
    "NOT PATCHED (needs revision $($minimum[$build]) or later)"
}
Get-IISCveHit -Check 'PatchStatus' -Path "$build.$revision" -Detail $status

# 2. Web roots from applicationHost.config.
$roots = @()
$configPath = Join-Path -Path $env:SystemRoot -ChildPath 'System32\inetsrv\config\applicationHost.config'
if (Test-Path -LiteralPath $configPath -PathType Leaf) {
    try {
        [xml]$xml = Get-Content -LiteralPath $configPath -Raw -ErrorAction Stop
        $roots = @(
            $xml.SelectNodes('//sites/site/application/virtualDirectory') |
                ForEach-Object -Process { [Environment]::ExpandEnvironmentVariables($_.physicalPath) } |
                Sort-Object -Unique
        )
    }
    catch {
        Write-Error -Message "Could not read '$configPath': $($_.Exception.Message)"
    }
}
else {
    Write-Warning -Message 'applicationHost.config not found; web roots not checked.'
}

$extensions = '.aspx', '.ashx', '.asmx', '.asp', '.config', '.dll'
foreach ($root in $roots) {
    Write-Verbose -Message "Checking web root: $root"
    $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue)

    # Exposure: Forms authentication and configuration-based deny rules.
    foreach ($file in ($files | Where-Object -Property Name -EQ -Value 'web.config')) {
        try {
            [xml]$webConfig = Get-Content -LiteralPath $file.FullName -Raw -ErrorAction Stop
        }
        catch {
            Write-Warning -Message "Could not parse '$($file.FullName)'."
            continue
        }
        if ($webConfig.SelectSingleNode("//*[local-name()='authentication' and @mode='Forms']")) {
            Get-IISCveHit -Check 'Exposure-FormsAuth' -Path $file.FullName -Detail 'authentication mode="Forms"'
        }
        if ($webConfig.SelectSingleNode("//*[local-name()='authorization']/*[local-name()='deny']")) {
            Get-IISCveHit -Check 'Exposure-AccessRule' -Path $file.FullName -Detail 'authorization deny rule'
        }
    }

    $files |
        Where-Object -FilterScript {
            $_.Extension -in $extensions -and
            ($_.CreationTime -ge $Since -or $_.LastWriteTime -ge $Since)
        } |
        ForEach-Object -Process {
            Get-IISCveHit -Check 'WebRootChange' -Path $_.FullName -Detail "Created $($_.CreationTime), modified $($_.LastWriteTime)"
        }
}

# 3. Log patterns. The first is adapted from Microsoft's WAF rule: a "/(x(" segment and a
#    path ending in "/..". In W3C logs a space or "?" follows the path.
$patterns = [ordered]@{
    'Log-WafPattern'       = '(?i)(/|\\|%2f|%5c)(\(|%28)[a-z](\(|%28)[^ ?]*(/|\\|%2f|%5c)(\.|%2e){2}( |\?)'
    'Log-CookielessNested' = '(?i)(/|%2f)(\(|%28)[a-z](\(|%28)'
}

Write-Verbose -Message "Searching log files in: $($LogPath -join ', ')"
$logs = @(
    Get-ChildItem -Path $LogPath -Filter '*.log' -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object -Property LastWriteTime -GE -Value $Since
)

if ($logs.Count -eq 0) {
    Write-Warning -Message "No log files found since $Since. Check -LogPath (custom log folders)."
}
else {
    foreach ($name in $patterns.Keys) {
        $logs |
            Select-String -Pattern $patterns[$name] -Encoding UTF8 |
            ForEach-Object -Process {
                Get-IISCveHit -Check $name -Path "$($_.Path):$($_.LineNumber)" -Detail $_.Line
            }
    }
}