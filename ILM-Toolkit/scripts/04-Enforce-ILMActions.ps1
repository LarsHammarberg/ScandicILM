<#
.SYNOPSIS
  Optional enforcement on items that are expired beyond the grace period and not marked
  'Extended' / 'Exception approved' in the ILM Register:
    - Documents: apply a Purview retention label (e.g. one that triggers disposition review)
    - News pages / pages: report only (unpublishing news is an editorial decision)
  Default is WhatIf (config Enforcement.WhatIf = true). Run with -Apply to act.

.NOTES
  Needs WRITE on the content sites (Sites.ReadWrite.All or Sites.Selected per site) - deliberately
  NOT granted by 02-Grant-Permissions.ps1. The retention label must be published to the sites.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = "$PSScriptRoot/ilm-config.json",
    [switch]$Apply
)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/ILM.Common.psm1" -Force
$cfg = Get-ILMConfig -Path $ConfigPath
$null = Connect-ILMGraph -Config $cfg -DelegatedScopes @('Sites.ReadWrite.All')
$whatIf = -not $Apply -or $cfg.Enforcement.WhatIf

$regSite = Resolve-ILMSite -Url $cfg.RegisterSiteUrl
$regList = (Invoke-ILMGraph -Uri "/sites/$($regSite.id)/lists?`$filter=displayName eq '$($cfg.RegisterListName)'&`$select=id").value[0]
$base = "/sites/$($regSite.id)/lists/$($regList.id)/items"
$grace = -[int]$cfg.Enforcement.GraceDaysAfterExpiry

$items = Get-ILMGraphPaged -Uri "$($base)?`$expand=fields&`$top=999" |
    Where-Object { $_.fields.ILMStatus -eq 'Expired' -and [int]$_.fields.DaysLeft -le $grace -and
                   $_.fields.ReviewState -notin 'Extended', 'Exception approved', 'Archived', 'Deleted' }

$report = foreach ($i in $items) {
    $f = $i.fields; $action = 'Report only'; $result = ''
    if ($f.ContentKind -eq 'Document') {
        $action = "Label '$($cfg.Enforcement.RetentionLabelName)'"
        if (-not $whatIf) {
            try {
                $di = Invoke-ILMGraph -Uri "/sites/$($f.GraphSiteId)/lists/$($f.SourceListId)/items/$($f.SourceItemId)/driveItem?`$select=id,parentReference"
                Invoke-ILMGraph -Method PATCH -Uri "/drives/$($di.parentReference.driveId)/items/$($di.id)/retentionLabel" `
                    -Body @{ name = $cfg.Enforcement.RetentionLabelName } | Out-Null
                Invoke-ILMGraph -Method PATCH -Uri "$base/$($i.id)/fields" -Body @{ ReviewState = 'Archived' } | Out-Null
                $result = 'Applied'
            } catch { $result = "Failed: $($_.Exception.Message)" }
        } else { $result = 'WhatIf' }
    }
    [pscustomobject]@{ Title = $f.Title; Kind = $f.ContentKind; DaysLeft = $f.DaysLeft; Owner = $f.OwnerEmail; Action = $action; Result = $result; Url = $f.ItemUrl }
}
$report | Format-Table Title, Kind, DaysLeft, Owner, Action, Result -AutoSize
$report | Export-Csv "./ilm-enforcement-$((Get-Date).ToString('yyyyMMdd')).csv" -NoTypeInformation -Encoding utf8
