<#
.SYNOPSIS
  Deploys the collector as a daily Azure Automation runbook with a system-assigned managed identity.
  Requires Az.Accounts, Az.Automation, Az.Resources.

.EXAMPLE
  ./05-Deploy-AzureAutomation.ps1 -SubscriptionId <sub> -ResourceGroup rg-ilm -AutomationAccount aa-ilm -Location swedencentral
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroup,
    [Parameter(Mandatory)][string]$AutomationAccount,
    [string]$Location = 'swedencentral',
    [string]$ConfigPath = "$PSScriptRoot/ilm-config.json",
    [string]$RunTimeLocal = '06:00',
    [string]$TimeZone = 'Europe/Stockholm'
)
$ErrorActionPreference = 'Stop'
Connect-AzAccount -Subscription $SubscriptionId | Out-Null
if (-not (Get-AzResourceGroup -Name $ResourceGroup -ErrorAction SilentlyContinue)) { New-AzResourceGroup -Name $ResourceGroup -Location $Location | Out-Null }
$aa = Get-AzAutomationAccount -ResourceGroupName $ResourceGroup -Name $AutomationAccount -ErrorAction SilentlyContinue
if (-not $aa) { $aa = New-AzAutomationAccount -ResourceGroupName $ResourceGroup -Name $AutomationAccount -Location $Location -AssignSystemIdentity }
$miObjectId = $aa.Identity.PrincipalId
Write-Host "Managed identity object id: $miObjectId  -> run 02-Grant-Permissions.ps1 with it." -ForegroundColor Yellow

# Modules for the PowerShell 7.2 runtime: Microsoft.Graph.Authentication from the Gallery + ILM.Common (zip it)
New-AzAutomationModule -ResourceGroupName $ResourceGroup -AutomationAccountName $AutomationAccount -Name 'Microsoft.Graph.Authentication' `
    -ContentLinkUri 'https://www.powershellgallery.com/api/v2/package/Microsoft.Graph.Authentication' -RuntimeVersion '7.2' | Out-Null
Write-Host "Upload ILM.Common.psm1 as a module: zip it as ILM.Common.zip (folder ILM.Common/ILM.Common.psm1), then Portal > Modules > Add (runtime 7.2)." -ForegroundColor Yellow

# Config as an Automation variable (read by Get-ILMConfig)
$json = Get-Content $ConfigPath -Raw
if (Get-AzAutomationVariable -ResourceGroupName $ResourceGroup -AutomationAccountName $AutomationAccount -Name 'ILM-Config' -ErrorAction SilentlyContinue) {
    Set-AzAutomationVariable -ResourceGroupName $ResourceGroup -AutomationAccountName $AutomationAccount -Name 'ILM-Config' -Value $json -Encrypted $false | Out-Null
} else {
    New-AzAutomationVariable -ResourceGroupName $ResourceGroup -AutomationAccountName $AutomationAccount -Name 'ILM-Config' -Value $json -Encrypted $false | Out-Null
}

Import-AzAutomationRunbook -ResourceGroupName $ResourceGroup -AutomationAccountName $AutomationAccount -Name 'ILM-Collect' `
    -Path "$PSScriptRoot/03-Collect-ExpiringContent.ps1" -Type PowerShell72 -Published -Force | Out-Null

$start = [datetime]::Today.AddDays(1).Add([timespan]$RunTimeLocal)
New-AzAutomationSchedule -ResourceGroupName $ResourceGroup -AutomationAccountName $AutomationAccount -Name 'ILM-Daily' `
    -StartTime $start -DayInterval 1 -TimeZone $TimeZone -ErrorAction SilentlyContinue | Out-Null
Register-AzAutomationScheduledRunbook -ResourceGroupName $ResourceGroup -AutomationAccountName $AutomationAccount `
    -RunbookName 'ILM-Collect' -ScheduleName 'ILM-Daily' -Parameters @{ Mode = 'Search' } -ErrorAction SilentlyContinue | Out-Null
Write-Host "Runbook 'ILM-Collect' scheduled daily at $RunTimeLocal ($TimeZone)." -ForegroundColor Green
