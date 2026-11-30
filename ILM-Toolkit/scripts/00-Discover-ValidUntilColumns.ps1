<#
.SYNOPSIS
  Inventory: which sites / libraries already carry a "Valid until" column, and under which INTERNAL name.
  Run this first - the collector and the search schema mapping depend on a single, consistent internal name.

.EXAMPLE
  ./00-Discover-ValidUntilColumns.ps1 -ConfigPath ./ilm-config.json -OutCsv ./validuntil-inventory.csv
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = "$PSScriptRoot/ilm-config.json",
    [string]$OutCsv = "./validuntil-inventory.csv"
)
Import-Module "$PSScriptRoot/ILM.Common.psm1" -Force
$cfg = Get-ILMConfig -Path $ConfigPath
$ctx = Connect-ILMGraph -Config $cfg

# App-only can enumerate every site; delegated falls back to search (sites the user can see)
$sites = if ($ctx.AuthType -eq 'AppOnly') {
    Get-ILMGraphPaged -Uri "/sites/getAllSites?`$select=id,webUrl,displayName&`$top=500"
} else {
    Get-ILMGraphPaged -Uri "/sites?search=*&`$select=id,webUrl,displayName&`$top=500"
}
$sites = $sites | Where-Object { -not (Test-ILMExcluded -Url $_.webUrl -Config $cfg) }
Write-Host "Scanning $($sites.Count) sites..."

$names = @($cfg.ValidUntilDisplayNames) + $cfg.ValidUntilInternalName
$rows = foreach ($s in $sites) {
    try {
        $lists = Get-ILMGraphPaged -Uri "/sites/$($s.id)/lists?`$select=id,displayName,webUrl,list"
    } catch { Write-Warning "Skip $($s.webUrl): $($_.Exception.Message)"; continue }
    foreach ($l in $lists) {
        if ($l.list.hidden) { continue }
        if ($l.list.template -notin 'documentLibrary', 'webPageLibrary', 'genericList') { continue }
        $cols = Get-ILMGraphPaged -Uri "/sites/$($s.id)/lists/$($l.id)/columns?`$select=name,displayName,dateTime,indexed"
        foreach ($c in $cols) {
            if ($names -contains $c.displayName -or $names -contains $c.name) {
                [pscustomobject]@{
                    SiteTitle     = $s.displayName
                    SiteUrl       = $s.webUrl
                    List          = $l.displayName
                    ListTemplate  = $l.list.template
                    ListUrl       = $l.webUrl
                    InternalName  = $c.name
                    DisplayName   = $c.displayName
                    IsDateColumn  = [bool]$c.dateTime
                    Indexed       = [bool]$c.indexed
                }
            }
        }
    }
}
$rows | Export-Csv -Path $OutCsv -NoTypeInformation -Encoding utf8
$rows | Group-Object InternalName | Select-Object Name, Count | Format-Table
Write-Host "Found $($rows.Count) libraries/lists with the column. Saved to $OutCsv"
if (($rows | Select-Object -ExpandProperty InternalName -Unique).Count -gt 1) {
    Write-Warning "More than one internal name is in use - map ALL of their crawled properties to the same RefinableDate (see ARCHITECTURE.md, step 3)."
}
$rows | Where-Object { -not $_.IsDateColumn } | ForEach-Object { Write-Warning "Not a date column: $($_.ListUrl) ($($_.InternalName))" }
