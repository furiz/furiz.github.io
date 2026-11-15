#Requires -Version 5.1
<#
.SYNOPSIS
    Baslinje för tredjepartsprodukter: lyfter SCCM-/Intune-apparna till den version som winget
    installerar på klienterna.

.DESCRIPTION
    Utan växlar visas bara en statusrapport (ingenting ändras):

        Produkt          Plattform  Nuvarande   Senaste      Status
        Google Chrome    SCCM       130.0.6723  131.0.6778   UpdateAvailable

    -Select     Välj i en lista vilka uppdateringar som ska genomföras (interaktivt, dina behörigheter).
    -Apply      Genomför alla tillgängliga uppdateringar (dina behörigheter).
    -Unattended Schemalagd körning med tjänsteidentitet. Uppdaterar bara om Baseline.AutoApprove = true,
                annars rapporterar den.
    -DryRun     Visar och loggar vad som skulle göras, men skapar ingenting.

.EXAMPLE
    .\Start-PwBaselineUpdate.ps1                         # rapport
    .\Start-PwBaselineUpdate.ps1 -Select                 # välj och genomför
    .\Start-PwBaselineUpdate.ps1 -Apply -ProductId chrome,adobereader -Platform SCCM
    .\Start-PwBaselineUpdate.ps1 -ExportWingetList \\server\WAU\included_apps.txt
#>
[CmdletBinding()]
param(
    [string]$SettingsPath,
    [string]$CatalogPath,
    [ValidateSet('SCCM', 'Intune')][string[]]$Platform,
    [string[]]$ProductId,
    [switch]$Select,
    [switch]$Apply,
    [switch]$Unattended,
    [switch]$DryRun,
    [switch]$UseDeviceCode,
    [string]$ExportWingetList
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if (-not $SettingsPath) { $SettingsPath = Join-Path $PSScriptRoot 'config\settings.json' }
foreach ($m in 'Audit', 'Installer', 'Core', 'Winget', 'Sccm', 'Intune', 'Baseline') {
    Import-Module (Join-Path $PSScriptRoot "modules\PaketWizard.$m.psm1") -Force -DisableNameChecking -Global
}
$Settings = Get-PwSettings -Path $SettingsPath
if (-not $CatalogPath) {
    $CatalogPath = Get-PwSetting $Settings 'Baseline.CatalogPath' 'config\thirdparty-catalog.json'
    if (-not [System.IO.Path]::IsPathRooted($CatalogPath)) { $CatalogPath = Join-Path $PSScriptRoot $CatalogPath }
}

$audit = Initialize-PwAudit -Config $Settings.Audit -ToolVersion (Get-PwToolVersion)
$runMode = 'CommandLine'
if ($Unattended) { $runMode = 'Scheduled' }
Set-PwAuditIdentity -RunMode $runMode

$products = Get-PwCatalog -Path $CatalogPath
$tokenVar = Get-PwSetting $Settings 'Baseline.GitHubTokenEnvVar' 'PW_GITHUB_TOKEN'
$token = [System.Environment]::GetEnvironmentVariable($tokenVar)
Set-PwWingetSource -Repository (Get-PwSetting $Settings 'Baseline.WingetRepository' 'microsoft/winget-pkgs') `
    -Branch (Get-PwSetting $Settings 'Baseline.WingetBranch' 'master') -Token $token

if ($ExportWingetList) {
    $ids = Export-PwWingetIncludeList -Products $products -Path $ExportWingetList
    Write-PwAuditEvent -Action 'Baseline.WingetList.Export' -Outcome 'Success' -Target ([ordered]@{ path = $ExportWingetList }) -Details ([ordered]@{ ids = $ids }) | Out-Null
    Write-Host "Skrev $($ids.Count) winget-ID:n till $ExportWingetList"
}

# Vilka plattformar behövs?
$needed = @($products | Where-Object { (Get-PwSetting $_ 'Enabled' $true) -and (-not $ProductId -or $_.Id -in $ProductId) } |
    ForEach-Object { Get-PwProductPlatforms -Product $_ -Settings $Settings -Only $Platform } | Sort-Object -Unique)
if (-not $needed) { Write-Warning 'Inga aktiverade produkter/plattformar att kontrollera.'; return }

Write-PwAuditEvent -Action 'Baseline.Run.Start' -Outcome 'Started' -Details ([ordered]@{
    mode = $runMode; platforms = $needed; products = $ProductId; apply = [bool]$Apply; select = [bool]$Select; dryRun = [bool]$DryRun; catalog = $CatalogPath
}) | Out-Null

# Anslut
foreach ($plat in $needed) {
    try {
        if ($plat -eq 'SCCM') {
            $c = Connect-PwSccm -SiteCode (Get-PwSetting $Settings 'Sccm.SiteCode') -ProviderMachineName (Get-PwSetting $Settings 'Sccm.ProviderMachineName')
            Set-PwAuditIdentity -SccmSite $c.SiteCode
            Write-PwAuditEvent -Action 'SCCM.Connect' -Outcome 'Success' -Platform 'SCCM' -Target ([ordered]@{ site = $c.SiteCode }) -Details ([ordered]@{ roles = $c.Roles; mode = $runMode }) | Out-Null
        } else {
            $p = @{
                TenantId   = (Get-PwSetting $Settings 'Intune.TenantId')
                ApiVersion = (Get-PwSetting $Settings 'Intune.GraphApiVersion' 'beta')
            }
            if ($Unattended) {
                $p.ClientId = Get-PwSetting $Settings 'Baseline.Unattended.IntuneClientId'
                $p.CertificateThumbprint = Get-PwSetting $Settings 'Baseline.Unattended.IntuneCertificateThumbprint'
                if (-not $p.ClientId -or -not $p.CertificateThumbprint) { throw 'Schemalagd Intune-körning kräver Baseline.Unattended.IntuneClientId och IntuneCertificateThumbprint.' }
            } else {
                $p.ClientId = Get-PwSetting $Settings 'Intune.ClientId' ''
                $p.UseDeviceCode = [bool]$UseDeviceCode
            }
            $c = Connect-PwIntune @p
            Set-PwAuditIdentity -CloudUpn $c.Upn -CloudObjectId $c.ObjectId -TenantId $c.TenantId
            Write-PwAuditEvent -Action 'Intune.Connect' -Outcome 'Success' -Platform 'Intune' -Target ([ordered]@{ tenantId = $c.TenantId }) -Details ([ordered]@{ identity = $c.Upn; appOnly = $c.AppOnly; scopes = $c.Scopes; mode = $runMode }) | Out-Null
        }
    } catch {
        $o = 'Failure'; if (Test-PwIsAccessDenied $_) { $o = 'Denied' }
        Write-PwAuditEvent -Action "$plat.Connect" -Outcome $o -Platform $plat -Message $_.Exception.Message | Out-Null
        Write-Warning "Kunde inte ansluta till $plat`: $($_.Exception.Message)"
        $needed = @($needed | Where-Object { $_ -ne $plat })
    }
}
if (-not $needed) { throw 'Ingen plattform kunde anslutas.' }

# Status
Write-Host "`nKontrollerar winget-katalogen och nuvarande baslinjer..." -ForegroundColor Cyan
$status = Get-PwBaselineStatus -Products $products -Settings $Settings -Platforms $needed -ProductIds $ProductId
$status | Format-Table Product, Platform, Current, Latest, Status -AutoSize | Out-Host
foreach ($s in $status | Where-Object { $_.Error }) { Write-Warning "$($s.Product) ($($s.Platform)): $($s.Error)" }
foreach ($s in $status | Where-Object { $_.Warnings } | Sort-Object ProductId -Unique) { Write-Warning "$($s.Product): $($s.Warnings)" }

Write-PwAuditEvent -Action 'Baseline.Status' -Outcome 'Info' -Details ([ordered]@{
    rows = @($status | ForEach-Object { [ordered]@{ product = $_.ProductId; platform = $_.Platform; current = $_.Current; latest = $_.Latest; status = $_.Status; error = $_.Error } })
}) | Out-Null

$pending = @($status | Where-Object { $_.Status -in 'UpdateAvailable', 'New' })
$chosen = @()
if ($Select) {
    $chosen = @($pending | Out-GridView -Title 'Välj vilka baslinjer som ska lyftas (Ctrl+klick för flera)' -PassThru)
} elseif ($Apply) {
    $chosen = $pending
} elseif ($Unattended) {
    if (Get-PwSetting $Settings 'Baseline.AutoApprove' $false) {
        $chosen = @($pending | Where-Object { $_.Status -eq 'UpdateAvailable' -or (Get-PwSetting $Settings 'Baseline.AutoCreateNew' $false) })
    } else {
        Write-Host 'Baseline.AutoApprove är av: bara rapport. Kör -Select eller -Apply för att genomföra.' -ForegroundColor Yellow
    }
}

$results = @()
foreach ($row in $chosen) {
    $prod = $products | Where-Object { $_.Id -eq $row.ProductId } | Select-Object -First 1
    Write-Host "`n>> $($row.Product) ($($row.Platform)): $($row.Current) -> $($row.Latest)" -ForegroundColor Cyan
    $r = Invoke-PwBaselineProduct -Product $prod -Platform $row.Platform -Settings $Settings -DryRun:$DryRun
    $color = 'Green'; if ($r.Status -eq 'Failed') { $color = 'Red' }
    Write-Host "   $($r.Status): $($r.Message)" -ForegroundColor $color
    $results += $r
}

# Rapport
$reportFolder = Expand-PwPath (Get-PwSetting $Settings 'Baseline.ReportFolder' '')
if ($reportFolder) {
    try {
        if (-not (Test-Path -LiteralPath $reportFolder)) { New-Item -ItemType Directory -Path $reportFolder -Force | Out-Null }
        $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
        $status | Export-Csv -LiteralPath (Join-Path $reportFolder "baslinje-status-$stamp.csv") -NoTypeInformation -Encoding UTF8 -Delimiter ';'
        if ($results) { $results | Export-Csv -LiteralPath (Join-Path $reportFolder "baslinje-resultat-$stamp.csv") -NoTypeInformation -Encoding UTF8 -Delimiter ';' }
    } catch { Write-Warning "Kunde inte skriva rapport: $($_.Exception.Message)" }
}

$failed = @($results | Where-Object { $_.Status -eq 'Failed' }).Count + @($status | Where-Object { $_.Status -eq 'Error' }).Count
Write-PwAuditEvent -Action 'Baseline.Run.Complete' -Outcome $(if ($failed) { 'Failure' } else { 'Success' }) -Details ([ordered]@{
    checked = $status.Count; pending = $pending.Count; applied = $results.Count; failed = $failed
    results = @($results | ForEach-Object { [ordered]@{ product = $_.ProductId; platform = $_.Platform; from = $_.From; to = $_.To; status = $_.Status; correlationId = $_.CorrelationId } })
}) | Out-Null
if ('Intune' -in $needed) { Disconnect-PwIntune }
Write-PwAuditEvent -Action 'Session.End' -Outcome 'Info' -Message 'Baslinjekörning avslutad' | Out-Null
$results
if ($failed) { exit 1 }
