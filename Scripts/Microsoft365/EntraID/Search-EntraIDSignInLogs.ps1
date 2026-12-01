#Requires -Modules Microsoft.Graph.Authentication, Microsoft.Graph.Reports

#Variables that will be prompted for the values
[string]$varUpn = Read-Host -Prompt "Enter the User Principal Name of the identity you want to investigate the Sign In Logs of"
[int32]$varTimeFrame = Read-Host -Prompt "Enter the amount of hours back from now you want to query log entries"

#Script executions
$varDateTimeStamp = (Get-Date).AddHours(-$varTimeFrame).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

#Check Graph Connection
if (-not (Get-Command -Name Get-MgContext -ErrorAction SilentlyContinue) -or -not (Get-MgContext)) {
    throw 'Not connected to Microsoft Graph. Run Connect-MgGraph -Scopes AuditLog.Read.All,Directory.Read.All first.'
}

Get-MgAuditLogSignIn -Filter "createdDateTime ge $varDateTimeStamp and userPrincipalName eq '$varUpn'" -Top 200 |
  Sort-Object CreatedDateTime -Descending |
  Select-Object @{n='LocalTime';e={$_.CreatedDateTime.ToLocalTime()}},
    UserPrincipalName, AppDisplayName,
    @{n='Err';e={$_.Status.ErrorCode}},
    ConditionalAccessStatus,
    @{n='FailedCA';e={ ($_.AppliedConditionalAccessPolicies | Where-Object Result -eq 'failure' | ForEach-Object DisplayName) -join '; ' }},
    @{n='AppliedCA';e={ ($_.AppliedConditionalAccessPolicies | Where-Object Result -ne 'notApplied' | ForEach-Object { "$($_.DisplayName)=$($_.Result)" }) -join '; ' }}