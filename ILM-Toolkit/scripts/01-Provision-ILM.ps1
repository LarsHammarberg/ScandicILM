<#
.SYNOPSIS
  Provisions the ILM metadata model and the central ILM Register.
   - Site columns 'Valid until' (DateOnly) and 'ILM owner' (Person) on each target site
   - Adds both to every visible document library and Site Pages library, to ALL list content types
     (so they appear in the page/document properties pane), indexes 'Valid until', adds it to the default view
   - Creates the governance list 'ILM Register' + snapshot library on the register site

.NOTES
  Requires PnP.PowerShell 2.x+ and your own Entra app registration for PnP (-ClientId).
  Preferred tenant-wide alternative for the columns: publish them from the Content Type Gallery
  (SharePoint admin center > Content services > Content type gallery) in a content type 'ILM Document'.

.EXAMPLE
  ./01-Provision-ILM.ps1 -ClientId <pnp-app-id> -SiteUrls https://ffcg1se.sharepoint.com/sites/Medarbetarhandboken -ProvisionRegister
  ./01-Provision-ILM.ps1 -ClientId <pnp-app-id> -SitesCsv ./sites.csv   # CSV column: Url
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$ClientId,
    [string[]]$SiteUrls,
    [string]$SitesCsv,
    [string]$ConfigPath = "$PSScriptRoot/ilm-config.json",
    [switch]$ProvisionRegister
)
$ErrorActionPreference = 'Stop'
$cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json
if ($SitesCsv) { $SiteUrls += (Import-Csv $SitesCsv).Url }

$vu = $cfg.ValidUntilInternalName
$ow = $cfg.OwnerInternalName
# Fixed GUIDs keep the columns identical on every site (same crawled property, same column in views)
$validUntilXml = "<Field Type='DateTime' ID='{5f3d6c1e-8a4b-4c55-9d1e-2b7a1c0e9a01}' Name='$vu' StaticName='$vu' DisplayName='Valid until' Format='DateOnly' Group='ILM' Description='Date when the content must be reviewed, updated or retired.' />"
$ownerXml      = "<Field Type='User' ID='{5f3d6c1e-8a4b-4c55-9d1e-2b7a1c0e9a02}' Name='$ow' StaticName='$ow' DisplayName='ILM owner' UserSelectionMode='PeopleOnly' Group='ILM' Description='Accountable owner. Falls back to the last editor when empty.' />"

function Ensure-WebField([string]$Xml, [string]$Name) {
    $f = Get-PnPField -Identity $Name -ErrorAction SilentlyContinue
    if (-not $f) { $f = Add-PnPFieldFromXml -FieldXml $Xml; Write-Host "  + site column $Name" }
    return $f
}

function Ensure-ListField($List, $WebField) {
    $ctx = Get-PnPContext
    $listField = Get-PnPField -List $List -Identity $WebField.InternalName -ErrorAction SilentlyContinue
    if (-not $listField) {
        $listField = $List.Fields.Add($WebField)
        $ctx.Load($listField); $ctx.ExecuteQuery()
        Write-Host "    + $($WebField.InternalName) -> $($List.Title)"
    }
    # Make sure every list content type (Document, Site Page, Repost Page, ...) carries the column
    $cts = $List.ContentTypes; $ctx.Load($cts); $ctx.ExecuteQuery()
    foreach ($ct in $cts) {
        if ($ct.Name -eq 'Folder') { continue }
        $links = $ct.FieldLinks; $ctx.Load($links); $ctx.ExecuteQuery()
        if (-not ($links | Where-Object { $_.Id -eq $listField.Id })) {
            $fl = New-Object Microsoft.SharePoint.Client.FieldLinkCreationInformation
            $fl.Field = $listField
            [void]$ct.FieldLinks.Add($fl); $ct.Update($false); $ctx.ExecuteQuery()
        }
    }
    return $listField
}

foreach ($url in $SiteUrls | Select-Object -Unique) {
    Write-Host "Site: $url" -ForegroundColor Cyan
    Connect-PnPOnline -Url $url -ClientId $ClientId -Interactive
    $vuField = Ensure-WebField $validUntilXml $vu
    $owField = Ensure-WebField $ownerXml $ow

    # 101 = Document library, 119 = Site Pages (template ids are language independent)
    $libs = Get-PnPList | Where-Object { -not $_.Hidden -and $_.BaseTemplate -in 101, 119 -and $_.Title -notin 'Form Templates', 'Style Library', 'Site Assets' }
    foreach ($lib in $libs) {
        if ($PSCmdlet.ShouldProcess($lib.Title, 'Add ILM columns')) {
            [void](Ensure-ListField $lib $vuField)
            [void](Ensure-ListField $lib $owField)
            Set-PnPField -List $lib -Identity $vu -Values @{ Indexed = $true } | Out-Null
            $view = Get-PnPView -List $lib | Where-Object DefaultView
            if ($view -and $view.ViewFields -notcontains $vu) {
                Set-PnPView -List $lib -Identity $view.Id -Fields (@($view.ViewFields) + $vu) | Out-Null
            }
        }
    }
}

if ($ProvisionRegister) {
    Write-Host "Register: $($cfg.RegisterSiteUrl)" -ForegroundColor Cyan
    Connect-PnPOnline -Url $cfg.RegisterSiteUrl -ClientId $ClientId -Interactive
    $listName = $cfg.RegisterListName
    if (-not (Get-PnPList -Identity $listName -ErrorAction SilentlyContinue)) {
        New-PnPList -Title $listName -Template GenericList -EnableVersioning | Out-Null
    }
    $statusChoices = @('Expired', 'Due within 7 days', 'Due within 30 days', "Due within $($cfg.HorizonDays) days", 'Resolved')
    $fields = @(
        @{ N = 'UniqueKey';    D = 'Unique key';        T = 'Text' },
        @{ N = 'ItemUrl';      D = 'Item URL';          T = 'Note' },
        @{ N = 'SiteUrl';      D = 'Site URL';          T = 'Text' },
        @{ N = 'SiteTitle';    D = 'Site';              T = 'Text' },
        @{ N = 'GraphSiteId';  D = 'Graph site id';     T = 'Text' },
        @{ N = 'SourceListId'; D = 'Source list id';    T = 'Text' },
        @{ N = 'SourceItemId'; D = 'Source item id';    T = 'Text' },
        @{ N = 'ContentKind';  D = 'Content kind';      T = 'Choice'; C = @('Document', 'News page', 'Page') },
        @{ N = 'FileType';     D = 'File type';         T = 'Text' },
        @{ N = 'ValidUntil';   D = 'Valid until';       T = 'DateTime' },
        @{ N = 'DaysLeft';     D = 'Days left';         T = 'Number' },
        @{ N = 'ILMStatus';    D = 'Status';            T = 'Choice'; C = $statusChoices },
        @{ N = 'OwnerEmail';   D = 'Owner email';       T = 'Text' },
        @{ N = 'OwnerSource';  D = 'Owner source';      T = 'Choice'; C = @('ILM owner', 'Last editor', 'Author', 'Fallback') },
        @{ N = 'LastModified'; D = 'Last modified';     T = 'DateTime' },
        @{ N = 'FirstSeen';    D = 'First seen';        T = 'DateTime' },
        @{ N = 'LastSeen';     D = 'Last seen';         T = 'DateTime' },
        @{ N = 'ResolvedOn';   D = 'Resolved on';       T = 'DateTime' },
        @{ N = 'LastNotified'; D = 'Last notified status'; T = 'Text' },
        @{ N = 'ReviewState';  D = 'Review state';      T = 'Choice'; C = @('New', 'Acknowledged', 'Extended', 'Archived', 'Deleted', 'Exception approved') }
    )
    foreach ($f in $fields) {
        if (Get-PnPField -List $listName -Identity $f.N -ErrorAction SilentlyContinue) { continue }
        $p = @{ List = $listName; InternalName = $f.N; DisplayName = $f.D; Type = $f.T; AddToDefaultView = $true }
        if ($f.C) { $p.Choices = $f.C }
        Add-PnPField @p | Out-Null
        Write-Host "  + $($f.N)"
    }
    foreach ($idx in 'UniqueKey', 'ILMStatus', 'ValidUntil', 'OwnerEmail') {
        Set-PnPField -List $listName -Identity $idx -Values @{ Indexed = $true } | Out-Null
    }
    $viewFields = 'LinkTitle', 'ContentKind', 'SiteTitle', 'ValidUntil', 'DaysLeft', 'ILMStatus', 'OwnerEmail', 'ReviewState'
    $views = @{
        'Expired'             = "<Where><Eq><FieldRef Name='ILMStatus'/><Value Type='Choice'>Expired</Value></Eq></Where><OrderBy><FieldRef Name='ValidUntil'/></OrderBy>"
        'Due within 30 days'  = "<Where><Or><Eq><FieldRef Name='ILMStatus'/><Value Type='Choice'>Due within 7 days</Value></Eq><Eq><FieldRef Name='ILMStatus'/><Value Type='Choice'>Due within 30 days</Value></Eq></Or></Where><OrderBy><FieldRef Name='ValidUntil'/></OrderBy>"
        'My items'            = "<Where><And><Eq><FieldRef Name='OwnerEmail'/><Value Type='Text'>[Me]</Value></Eq><Neq><FieldRef Name='ILMStatus'/><Value Type='Choice'>Resolved</Value></Neq></And></Where>"
    }
    foreach ($v in $views.Keys) {
        if (-not (Get-PnPView -List $listName -Identity $v -ErrorAction SilentlyContinue)) {
            Add-PnPView -List $listName -Title $v -Fields $viewFields -Query $views[$v] | Out-Null
        }
    }
    # Snapshot folder in the site's default 'Documents' library (the collector writes one CSV per day here)
    $docLib = Get-PnPList | Where-Object { $_.BaseTemplate -eq 101 -and -not $_.Hidden } | Sort-Object Created | Select-Object -First 1
    $rootUrl = (Get-PnPProperty -ClientObject $docLib -Property RootFolder).ServerRelativeUrl
    Resolve-PnPFolder -SiteRelativePath ($rootUrl.Substring((Get-PnPWeb).ServerRelativeUrl.TrimEnd('/').Length + 1) + '/' + $cfg.SnapshotLibraryPath) | Out-Null
    Write-Host "Register ready." -ForegroundColor Green
}
Write-Host "Next: map the crawled property to $($cfg.ValidUntilManagedProperty) (ARCHITECTURE.md step 3)." -ForegroundColor Yellow
