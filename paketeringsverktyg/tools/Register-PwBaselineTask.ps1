#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Skapar en schemalagd aktivitet som kör baslinjekontrollen dagligen med en tjänsteidentitet.

.DESCRIPTION
    Rekommendation: använd ett gMSA (grupphanterat tjänstekonto), så finns inget lösenord att hantera.
    Kontot behöver:
      - SCCM: en egen säkerhetsroll (kopia av "Application Administrator") begränsad med
        säkerhetsomfång till baslinjeapparna och deras collections, samt skriv/ändra på paketkällan.
      - Intune: inga egna rättigheter. Intune-delen körs med appregistreringen + certifikatet i
        settings.json (Baseline.Unattended). Ge kontot läsrätt till certifikatets privata nyckel.
      - Skrivrätt till revisionsloggen och staging-/rapportmapparna.

.EXAMPLE
    .\Register-PwBaselineTask.ps1 -Account 'CONTOSO\gmsa-pwbaseline$' -At '05:40'
#>
param(
    [Parameter(Mandatory)][string]$Account,
    [string]$At = '05:40',
    [string]$TaskName = 'PaketWizard Baslinje',
    [string]$ScriptPath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'Start-PwBaselineUpdate.ps1')
)
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Unattended' -f $ScriptPath) -WorkingDirectory (Split-Path $ScriptPath -Parent)
$trigger = New-ScheduledTaskTrigger -Daily -At $At
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 4) -MultipleInstances IgnoreNew
if ($Account.EndsWith('$')) {
    $principal = New-ScheduledTaskPrincipal -UserId $Account -LogonType Password -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description 'Lyfter SCCM/Intune-baslinjer för tredjepartsprodukter till senaste winget-version. Loggas i PaketWizards revisionslogg.' -Force | Out-Null
} else {
    $cred = Get-Credential -UserName $Account -Message 'Lösenord för tjänstekontot'
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -User $Account -Password $cred.GetNetworkCredential().Password -RunLevel Limited -Description 'Lyfter SCCM/Intune-baslinjer för tredjepartsprodukter till senaste winget-version.' -Force | Out-Null
}
Write-Host "Schemalagd aktivitet '$TaskName' skapad: dagligen $At som $Account." -ForegroundColor Green
