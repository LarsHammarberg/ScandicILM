<#
.SYNOPSIS
  Grants the collector's managed identity (or app registration) least-privilege Graph access:
   - Sites.Read.All          : read/search every site (tenant-wide inventory)
   - Sites.Selected + 'write': write ONLY to the ILM governance site (register + snapshots)
   - Mail.Send (optional)    : owner digests - restrict to one mailbox with RBAC for Applications
   - Sites.Selected 'write' on content sites is NOT granted here; enforcement (04) needs its own decision.

.EXAMPLE
  ./02-Grant-Permissions.ps1 -ServicePrincipalObjectId <MI object id> -IncludeMailSend
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ServicePrincipalObjectId,
    [string]$ConfigPath = "$PSScriptRoot/ilm-config.json",
    [switch]$IncludeMailSend
)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/ILM.Common.psm1" -Force
$cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json

# Run as a Global/Privileged Role Admin + SharePoint Admin
Connect-MgGraph -Scopes 'Application.Read.All', 'AppRoleAssignment.ReadWrite.All', 'Sites.FullControl.All' -NoWelcome

$graphSp = Get-MgServicePrincipal -Filter "appId eq '00000003-0000-0000-c000-000000000000'"
$mi = Get-MgServicePrincipal -ServicePrincipalId $ServicePrincipalObjectId
$roles = @('Sites.Read.All', 'Sites.Selected')
if ($IncludeMailSend) { $roles += 'Mail.Send' }

$existing = Get-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $mi.Id
foreach ($r in $roles) {
    $role = $graphSp.AppRoles | Where-Object { $_.Value -eq $r -and $_.AllowedMemberTypes -contains 'Application' }
    if ($existing.AppRoleId -contains $role.Id) { Write-Host "= $r already granted"; continue }
    New-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $mi.Id -PrincipalId $mi.Id -ResourceId $graphSp.Id -AppRoleId $role.Id | Out-Null
    Write-Host "+ $r granted"
}

# Sites.Selected: write on the governance site only
$site = Resolve-ILMSite -Url $cfg.RegisterSiteUrl
$body = @{
    roles               = @('write')
    grantedToIdentities = @(@{ application = @{ id = $mi.AppId; displayName = $mi.DisplayName } })
}
Invoke-ILMGraph -Method POST -Uri "/sites/$($site.id)/permissions" -Body $body | Out-Null
Write-Host "+ write on $($cfg.RegisterSiteUrl) (Sites.Selected)"

if ($IncludeMailSend) {
    Write-Host @"

Restrict Mail.Send to the digest mailbox (Exchange Online PowerShell):
  Connect-ExchangeOnline
  New-ManagementScope -Name 'ILM-Sender' -RecipientRestrictionFilter "PrimarySmtpAddress -eq '$($cfg.Digest.SenderMailbox)'"
  New-ServicePrincipal -AppId $($mi.AppId) -ObjectId $($mi.Id) -DisplayName '$($mi.DisplayName)'
  New-ManagementRoleAssignment -App $($mi.AppId) -Role 'Application Mail.Send' -CustomResourceScope 'ILM-Sender'
Then REMOVE the tenant-wide Mail.Send Graph role again so only the scoped RBAC grant remains.
"@ -ForegroundColor Yellow
}
