#Requires -Modules Microsoft.Graph.Authentication, Microsoft.Graph.Reports

<#
.SYNOPSIS
Retrieves recent Entra ID sign-in log entries for a single user.

.DESCRIPTION
Queries the Microsoft Graph sign-in logs (Get-MgAuditLogSignIn) for the given user
within the given number of hours back from now. Returns at most
200 entries, newest first, as objects with these properties: LocalTime,
UserPrincipalName, AppDisplayName, Err (status error code), ConditionalAccessStatus,
FailedCA (failed Conditional Access policies) and AppliedCA (applied policies with
their result).

The script only emits objects to the pipeline, so you decide how to present or
export them. It requires an existing Microsoft Graph connection with the
AuditLog.Read.All and Directory.Read.All scopes.

.PARAMETER UserPrincipalName
One or more User Principal Names whose sign-in logs you want to investigate.
Accepts pipeline input (by value or by property name). Prompted for when omitted.

.PARAMETER TimeFrame
How many hours back from now to query log entries (1-8760). Defaults to 24.
Applies to every user; up to 200 entries are returned per user.

.INPUTS
System.String. One or more User Principal Names.

.OUTPUTS
System.Management.Automation.PSCustomObject. One object per sign-in event.

.EXAMPLE
Connect-MgGraph -Scopes 'AuditLog.Read.All', 'Directory.Read.All'
.\Get-EntraSignInConditionalAccessResult.ps1 -UserPrincipalName 'user@contoso.com' -TimeFrame 48 | Out-GridView -Title 'Entra ID sign-ins'

Shows the last 48 hours of sign-ins in an interactive, filterable grid window
(Out-GridView needs a desktop session).

.EXAMPLE
.\Get-EntraSignInConditionalAccessResult.ps1 -UserPrincipalName 'user@contoso.com' | Export-Csv -Path .\SignInLogs.csv -NoTypeInformation -Encoding UTF8

Exports the last 24 hours (the default) of sign-ins to a CSV file.

.EXAMPLE
.\Get-EntraSignInConditionalAccessResult.ps1 -UserPrincipalName 'user@contoso.com' | Where-Object { $_.Err -ne 0 } | Export-Csv -Path .\FailedSignIns.csv -NoTypeInformation

Exports only the failed sign-ins (non-zero error code).

.EXAMPLE
'a@contoso.com', 'b@contoso.com' | .\Get-EntraSignInConditionalAccessResult.ps1 -TimeFrame 12 | Export-Csv -Path .\SignInLogs.csv -NoTypeInformation

Queries several users through the pipeline and exports their combined results.

.NOTES
Version: 1.0
Requires: Microsoft.Graph.Authentication, Microsoft.Graph.Reports

.LINK
https://learn.microsoft.com/powershell/module/microsoft.graph.reports/get-mgauditlogsignin
#>

[CmdletBinding()]
param (
    [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [ValidateNotNullOrEmpty()]
    [Alias('UPN')]
    [string[]]$UserPrincipalName,

    [Parameter(Position = 1)]
    [ValidateRange(1, 8760)]
    [Alias('Hours')]
    [int]$TimeFrame = 24
)

begin {
    $varDateTimeStamp = (Get-Date).AddHours(-$TimeFrame).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

    #Check Graph Connection
    if (-not (Get-Command -Name Get-MgContext -ErrorAction SilentlyContinue) -or -not (Get-MgContext)) {
        throw 'Not connected to Microsoft Graph. Run Connect-MgGraph -Scopes AuditLog.Read.All,Directory.Read.All first.'
    }
}

process {
    foreach ($varUser in $UserPrincipalName) {
        $varUpn = $varUser.Replace("'", "''")

        Get-MgAuditLogSignIn -Filter "createdDateTime ge $varDateTimeStamp and userPrincipalName eq '$varUpn'" -Top 200 |
          Sort-Object CreatedDateTime -Descending |
          Select-Object @{n='LocalTime';e={$_.CreatedDateTime.ToLocalTime()}},
            UserPrincipalName, AppDisplayName,
            @{n='ErrorCode';e={$_.Status.ErrorCode}},
            ConditionalAccessStatus,
            @{n='FailedCA';e={ ($_.AppliedConditionalAccessPolicies | Where-Object Result -eq 'failure' | ForEach-Object DisplayName) -join '; ' }},
            @{n='AppliedCA';e={ ($_.AppliedConditionalAccessPolicies | Where-Object Result -ne 'notApplied' | ForEach-Object { "$($_.DisplayName)=$($_.Result)" }) -join '; ' }}
    }
}