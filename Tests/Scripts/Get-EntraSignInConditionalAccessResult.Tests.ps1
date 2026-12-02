#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '6.0.0' }
<#
.SYNOPSIS
Pester 6 tests for Get-EntraSignInConditionalAccessResult.ps1.

.DESCRIPTION
Static checks (parse, parameters, help) plus behavior tests that run a copy of the script
with the '#Requires' line removed and the Graph cmdlets mocked. Never connects to a tenant
and does not need the Microsoft.Graph modules.

Run:
    Invoke-Pester -Path .\Tests\Scripts\Get-EntraSignInConditionalAccessResult.Tests.ps1 -Output Detailed

Version: 1.0
Last modified on: 2026-12-02
By Marco Janse and GitHub Copilot
#>

BeforeAll {
    # BeforeAll runs once before any test. It locates the script under test, parses it
    # for the static checks, builds a runnable copy and defines the Graph stubs/helpers.
    # Locate the script relative to this test file (Tests\Scripts -> repo root).
    $script:ScriptPath = Join-Path $PSScriptRoot '..\..\Scripts\Microsoft365\EntraID\Get-EntraSignInConditionalAccessResult.ps1' |
        Resolve-Path | Select-Object -ExpandProperty Path

    # Parse the script into an AST (syntax tree) without running it. The static tests
    # inspect this tree for parse errors, parameters and blocks.
    $tokens = $null
    $parseErrors = $null
    $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$tokens, [ref]$parseErrors)
    $script:ParseErrors = @($parseErrors)

    # Run a copy without '#Requires' so the Graph modules are not needed
    $script:RunnablePath = Join-Path $TestDrive 'Get-EntraSignInConditionalAccessResult.ps1'
    Get-Content -LiteralPath $script:ScriptPath |
        Where-Object { $_ -notmatch '^\s*#Requires' } |
        Set-Content -LiteralPath $script:RunnablePath

    # Stubs so Pester can mock commands from modules that are not installed (Mock needs
    # an existing command to replace). The real behavior is supplied by the Mock calls.
    function Get-MgContext { }
    function Get-MgAuditLogSignIn { param($Filter, $Top) }

    # Helper that builds a fake sign-in object shaped like what Get-MgAuditLogSignIn
    # returns, with three Conditional Access results (failure, success, notApplied) so
    # the FailedCA/AppliedCA calculated properties can be verified.
    function New-FakeSignIn {
        [CmdletBinding(SupportsShouldProcess)]
        param([string]$Upn, [datetime]$Created, [int]$ErrorCode = 0)
        if (-not $PSCmdlet.ShouldProcess($Upn, 'Create fake sign-in object')) { return }
        [PSCustomObject]@{
            CreatedDateTime                  = $Created
            UserPrincipalName                = $Upn
            AppDisplayName                   = 'Test App'
            Status                           = [PSCustomObject]@{ ErrorCode = $ErrorCode }
            ConditionalAccessStatus          = 'failure'
            AppliedConditionalAccessPolicies = @(
                [PSCustomObject]@{ DisplayName = 'Require MFA'; Result = 'failure' }
                [PSCustomObject]@{ DisplayName = 'Block legacy'; Result = 'success' }
                [PSCustomObject]@{ DisplayName = 'Unused'; Result = 'notApplied' }
            )
        }
    }
}

# Static tests: only read the script, never execute it. They catch broken edits early
# (syntax errors, removed parameters, lost help text).
Describe 'Get-EntraSignInConditionalAccessResult.ps1 (static)' {
    # Any parse error recorded when loading the script fails this test.
    It 'parses without errors' {
        $script:ParseErrors | Should -BeNullOrEmpty
    }

    # Confirms the script is an advanced script ([CmdletBinding()]) and that the two
    # public parameters still exist under their expected names.
    It 'has CmdletBinding and the expected parameters' {
        $attr = $script:Ast.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' }
        $attr | Should -Not -BeNullOrEmpty
        $names = $script:Ast.ParamBlock.Parameters.Name.VariablePath.UserPath
        $names | Should -Contain 'UserPrincipalName'
        $names | Should -Contain 'TimeFrame'
    }

    # Pipeline support relies on a process block; without it only the last piped UPN
    # would be handled.
    It 'has a process block' {
        $script:Ast.ProcessBlock | Should -Not -BeNullOrEmpty
    }

    # Get-Help reads the comment-based help; checks it has a synopsis and the examples
    # (Out-GridView, Export-Csv, failed-only, pipeline).
    It 'has comment-based help with examples' {
        $help = Get-Help -Name $script:ScriptPath -Full
        $help.Synopsis | Should -Not -BeNullOrEmpty
        @($help.examples.example).Count | Should -BeGreaterOrEqual 3
    }
}

# behavior tests: actually run the script copy, with Get-MgContext and
# Get-MgAuditLogSignIn mocked so no tenant is needed.
Describe 'Get-EntraSignInConditionalAccessResult.ps1 (behavior)' {
    # Simulates "no Graph session": Get-MgContext returns nothing.
    Context 'Not connected to Graph' {
        BeforeAll {
            Mock Get-MgContext { $null }
            Mock Get-MgAuditLogSignIn { }
        }

        # The begin block must stop with the 'Not connected' error before any query runs.
        It 'throws and does not query' {
            { & $script:RunnablePath -UserPrincipalName 'a@contoso.com' } | Should -Throw '*Not connected*'
            Should -Invoke Get-MgAuditLogSignIn -Times 0 -Exactly
        }
    }

    # Simulates a valid Graph session; every query returns two sign-ins (an older
    # success and a newer failure with error 50074).
    Context 'Connected to Graph' {
        BeforeAll {
            Mock Get-MgContext { [PSCustomObject]@{ Account = 'test' } }
            Mock Get-MgAuditLogSignIn {
                New-FakeSignIn -Upn 'a@contoso.com' -Created ([datetime]'2026-01-01T10:00:00Z')
                New-FakeSignIn -Upn 'a@contoso.com' -Created ([datetime]'2026-01-01T12:00:00Z') -ErrorCode 50074
            }
        }

        # Checks sorting (newest first) and the calculated properties: Err from
        # Status.ErrorCode, FailedCA only 'failure' policies, AppliedCA everything except
        # 'notApplied' as 'Name=Result'.
        It 'returns entries newest first with the expected properties' {
            $result = @(& $script:RunnablePath -UserPrincipalName 'a@contoso.com')
            $result.Count | Should -Be 2
            $result[0].ErrorCode | Should -Be 50074
            $result[0].LocalTime | Should -BeGreaterThan $result[1].LocalTime
            $result[0].FailedCA | Should -Be 'Require MFA'
            $result[0].AppliedCA | Should -Be 'Require MFA=failure; Block legacy=success'
        }

        # Two UPNs through the pipeline must trigger exactly two Graph queries.
        It 'queries once per piped user' {
            $null = 'a@contoso.com', 'b@contoso.com' | & $script:RunnablePath
            Should -Invoke Get-MgAuditLogSignIn -Times 2 -Exactly
        }

        # Input validation: an apostrophe in the UPN must be doubled in the OData filter,
        # otherwise it would break (or inject into) the query. ParameterFilter inspects
        # the -Filter value the mock received.
        It 'doubles single quotes in the UPN to keep the filter valid' {
            $null = & $script:RunnablePath -UserPrincipalName "o'brien@contoso.com"
            Should -Invoke Get-MgAuditLogSignIn -Times 1 -Exactly -ParameterFilter {
                $Filter -like "*userPrincipalName eq 'o''brien@contoso.com'"
            }
        }

        # The [ValidateRange(1, 8760)] attribute must reject 0 before the script body runs.
        It 'rejects a TimeFrame outside 1-8760' {
            { & $script:RunnablePath -UserPrincipalName 'a@contoso.com' -TimeFrame 0 } | Should -Throw
        }
    }
}
