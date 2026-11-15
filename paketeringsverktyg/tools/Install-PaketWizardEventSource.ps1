#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Registrerar händelseloggkällan "PaketWizard" i Windows-loggen Application.
    Körs en gång per dator (hoppserver/admin-klient) som lokal administratör.

.DESCRIPTION
    Därefter kan Windows Event Forwarding (WEF) eller en SIEM-agent samla in
    PaketWizard-händelserna. Händelse-ID:
      1000 Session      1100 Inloggning      1200 Jobb
      2000 Skapa        2100 Utskick         2200 Distribution
      2300 Uppladdning  2400 Borttag/återställning
      +4000 = misslyckad åtgärd (t.ex. 6000 = skapa misslyckades)
      +5000 = åtkomst nekad   (t.ex. 7000 = skapa nekades)
#>
param([string]$Source = 'PaketWizard', [string]$LogName = 'Application')

if ([System.Diagnostics.EventLog]::SourceExists($Source)) {
    Write-Host "Källan '$Source' finns redan." -ForegroundColor Green
} else {
    New-EventLog -LogName $LogName -Source $Source
    Write-Host "Källan '$Source' har registrerats i loggen '$LogName'." -ForegroundColor Green
}
