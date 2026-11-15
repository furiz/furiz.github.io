#Requires -Version 5.1
<#
.SYNOPSIS
    PaketWizard: guide för att lägga upp appar i SCCM (Application/Package) och Intune (Win32).

.DESCRIPTION
    Startar det grafiska gränssnittet. Med -JobFile körs ett färdigt jobb utan gränssnitt
    (för scriptade eller upprepade utskick). Allt körs med den inloggade administratörens
    behörigheter och loggas i revisionsloggen.

.PARAMETER SettingsPath
    Sökväg till settings.json. Standard: config\settings.json bredvid skriptet.

.PARAMETER JobFile
    JSON-fil med ett jobb (se examples\). Kör utan gränssnitt.

.PARAMETER DryRun
    Testkörning: validerar och loggar vad som skulle göras, men skapar ingenting.

.PARAMETER UseDeviceCode
    Intune: logga in med enhetskod i stället för inloggningsfönster (t.ex. på en hoppserver utan webbläsare).

.EXAMPLE
    .\Start-PaketWizard.ps1

.EXAMPLE
    .\Start-PaketWizard.ps1 -JobFile .\examples\7zip-sccm.json -DryRun
#>
[CmdletBinding()]
param(
    [string]$SettingsPath,
    [string]$JobFile,
    [switch]$DryRun,
    [switch]$UseDeviceCode
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if (-not $SettingsPath) { $SettingsPath = Join-Path $PSScriptRoot 'config\settings.json' }

foreach ($m in 'Audit', 'Installer', 'Core', 'Winget', 'Sccm', 'Intune') {
    Import-Module (Join-Path $PSScriptRoot "modules\PaketWizard.$m.psm1") -Force -DisableNameChecking -Global
}

$Settings = Get-PwSettings -Path $SettingsPath

try {
    $AuditInfo = Initialize-PwAudit -Config $Settings.Audit -ToolVersion (Get-PwToolVersion)
} catch {
    $msg = "PaketWizard kan inte starta eftersom revisionsloggen inte är tillgänglig:`n`n$($_.Exception.Message)"
    if (-not $JobFile -and (Test-PwIsWindows)) {
        Add-Type -AssemblyName PresentationFramework
        [System.Windows.MessageBox]::Show($msg, 'PaketWizard', 'OK', 'Error') | Out-Null
    }
    throw $msg
}

if ($AuditInfo.UsingFallback) {
    Write-Warning "Central revisionslogg är inte nåbar. Loggar lokalt till $($AuditInfo.LogDirectory). Säkerställ att loggarna samlas in."
}

if (-not $JobFile) {
    # ---------- Grafiskt läge ----------
    if (-not (Test-PwIsWindows)) { throw 'Det grafiska gränssnittet kräver Windows.' }
    if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
        $exe = (Get-Process -Id $PID).Path
        $argList = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath), '-SettingsPath', ('"{0}"' -f $SettingsPath))
        if ($DryRun) { $argList += '-DryRun' }
        if ($UseDeviceCode) { $argList += '-UseDeviceCode' }
        Start-Process -FilePath $exe -ArgumentList $argList
        return
    }
    . (Join-Path $PSScriptRoot 'ui\Wizard.ps1')
    return
}

# ---------- Kommandoradsläge ----------
if (-not (Test-Path -LiteralPath $JobFile)) { throw "Jobbfilen '$JobFile' hittades inte." }
$raw = Get-Content -LiteralPath $JobFile -Raw -Encoding UTF8 | ConvertFrom-Json
$jobInput = ConvertTo-PwHashtable $raw

$job = New-PwJob
foreach ($k in @($jobInput.Keys)) {
    if ($k -in 'Detection', 'Target' -and $jobInput[$k] -is [hashtable]) {
        foreach ($sub in $jobInput[$k].Keys) { $job[$k][$sub] = $jobInput[$k][$sub] }
    } else { $job[$k] = $jobInput[$k] }
}
foreach ($dt in 'AvailableTime', 'DeadlineTime') {
    if ($job.Target[$dt] -and $job.Target[$dt] -is [string]) { $job.Target[$dt] = [datetime]::Parse($job.Target[$dt], [Globalization.CultureInfo]::InvariantCulture) }
}
if (-not $job.SourceFolder -and $job.SourcePath) { $job.SourceFolder = Split-Path $job.SourcePath -Parent }

# Analysera installationsfilen för logg (signatur, hash) och för att fylla i saknade värden
if ($job.SourcePath -and (Test-Path -LiteralPath $job.SourcePath)) {
    try {
        $info = Get-PwInstallerInfo -Path $job.SourcePath
        $job.Installer = $info
        if (-not $job.InstallerType) { $job.InstallerType = $info.InstallerType }
        foreach ($w in @($info.Warnings)) { Write-Warning $w }
        if ($job.Detection.Type -eq 'MsiProductCode' -and -not $job.Detection.ProductCode) { $job.Detection.ProductCode = $info.ProductCode }
    } catch { Write-Warning "Kunde inte analysera installationsfilen: $($_.Exception.Message)" }
}

# Anslut med den inloggade administratörens identitet
try {
    if ($job.Platform -eq 'SCCM') {
        $c = Connect-PwSccm -SiteCode (Get-PwSetting $Settings 'Sccm.SiteCode') -ProviderMachineName (Get-PwSetting $Settings 'Sccm.ProviderMachineName')
        Set-PwAuditIdentity -SccmSite $c.SiteCode
        Write-PwAuditEvent -Action 'SCCM.Connect' -Outcome 'Success' -Platform 'SCCM' -Target ([ordered]@{ site = $c.SiteCode; provider = $c.Provider }) -Details ([ordered]@{ roles = $c.Roles; mode = 'cli' }) | Out-Null
        Write-Host "Ansluten till SCCM $($c.SiteCode) som $($c.Account)"
    } elseif ($job.Platform -eq 'Intune') {
        $c = Connect-PwIntune -TenantId (Get-PwSetting $Settings 'Intune.TenantId') -ClientId (Get-PwSetting $Settings 'Intune.ClientId' '') -ApiVersion (Get-PwSetting $Settings 'Intune.GraphApiVersion' 'beta') -UseDeviceCode:$UseDeviceCode
        Set-PwAuditIdentity -CloudUpn $c.Upn -CloudObjectId $c.ObjectId -TenantId $c.TenantId
        Write-PwAuditEvent -Action 'Intune.Connect' -Outcome 'Success' -Platform 'Intune' -Target ([ordered]@{ tenantId = $c.TenantId }) -Details ([ordered]@{ upn = $c.Upn; roles = $c.Roles; scopes = $c.Scopes; mode = 'cli' }) | Out-Null
        Write-Host "Inloggad i Intune som $($c.Upn)"
    }
} catch {
    $outcome = 'Failure'
    if (Test-PwIsAccessDenied $_) { $outcome = 'Denied' }
    $plat = 'Tool'
    if ($job.Platform -in 'SCCM', 'Intune') { $plat = $job.Platform }
    Write-PwAuditEvent -Action "$($job.Platform).Connect" -Outcome $outcome -Platform $plat -Message $_.Exception.Message | Out-Null
    throw
}

# I kommandoradsläge bekräftar jobbfilen testningen (TestedConfirmed: true)
try {
    $result = Invoke-PwJob -Job $job -Settings $Settings -DryRun:$DryRun
    Write-Host ''
    Write-Host "Klart. Korrelations-ID: $($result.CorrelationId)" -ForegroundColor Green
    $result
} catch {
    Write-Host "Jobbet misslyckades: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
} finally {
    if ($job.Platform -eq 'Intune') { Disconnect-PwIntune }
    Write-PwAuditEvent -Action 'Session.End' -Outcome 'Info' -Message 'Kommandoradskörning avslutad' | Out-Null
}
