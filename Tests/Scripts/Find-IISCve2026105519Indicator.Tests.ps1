#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '6.0.0' }
<#
.SYNOPSIS
Simple Pester 6 checks for Find-IISCve2026105519Indicator.ps1. Nothing is executed.

.DESCRIPTION
These tests only READ the script (parse it and inspect it). They never run it, never
touch IIS, logs or the file system of the server, and need no administrator rights.
They guard against the things that most often break when the script is edited: syntax,
file encoding, parameters, help text, version header, output columns and the
read-only design.

Run:
    Invoke-Pester -Path .\Tests\Scripts\Find-IISCve2026105519Indicator.Tests.ps1 -Output Detailed

Version: 1.0
Last modified on: 2026-12-11
By Marco Janse and Claude

Version history:
1.0 - Initial static version for Find-IISCve2026105519Indicator.ps1 v1.0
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
            (($script:ParamNames | Sort-Object) -join ',') | Should -Be 'LogPath,Since'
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

        It 'documents parameter <_>' -ForEach @('Since', 'LogPath') {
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
