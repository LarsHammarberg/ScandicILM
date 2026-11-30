<#
  ILM.Common.psm1 - shared helpers for the ILM toolkit (Microsoft Graph based).
  Requires: Microsoft.Graph.Authentication (PowerShell 7.2+ recommended)
#>

function Get-ILMConfig {
    param([string]$Path)
    # Azure Automation: config stored as an Automation variable named 'ILM-Config' (JSON string)
    if ($env:AUTOMATION_ASSET_ACCOUNTID -and (Get-Command Get-AutomationVariable -ErrorAction SilentlyContinue)) {
        return (Get-AutomationVariable -Name 'ILM-Config') | ConvertFrom-Json
    }
    if (-not $Path -or -not (Test-Path $Path)) { throw "Config file not found: $Path" }
    return Get-Content $Path -Raw | ConvertFrom-Json
}

function Connect-ILMGraph {
    param($Config, [string[]]$DelegatedScopes = @('Sites.Read.All'))
    if ($env:IDENTITY_ENDPOINT -or $env:MSI_ENDPOINT) {
        # Azure Automation / Azure Functions with system-assigned managed identity
        Connect-MgGraph -Identity -NoWelcome
    }
    elseif ($Config.Auth.CertificateThumbprint -and $Config.Auth.CertificateThumbprint -notlike '<*') {
        Connect-MgGraph -ClientId $Config.Auth.ClientId -TenantId $Config.TenantId `
            -CertificateThumbprint $Config.Auth.CertificateThumbprint -NoWelcome
    }
    else {
        # Interactive, delegated: results are security-trimmed to the signed-in user
        Connect-MgGraph -Scopes $DelegatedScopes -NoWelcome
    }
    $ctx = Get-MgContext
    Write-Verbose "Connected to Graph as $($ctx.Account)$($ctx.ClientId) [$($ctx.AuthType)]"
    return $ctx
}

function Invoke-ILMGraph {
    <# Graph call with retry on throttling / transient errors. Returns PSObject. #>
    param(
        [string]$Method = 'GET',
        [Parameter(Mandatory)][string]$Uri,
        $Body,
        [hashtable]$Headers = @{}
    )
    if ($Uri -notmatch '^https://') { $Uri = "https://graph.microsoft.com/v1.0$Uri" }
    $p = @{ Method = $Method; Uri = $Uri; Headers = $Headers; OutputType = 'PSObject' }
    if ($null -ne $Body) {
        $p.Body = ($Body | ConvertTo-Json -Depth 20 -Compress)
        $p.ContentType = 'application/json'
    }
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        try { return Invoke-MgGraphRequest @p }
        catch {
            $code = $null
            try { $code = [int]$_.Exception.Response.StatusCode } catch {}
            if ($code -in 429, 500, 502, 503, 504 -and $attempt -lt 6) {
                $wait = [math]::Min(60, [math]::Pow(2, $attempt))
                try { if ($_.Exception.Response.Headers.RetryAfter.Delta) { $wait = $_.Exception.Response.Headers.RetryAfter.Delta.TotalSeconds } } catch {}
                Write-Warning "Graph $code on $Method $Uri - retry $attempt in $wait s"
                Start-Sleep -Seconds $wait
            }
            else { throw }
        }
    }
}

function Get-ILMGraphPaged {
    <# Follows @odata.nextLink and returns all 'value' rows. #>
    param([Parameter(Mandatory)][string]$Uri, [hashtable]$Headers = @{})
    $next = $Uri
    while ($next) {
        $r = Invoke-ILMGraph -Uri $next -Headers $Headers
        if ($r.value) { $r.value }
        $next = $r.'@odata.nextLink'
    }
}

function Resolve-ILMSite {
    <# https://tenant.sharepoint.com/sites/x  ->  Graph site object (id = host,siteGuid,webGuid) #>
    param([Parameter(Mandatory)][string]$Url)
    $u = [uri]$Url
    $path = $u.AbsolutePath.TrimEnd('/')
    $rel = if ($path) { "/sites/$($u.Host):$($path)" } else { "/sites/$($u.Host)" }
    Invoke-ILMGraph -Uri "$($rel)?`$select=id,webUrl,displayName"
}

function Get-ILMField {
    <# Case-insensitive property read from a Graph 'fields' bag #>
    param($Bag, [string]$Name)
    if ($null -eq $Bag) { return $null }
    $prop = $Bag.PSObject.Properties | Where-Object { $_.Name -ieq $Name } | Select-Object -First 1
    if ($prop) { return $prop.Value }
    return $null
}

function Get-ILMEmailFromUserField {
    <# Search 'xxxOWSUSER' values look like "user@x.se | Display Name | 693A30..." #>
    param([string]$Value)
    if (-not $Value) { return $null }
    $first = ($Value -split '\|')[0].Trim()
    if ($first -match '@') { return $first.ToLower() }
    return $null
}

function Get-ILMStatus {
    param([int]$DaysLeft, $Config)
    if ($DaysLeft -lt 0) { return 'Expired' }
    if ($DaysLeft -le [int]$Config.Buckets.Due7) { return 'Due within 7 days' }
    if ($DaysLeft -le [int]$Config.Buckets.Due30) { return 'Due within 30 days' }
    return "Due within $($Config.HorizonDays) days"
}

function Test-ILMExcluded {
    param([string]$Url, $Config)
    foreach ($p in $Config.ExcludeSiteUrlPatterns) { if ($Url -like "*$p*") { return $true } }
    return $false
}

Export-ModuleMember -Function *
