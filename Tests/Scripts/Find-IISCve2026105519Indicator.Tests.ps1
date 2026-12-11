#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '6.0.0' }
<#
.SYNOPSIS
Pester 6 checks for Find-IISCve2026105519Indicator.ps1. The scanner is not executed.

.DESCRIPTION
These tests parse and inspect the scanner, then execute only isolated helper functions
extracted from its AST, and its log search against a fake log in TestDrive. They never run
the scanner or touch IIS or server logs, and need no administrator rights. They check syntax, file encoding, parameters, help text, output
shape, design rules, root selection, log pattern search and duplicate finding handling.

Run:
    Invoke-Pester -Path .\Tests\Scripts\Find-IISCve2026105519Indicator.Tests.ps1 -Output Detailed

Version: 2.0
Last modified on: 2026-12-11
By Marco Janse and Claude

Version history:
1.0 - Initial static version for Find-IISCve2026105519Indicator.ps1 v1.0
1.1 - Run the log search against a fake log and check case-insensitive findings (script v1.4)
2.0 - Test statuses and verdict (script v2.0)
#>

BeforeAll {
    $scriptName = 'Find-IISCve2026105519Indicator.ps1'
    $script:ScriptPath = $null
    $searchDir = $PSScriptRoot
    while ($searchDir -and -not $script:ScriptPath) {
        $hit = Get-ChildItem -LiteralPath $searchDir -Filter $scriptName -File -Recurse -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($hit) {
            $script:ScriptPath = $hit.FullName
        }
        elseif (Test-Path -LiteralPath (Join-Path $searchDir '.git')) {
            break
        }
        else {
            $searchDir = Split-Path -Path $searchDir -Parent
        }
    }
    if (-not $script:ScriptPath) {
        throw "Script '$scriptName' not found above $PSScriptRoot."
    }

    $tokens = $null
    $parseErrors = $null
    $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$tokens, [ref]$parseErrors)
    $script:ParseErrors = @($parseErrors)
    $script:ScriptText = Get-Content -LiteralPath $script:ScriptPath -Raw
    $script:Help = $script:Ast.GetHelpContent()
    $script:ParamNames = @($script:Ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })

    $outputTable = $script:Ast.FindAll({
            param($node)
            ($node -is [System.Management.Automation.Language.HashtableAst]) -and
            (@($node.KeyValuePairs | ForEach-Object { $_.Item1.Value }) -contains 'Computer')
        }, $true) | Select-Object -First 1
    $script:OutputColumns = @($outputTable.KeyValuePairs | ForEach-Object { $_.Item1.Value })

    $script:CommandNames = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
            ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })

    $script:HelperFunctionDefinitions = @{}
    foreach ($functionName in 'Get-IISCveScanRoot', 'Get-IISCveUniqueFinding', 'Get-IISCveRow', 'Get-IISCveAssessment', 'Get-IISCveVerdict') {
        $functionAst = $script:Ast.FindAll({
                param($node)
                ($node -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and
                ($node.Name -eq $functionName)
            }, $true) | Select-Object -First 1
        if (-not $functionAst) {
            throw "Helper function '$functionName' not found in '$script:ScriptPath'."
        }
        $script:HelperFunctionDefinitions[$functionName] = $functionAst.Extent.Text
    }
}

Describe 'Find-IISCve2026105519Indicator.ps1' {

    Context 'File' {
        It 'parses without syntax errors' {
            $script:ParseErrors.Count | Should -Be 0
        }

        It 'has a UTF-8 BOM or is ASCII-only (Windows PowerShell 5.1 reads BOM-less UTF-8 as ANSI)' {
            $bytes = [System.IO.File]::ReadAllBytes($script:ScriptPath)
            $hasBom = ($bytes.Length -ge 3) -and ($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)
            $isAscii = -not ($bytes | Where-Object { $_ -gt 127 } | Select-Object -First 1)
            ($hasBom -or $isAscii) | Should -BeTrue
        }

        It 'contains no non-ASCII characters in the code (regex uses unicode escapes)' {
            $script:ScriptText -cmatch '[^\u0000-\u007F]' | Should -BeFalse
        }
    }

    Context 'Requirements and parameters' {
        It 'requires PowerShell 5.1' {
            $script:Ast.ScriptRequirements.RequiredPSVersion | Should -Be ([version]'5.1')
        }

        It 'requires administrator rights' {
            $script:Ast.ScriptRequirements.IsElevationRequired | Should -BeTrue
        }

        It 'uses [CmdletBinding()]' {
            $script:Ast.ParamBlock.Attributes.TypeName.Name | Should -Contain 'CmdletBinding'
        }

        It 'exposes exactly the documented parameters (update this test when you add one)' {
            (($script:ParamNames | Sort-Object) -join ',') | Should -Be 'LogPath,PassThru,Since'
        }

        It 'validates -LogPath as not null or empty' {
            $script:ScriptText | Should -Match '\[ValidateNotNullOrEmpty\(\)\]\s*\[string\[\]\]\$LogPath'
        }
    }

    Context 'Help and header' {
        It 'has a synopsis and a description' {
            $script:Help.Synopsis | Should -Not -BeNullOrEmpty
            $script:Help.Description | Should -Not -BeNullOrEmpty
        }

        It 'documents parameter <_>' -ForEach @('Since', 'LogPath', 'PassThru') {
            $script:Help.Parameters.Keys | Should -Contain $_.ToUpperInvariant()
        }

        It 'has at least one example' {
            @($script:Help.Examples).Count | Should -BeGreaterThan 0
        }

        It 'has a version and last-modified header' {
            $script:ScriptText | Should -Match 'Version:\s*\d+\.\d+'
            $script:ScriptText | Should -Match 'Last modified on:\s*\d{4}-\d{2}-\d{2}'
        }
    }

    Context 'Output columns' {
        It 'emits exactly the documented columns in the documented order (update this test when you add one)' {
            $script:OutputColumns -join ',' | Should -Be 'Computer,Check,Path,Detail'
        }

        It 'emits the documented checks' -ForEach @(
            @{ Check = 'WindowsBuildStatus' }
            @{ Check = 'Exposure-FormsAuth' }
            @{ Check = 'Exposure-AccessRule' }
            @{ Check = 'WebRootChange' }
            @{ Check = 'Log-WafPattern' }
            @{ Check = 'Log-CookielessNested' }
            @{ Check = 'ScanError' }
        ) {
            $script:ScriptText | Should -Match ([regex]::Escape($Check))
        }

        It 'does not report the OS build revision as verified patch installation' {
            $script:ScriptText | Should -Match 'installation and restart are not verified'
        }

        It 'does not include full log lines in findings' {
            $script:ScriptText | Should -Not -Match '-Detail\s+\$_\.Line'
        }

        It 'prohibits DTD processing and external XML resolution' {
            $script:ScriptText | Should -Match 'DtdProcessing\s*=\s*\[System\.Xml\.DtdProcessing\]::Prohibit'
            $script:ScriptText | Should -Match 'XmlResolver\s*=\s*\$null'
        }
    }

    Context 'Scan helpers' {
        It 'keeps nested roots and sibling-prefix paths while removing exact duplicates' {
            . ([scriptblock]::Create($script:HelperFunctionDefinitions['Get-IISCveScanRoot']))

            $roots = @(
                Get-IISCveScanRoot -Root @(
                    'C:\sites'
                    'C:\sites\app'
                    'C:\sites2'
                    'D:\other'
                    'C:\sites'
                )
            )

            $roots.Count | Should -Be 4
            $roots | Should -Contain 'C:\sites'
            $roots | Should -Contain 'C:\sites\app'
            $roots | Should -Contain 'C:\sites2'
            $roots | Should -Contain 'D:\other'
        }

        It 'returns no roots for empty or blank input' {
            . ([scriptblock]::Create($script:HelperFunctionDefinitions['Get-IISCveScanRoot']))

            @(Get-IISCveScanRoot -Root @('', '  ')).Count | Should -Be 0
        }

        It 'removes duplicate findings but preserves distinct paths and checks' {
            . ([scriptblock]::Create($script:HelperFunctionDefinitions['Get-IISCveUniqueFinding']))

            $first = [PSCustomObject]@{
                Computer = 'server1'
                Check    = 'WebRootChange'
                Path     = 'C:\sites\app\page.aspx'
                Detail   = 'recent change'
            }
            $duplicate = [PSCustomObject]@{
                Computer = 'server1'
                Check    = 'WebRootChange'
                Path     = 'C:\sites\app\page.aspx'
                Detail   = 'recent change'
            }
            $differentPath = [PSCustomObject]@{
                Computer = 'server1'
                Check    = 'WebRootChange'
                Path     = 'C:\sites\other\page.aspx'
                Detail   = 'recent change'
            }
            $differentCheck = [PSCustomObject]@{
                Computer = 'server1'
                Check    = 'Exposure-FormsAuth'
                Path     = 'C:\sites\app\page.aspx'
                Detail   = 'recent change'
            }
            $differentDetail = [PSCustomObject]@{
                Computer = 'server1'
                Check    = 'WebRootChange'
                Path     = 'C:\sites\app\page.aspx'
                Detail   = 'different timestamp'
            }

            $unique = @(
                Get-IISCveUniqueFinding -Finding @(
                    $first
                    $duplicate
                    $differentPath
                    $differentCheck
                    $differentDetail
                )
            )

            $unique.Count | Should -Be 4
            ($unique[0].PSObject.Properties.Name -join ',') | Should -Be 'Computer,Check,Path,Detail'
            $unique.Path | Should -Contain 'C:\sites\other\page.aspx'
            $unique.Check | Should -Contain 'Exposure-FormsAuth'
            $unique.Detail | Should -Contain 'different timestamp'
        }
    }

    Context 'Assessment' {
        BeforeEach {
            foreach ($name in 'Get-IISCveRow', 'Get-IISCveAssessment', 'Get-IISCveVerdict') {
                . ([scriptblock]::Create($script:HelperFunctionDefinitions[$name]))
            }
        }

        It 'gives <Expected> for <Check> when the build is <State>' -ForEach @(
            @{ Check = 'WindowsBuildStatus'; State = 'Outdated'; Expected = 'ACTION' }
            @{ Check = 'WindowsBuildStatus'; State = 'Current'; Expected = 'OK' }
            @{ Check = 'WindowsBuildStatus'; State = 'Unknown'; Expected = 'INVESTIGATE' }
            @{ Check = 'Exposure-FormsAuth'; State = 'Outdated'; Expected = 'ACTION' }
            @{ Check = 'Exposure-FormsAuth'; State = 'Current'; Expected = 'INFO' }
            @{ Check = 'WebRootChange'; State = 'Current'; Expected = 'INVESTIGATE' }
            @{ Check = 'Log-WafPattern'; State = 'Current'; Expected = 'INVESTIGATE' }
            @{ Check = 'ScanError'; State = 'Current'; Expected = 'INCOMPLETE' }
        ) {
            $finding = [PSCustomObject]@{ Computer = 'server1'; Check = $Check; Path = 'x'; Detail = 'y' }

            $rows = @(Get-IISCveAssessment -Finding $finding -BuildState $State -IisFound $true -LogFileCount 1 -ComputerName $finding.Computer)

            $rows[0].Status | Should -Be $Expected
            $rows[0].Action | Should -Not -BeNullOrEmpty
        }

        It 'reports no action for a current server without findings' {
            $rows = @(Get-IISCveAssessment -Finding @() -BuildState 'Current' -IisFound $true -LogFileCount 1)

            Get-IISCveVerdict -Assessment $rows | Should -Be 'NO ACTION FOUND'
        }

        It 'reports an incomplete scan when no logs were found' {
            $rows = @(Get-IISCveAssessment -Finding @() -BuildState 'Current' -IisFound $true -LogFileCount 0)

            Get-IISCveVerdict -Assessment $rows | Should -Be 'SCAN INCOMPLETE'
        }
    }

    Context 'Letter case' {
        It 'treats paths that differ only in letter case as one finding' {
            . ([scriptblock]::Create($script:HelperFunctionDefinitions['Get-IISCveUniqueFinding']))

            $findings = foreach ($path in 'C:\sites\Lab\web.config', 'C:\sites\lab\web.config') {
                [PSCustomObject]@{
                    Computer = 'server1'
                    Check    = 'Exposure-FormsAuth'
                    Path     = $path
                    Detail   = 'authentication mode="Forms"'
                }
            }

            $unique = @(Get-IISCveUniqueFinding -Finding $findings)

            $unique.Count | Should -Be 1
            $unique[0].Path | Should -BeExactly 'C:\sites\Lab\web.config'
        }
    }

    Context 'Log search' {
        It 'searches for each pattern separately' {
            $assignment = $script:Ast.Find({
                    param($node)
                    ($node -is [System.Management.Automation.Language.AssignmentStatementAst]) -and
                    ($node.Left.Extent.Text -eq '$patterns')
                }, $true)
            $command = $script:Ast.Find({
                    param($node)
                    ($node -is [System.Management.Automation.Language.CommandAst]) -and
                    ($node.GetCommandName() -eq 'Select-String')
                }, $true)
            $elements = @($command.CommandElements)
            $argument = $null
            for ($i = 0; $i -lt $elements.Count - 1; $i++) {
                if ($elements[$i].Extent.Text -eq '-Pattern') {
                    $argument = $elements[$i + 1].Extent.Text
                }
            }
            $argument | Should -Not -BeNullOrEmpty

            # One line per pattern, plus a normal request that must not match.
            $logFile = Join-Path -Path $TestDrive -ChildPath 'fake.log'
            Set-Content -LiteralPath $logFile -Value @(
                'GET /app\(a(x))/b/.. - 80'
                'GET /(S(abc123))/default.aspx - 80'
                'GET /app/default.aspx - 80'
            )

            # The argument is inserted as written, so PowerShell binds it as it does in the script.
            $search = [scriptblock]::Create(@"
param(`$Path)
$($assignment.Extent.Text)
Select-String -LiteralPath `$Path -Pattern $argument
"@)

            @(& $search $logFile).Count | Should -Be 2
        }
    }

    Context 'Design rules' {
        It 'is read-only: calls no cmdlet that changes state' {
            $forbidden = '^(Remove|Set|New|Move|Rename|Copy|Clear|Stop|Start|Restart|Add|Out)-(?!IISCveHit)'
            $changing = @($script:CommandNames | Where-Object { $_ -match $forbidden -and $_ -ne 'Out-Null' })
            $changing | Should -BeNullOrEmpty
        }

        It 'uses no aliases for common cmdlets' {
            $aliases = @('gci', 'ls', 'dir', 'gc', 'where', '?', '%', 'foreach', 'select', 'sort')
            @($script:CommandNames | Where-Object { $_ -in $aliases }) | Should -BeNullOrEmpty
        }
    }
}