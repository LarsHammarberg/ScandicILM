<#
.SYNOPSIS
  Daily ILM collector. Finds documents and news pages whose 'Valid until' is expired or within the
  horizon, upserts them into the ILM Register, writes a dated CSV snapshot, and (optionally) e-mails
  each owner a digest.

.DESCRIPTION
  Mode 'Search' (default, fast, tenant-wide): one Microsoft Search KQL query on the refinable date
     managed property mapped from the 'Valid until' crawled property.
  Mode 'Crawl' (fallback, no search schema needed): walks every site/library via Graph and filters on
     the column. Slower; use for validation or before the search mapping is in place.

  Runs unattended in Azure Automation (PowerShell 7.2 runbook, system-assigned managed identity)
  or locally (certificate or interactive).

.EXAMPLE
  ./03-Collect-ExpiringContent.ps1 -ConfigPath ./ilm-config.json -CsvOut ./ilm.csv -NoRegister   # dry run
  ./03-Collect-ExpiringContent.ps1 -Mode Crawl -SendDigest
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = "$PSScriptRoot/ilm-config.json",
    [ValidateSet('Search', 'Crawl')][string]$Mode = 'Search',
    [switch]$SendDigest,
    [switch]$NoRegister,
    [string]$CsvOut
)
$ErrorActionPreference = 'Stop'
if (Test-Path "$PSScriptRoot/ILM.Common.psm1") { Import-Module "$PSScriptRoot/ILM.Common.psm1" -Force }
else { Import-Module ILM.Common }   # Automation: upload the .psm1 as a module

$cfg     = Get-ILMConfig -Path $ConfigPath
$ctx     = Connect-ILMGraph -Config $cfg
$today   = (Get-Date).Date
$nowIso  = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$horizon = $today.AddDays([int]$cfg.HorizonDays)
$mp      = $cfg.ValidUntilManagedProperty
$col     = $cfg.ValidUntilInternalName

function New-ILMRecord {
    param($Title, $Url, $SiteUrl, $SiteTitle, $GraphSiteId, $ListId, $ItemId, $IsNews, $FileType,
          $ValidUntil, $OwnerEmail, $OwnerSource, $EditorEmail, $AuthorEmail, $LastModified)
    $vu   = ([datetime]$ValidUntil).ToLocalTime().Date
    $days = [int]($vu - $today).TotalDays
    $kind = if ($IsNews) { 'News page' } elseif ($Url -match '\.aspx($|\?)') { 'Page' } else { 'Document' }
    $owner = $OwnerEmail; $src = 'ILM owner'
    if (-not $owner) { $owner = $EditorEmail; $src = 'Last editor' }
    if (-not $owner) { $owner = $AuthorEmail; $src = 'Author' }
    if (-not $owner) { $owner = $cfg.Digest.FallbackRecipient; $src = 'Fallback' }
    [pscustomobject]@{
        UniqueKey    = "$GraphSiteId|$ListId|$ItemId".ToLower()
        Title        = if ($Title) { "$Title".Substring(0, [math]::Min(250, "$Title".Length)) } else { Split-Path $Url -Leaf }
        ItemUrl      = $Url
        SiteUrl      = $SiteUrl
        SiteTitle    = $SiteTitle
        GraphSiteId  = $GraphSiteId
        SourceListId = $ListId
        SourceItemId = "$ItemId"
        ContentKind  = $kind
        FileType     = $FileType
        ValidUntil   = $vu
        DaysLeft     = $days
        ILMStatus    = Get-ILMStatus -DaysLeft $days -Config $cfg
        OwnerEmail   = $owner
        OwnerSource  = $src
        LastModified = $LastModified
    }
}

# ---------------------------------------------------------------- Search mode
function Get-ExpiringViaSearch {
    $scope = if ($cfg.IncludeAllSitePages) { '(IsDocument:1 OR ContentClass:STS_ListItem_WebPageLibrary)' } else { '(IsDocument:1 OR PromotedState:2)' }
    $kql = "$mp>=1900-01-01 AND $mp<=$($horizon.ToString('yyyy-MM-dd')) AND $scope"
    Write-Host "KQL: $kql"
    $fields = @('Title', 'Path', 'SPWebUrl', 'SiteTitle', 'SiteId', 'WebId', 'ListId', 'ListItemId', 'FileType',
                'PromotedState', 'EditorOWSUSER', 'AuthorOWSUSER', 'LastModifiedTime', $mp, $cfg.OwnerManagedProperty)
    $from = 0; $size = 200
    do {
        $req = @{
            entityTypes    = @('listItem')
            query          = @{ queryString = $kql }
            fields         = $fields
            from           = $from
            size           = $size
            trimDuplicates = $false
            sortProperties = @(@{ name = $mp; isDescending = $false })
        }
        if ($ctx.AuthType -eq 'AppOnly') { $req.region = $cfg.SearchRegion }   # required for app-only search
        $r = Invoke-ILMGraph -Method POST -Uri '/search/query' -Body @{ requests = @($req) }
        $hc = $r.value[0].hitsContainers[0]
        foreach ($h in $hc.hits) {
            $f = $h.resource.fields
            $path = (Get-ILMField $f 'path'); if (-not $path) { $path = $h.resource.webUrl }
            $web  = Get-ILMField $f 'spWebUrl'
            $host_ = ([uri]$path).Host
            $vu = Get-ILMField $f $mp
            if (-not $vu) { continue }
            if (Test-ILMExcluded -Url $path -Config $cfg) { continue }
            New-ILMRecord -Title (Get-ILMField $f 'title') -Url $path -SiteUrl $web -SiteTitle (Get-ILMField $f 'siteTitle') `
                -GraphSiteId "$host_,$((Get-ILMField $f 'siteId')),$((Get-ILMField $f 'webId'))" `
                -ListId (Get-ILMField $f 'listId') -ItemId (Get-ILMField $f 'listItemId') `
                -IsNews ("$(Get-ILMField $f 'promotedState')" -eq '2') -FileType (Get-ILMField $f 'fileType') -ValidUntil $vu `
                -OwnerEmail (Get-ILMEmailFromUserField (Get-ILMField $f $cfg.OwnerManagedProperty)) `
                -EditorEmail (Get-ILMEmailFromUserField (Get-ILMField $f 'editorOWSUSER')) `
                -AuthorEmail (Get-ILMEmailFromUserField (Get-ILMField $f 'authorOWSUSER')) `
                -LastModified (Get-ILMField $f 'lastModifiedTime')
        }
        $from += $size
    } while ($hc.moreResultsAvailable)
}

# ---------------------------------------------------------------- Crawl mode
function Get-ExpiringViaCrawl {
    $sites = if ($ctx.AuthType -eq 'AppOnly') { Get-ILMGraphPaged "/sites/getAllSites?`$select=id,webUrl,displayName&`$top=500" }
             else { Get-ILMGraphPaged "/sites?search=*&`$select=id,webUrl,displayName&`$top=500" }
    $hdr = @{ Prefer = 'HonorNonIndexedQueriesWarningMayFailRandomly' }
    $limit = $horizon.AddDays(1).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    foreach ($s in $sites) {
        if (Test-ILMExcluded -Url $s.webUrl -Config $cfg) { continue }
        try { $lists = Get-ILMGraphPaged "/sites/$($s.id)/lists?`$select=id,displayName,list" } catch { continue }
        foreach ($l in $lists | Where-Object { -not $_.list.hidden -and $_.list.template -in 'documentLibrary', 'webPageLibrary' }) {
            $cols = Get-ILMGraphPaged "/sites/$($s.id)/lists/$($l.id)/columns?`$select=name,displayName"
            $c = $cols | Where-Object { $_.name -eq $col -or $_.displayName -in $cfg.ValidUntilDisplayNames } | Select-Object -First 1
            if (-not $c) { continue }
            $sel = "Title,FileLeafRef,PromotedState,$($c.name)"
            $uri = "/sites/$($s.id)/lists/$($l.id)/items?`$expand=fields(`$select=$sel)&`$filter=fields/$($c.name) le '$limit'&`$top=500"
            try { $items = Get-ILMGraphPaged -Uri $uri -Headers $hdr }
            catch { Write-Warning "Filter failed on $($s.webUrl) / $($l.displayName): $($_.Exception.Message)"; continue }
            foreach ($i in $items) {
                $vu = Get-ILMField $i.fields $c.name
                if (-not $vu) { continue }
                New-ILMRecord -Title ((Get-ILMField $i.fields 'Title'), (Get-ILMField $i.fields 'FileLeafRef') | Where-Object { $_ } | Select-Object -First 1) `
                    -Url $i.webUrl -SiteUrl $s.webUrl -SiteTitle $s.displayName -GraphSiteId $s.id -ListId $l.id -ItemId $i.id `
                    -IsNews ("$(Get-ILMField $i.fields 'PromotedState')" -eq '2') -FileType ([IO.Path]::GetExtension("$(Get-ILMField $i.fields 'FileLeafRef')").TrimStart('.')) `
                    -ValidUntil $vu -OwnerEmail $null -EditorEmail $i.lastModifiedBy.user.email -AuthorEmail $i.createdBy.user.email `
                    -LastModified $i.lastModifiedDateTime
            }
        }
    }
}

$records = @(if ($Mode -eq 'Search') { Get-ExpiringViaSearch } else { Get-ExpiringViaCrawl })
$records = @($records | Sort-Object UniqueKey -Unique | Sort-Object ValidUntil)
Write-Host "Found $($records.Count) items expiring by $($horizon.ToString('yyyy-MM-dd'))."
$records | Group-Object ILMStatus | Select-Object Name, Count | Format-Table | Out-String | Write-Host

if ($CsvOut) { $records | Export-Csv -Path $CsvOut -NoTypeInformation -Encoding utf8 }
if ($NoRegister) { return $records }

# ---------------------------------------------------------------- Upsert register
$regSite = Resolve-ILMSite -Url $cfg.RegisterSiteUrl
$regList = (Invoke-ILMGraph -Uri "/sites/$($regSite.id)/lists?`$filter=displayName eq '$($cfg.RegisterListName)'&`$select=id").value[0]
$base = "/sites/$($regSite.id)/lists/$($regList.id)/items"
$existing = @{}
Get-ILMGraphPaged -Uri "$($base)?`$expand=fields(`$select=UniqueKey,ILMStatus,LastNotified,ReviewState)&`$top=999" |
    ForEach-Object { if ($_.fields.UniqueKey) { $existing[$_.fields.UniqueKey] = $_ } }

$seen = @{}; $toNotify = New-Object System.Collections.Generic.List[object]
foreach ($rec in $records) {
    $seen[$rec.UniqueKey] = $true
    $fields = [ordered]@{
        Title = $rec.Title; UniqueKey = $rec.UniqueKey; ItemUrl = $rec.ItemUrl; SiteUrl = $rec.SiteUrl
        SiteTitle = $rec.SiteTitle; GraphSiteId = $rec.GraphSiteId; SourceListId = $rec.SourceListId
        SourceItemId = $rec.SourceItemId; ContentKind = $rec.ContentKind; FileType = "$($rec.FileType)"
        ValidUntil = $rec.ValidUntil.ToString('yyyy-MM-ddT00:00:00Z'); DaysLeft = $rec.DaysLeft
        ILMStatus = $rec.ILMStatus; OwnerEmail = $rec.OwnerEmail; OwnerSource = $rec.OwnerSource; LastSeen = $nowIso
    }
    if ($rec.LastModified) { $fields.LastModified = ([datetime]$rec.LastModified).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    $old = $existing[$rec.UniqueKey]
    if ($old) {
        if ($old.fields.ILMStatus -eq 'Resolved') { $fields.ReviewState = 'New'; $fields.ResolvedOn = $null }
        Invoke-ILMGraph -Method PATCH -Uri "$base/$($old.id)/fields" -Body $fields | Out-Null
        $last = $old.fields.LastNotified
    } else {
        $fields.FirstSeen = $nowIso; $fields.ReviewState = 'New'
        $old = Invoke-ILMGraph -Method POST -Uri $base -Body @{ fields = $fields }
        $last = $null
    }
    if ($rec.ILMStatus -in $cfg.Digest.NotifyStatuses -and $last -ne $rec.ILMStatus) {
        $toNotify.Add([pscustomobject]@{ Rec = $rec; RegisterItemId = $old.id })
    }
}
# Items that dropped out (date extended, column cleared, item deleted) -> Resolved
foreach ($k in $existing.Keys) {
    if (-not $seen[$k] -and $existing[$k].fields.ILMStatus -ne 'Resolved') {
        Invoke-ILMGraph -Method PATCH -Uri "$base/$($existing[$k].id)/fields" -Body @{ ILMStatus = 'Resolved'; ResolvedOn = $nowIso } | Out-Null
    }
}

# ---------------------------------------------------------------- Snapshot (trend history for Power BI)
$tmp = Join-Path ([IO.Path]::GetTempPath()) "ilm-$($today.ToString('yyyy-MM-dd')).csv"
$records | Select-Object @{n = 'SnapshotDate'; e = { $today.ToString('yyyy-MM-dd') } }, * | Export-Csv $tmp -NoTypeInformation -Encoding utf8
$snapUri = "https://graph.microsoft.com/v1.0/sites/$($regSite.id)/drive/root:/$([uri]::EscapeDataString($cfg.SnapshotLibraryPath))/$(Split-Path $tmp -Leaf):/content"
# Folder 'ILM Snapshots' in the governance site's default Documents library (created by 01-Provision-ILM.ps1)
try { Invoke-MgGraphRequest -Method PUT -Uri $snapUri -InputFilePath $tmp -ContentType 'text/csv' | Out-Null }
catch { Write-Warning "Snapshot upload failed: $($_.Exception.Message)" }

# ---------------------------------------------------------------- Owner digests
if ($SendDigest -or $cfg.Digest.Enabled) {
    foreach ($grp in $toNotify | Group-Object { $_.Rec.OwnerEmail }) {
        $rows = ($grp.Group | Sort-Object { $_.Rec.DaysLeft } | ForEach-Object {
            $r = $_.Rec
            "<tr><td><a href='$($r.ItemUrl)'>$([System.Net.WebUtility]::HtmlEncode($r.Title))</a></td><td>$($r.ContentKind)</td><td>$($r.SiteTitle)</td><td>$($r.ValidUntil.ToString('yyyy-MM-dd'))</td><td>$($r.ILMStatus)</td></tr>"
        }) -join ''
        $html = @"
<p>The following content you own in SharePoint has a <b>Valid until</b> date that has passed or is coming up.
Please review it: update the content and move the date forward, or archive / delete it.</p>
<table border='1' cellpadding='4' style='border-collapse:collapse'>
<tr><th>Item</th><th>Type</th><th>Site</th><th>Valid until</th><th>Status</th></tr>$rows</table>
<p>Overview: <a href='$($cfg.RegisterSiteUrl)/Lists/$([uri]::EscapeDataString($cfg.RegisterListName))'>ILM Register</a></p>
"@
        $mail = @{
            message = @{
                subject      = "Content review needed: $($grp.Count) item(s) in SharePoint"
                body         = @{ contentType = 'HTML'; content = $html }
                toRecipients = @(@{ emailAddress = @{ address = $grp.Name } })
            }
            saveToSentItems = $false
        }
        try {
            Invoke-ILMGraph -Method POST -Uri "/users/$($cfg.Digest.SenderMailbox)/sendMail" -Body $mail | Out-Null
            foreach ($n in $grp.Group) {
                Invoke-ILMGraph -Method PATCH -Uri "$base/$($n.RegisterItemId)/fields" -Body @{ LastNotified = $n.Rec.ILMStatus } | Out-Null
            }
        } catch { Write-Warning "Digest to $($grp.Name) failed: $($_.Exception.Message)" }
    }
    Write-Host "Digests sent to $(@($toNotify | Group-Object { $_.Rec.OwnerEmail }).Count) owner(s)."
}
Write-Host "Done."
