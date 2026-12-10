#Requires -Version 5.1
#Requires -RunAsAdministrator

<#
.SYNOPSIS
Read-only triage for NemesIIS (CVE-2026-142748) and iis2bleed (CVE-2026-145705) indicators.

.DESCRIPTION
Searches IIS and HTTPERR logs, Windows\Temp and the IIS web roots for the indicators
published on 9-10 December 2026. The script changes nothing and emits one object per hit
to the pipeline; it has no export logic of its own.

A hit needs investigation. No hits does NOT prove the server is clean.

.PARAMETER Since
Only log files written since this date, and web root files created or modified since this
date, are checked. Default 2026-12-08.

.PARAMETER LogPath
One or more folders that contain IIS or HTTPERR logs. Defaults to the standard IIS and
HTTPERR log folders. Pass custom folders if your logs are stored elsewhere.

.EXAMPLE
.\Find-NemesIISIndicator.ps1 | Export-Csv -Path .\triage.csv -NoTypeInformation

Runs the triage with default settings and exports the hits to CSV.

.EXAMPLE
.\Find-NemesIISIndicator.ps1 -Since '2026-12-01' -LogPath 'D:\IISLogs' -Verbose

Checks a custom log folder from 1 December onwards and shows progress.

.OUTPUTS
PSCustomObject with the properties Computer, Check, Path and Detail.

.NOTES
Requires: Windows PowerShell 5.1 or later, local administrator rights.
Read-only: no -WhatIf needed, nothing is modified.

Version: 1.1
Last modified on: 2026-12-10
By Marco Janse and GitHub Copilot

Version history:
1.1 - Renamed from Find-NemesIISIndicators to the singular noun; comment-based help for
      all parameters; approved-verb helper function; ASCII-only regex (unicode escapes);
      validation, verbose output and error handling for applicationHost.config
1.0 - Initial version
#>
[CmdletBinding()]
[OutputType([pscustomobject])]
param(
    [Parameter()]
    [datetime]$Since = '2026-12-08',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string[]]$LogPath = @(
        (Join-Path -Path $env:SystemDrive -ChildPath 'inetpub\logs\LogFiles'),
        (Join-Path -Path $env:SystemRoot -ChildPath 'System32\LogFiles\HTTPERR')
    )
)

function Get-NemesIISHit {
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

# 1. Log patterns. IIS may log characters URL-encoded or decoded, so match both.
#    \u201C \u201D = curly double quotes, \u2028 = line separator, \uFF02 = fullwidth quote.
$patterns = [ordered]@{
    'NemesIIS-UnicodeChars' = '%E2%80%(9C|9D|A8)|%EF%BC%82|[\u201C\u201D\u2028\uFF02]'
    'NemesIIS-CarrierPage'  = 'aspnet_webadmin|/WinSxS/'
    'NemesIIS-CodeInPath'   = 'Shared\W+Sub\W+New|NEMESIIS|__NEM_'
    'NemesIIS-OutputFile'   = '/o_[a-z0-9]{6}\.txt'
    'NemesIIS-Cookieless'   = '/\(X\(A\)\)'
    'iis2bleed-ShortName'   = 'WEB~\d\.CON'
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
    Write-Verbose -Message "Checking $($logs.Count) log file(s) against $($patterns.Count) pattern(s)."
    foreach ($name in $patterns.Keys) {
        $logs |
            Select-String -Pattern $patterns[$name] -Encoding UTF8 |
            ForEach-Object -Process {
                Get-NemesIISHit -Check $name -Path "$($_.Path):$($_.LineNumber)" -Detail $_.Line
            }
    }
}

# 2. Known file names in Windows\Temp (from observed attacks).
Write-Verbose -Message 'Checking Windows\Temp for known file names.'
$tempPattern = '^(o_[a-z0-9]{6}\.txt|KB\d+\.tmp|gp\.exe|svchost\.exe|nm-helper\.exe|install\.ps1)$'
Get-ChildItem -Path (Join-Path -Path $env:SystemRoot -ChildPath 'Temp') -File -Force -ErrorAction SilentlyContinue |
    Where-Object -Property Name -Match -Value $tempPattern |
    ForEach-Object -Process {
        Get-NemesIISHit -Check 'TempFile' -Path $_.FullName -Detail "Created $($_.CreationTime)"
    }

# 3. New or changed server-side files in the IIS web roots.
$configPath = Join-Path -Path $env:SystemRoot -ChildPath 'System32\inetsrv\config\applicationHost.config'
if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
    Write-Warning -Message 'applicationHost.config not found; web roots not checked.'
    return
}

try {
    [xml]$xml = Get-Content -LiteralPath $configPath -Raw -ErrorAction Stop
}
catch {
    Write-Error -Message "Could not read '$configPath': $($_.Exception.Message)"
    return
}

$roots = $xml.SelectNodes('//sites/site/application/virtualDirectory') |
    ForEach-Object -Process { [Environment]::ExpandEnvironmentVariables($_.physicalPath) } |
    Sort-Object -Unique

$extensions = '.aspx', '.ashx', '.asmx', '.asp', '.config', '.dll'
foreach ($root in $roots) {
    Write-Verbose -Message "Checking web root: $root"
    Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object -FilterScript {
            $_.Extension -in $extensions -and
            ($_.CreationTime -ge $Since -or $_.LastWriteTime -ge $Since)
        } |
        ForEach-Object -Process {
            Get-NemesIISHit -Check 'WebRootChange' -Path $_.FullName -Detail "Created $($_.CreationTime), modified $($_.LastWriteTime)"
        }
}
