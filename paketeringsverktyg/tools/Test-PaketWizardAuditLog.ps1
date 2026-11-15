#Requires -Version 5.1
<#
.SYNOPSIS
    Verifierar revisionsloggens hashkedja: upptäcker ändrade, borttagna eller infogade händelser.

.EXAMPLE
    .\Test-PaketWizardAuditLog.ps1 -Path \\logserver01\PaketWizardAudit$

.EXAMPLE
    .\Test-PaketWizardAuditLog.ps1 -Path D:\Logg -ComputerName ADMIN01 | Format-List
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Path,
    [string]$ComputerName
)
Import-Module (Join-Path $PSScriptRoot '..\modules\PaketWizard.Audit.psm1') -Force
$results = Test-PwAuditLog -Path $Path -ComputerName $ComputerName
foreach ($r in $results) {
    if ($r.Valid) {
        Write-Host ("[OK]   {0}: {1} händelser i {2} filer ({3} - {4})" -f $r.Computer, $r.Records, $r.Files, $r.FirstEvent, $r.LastEvent) -ForegroundColor Green
    } else {
        Write-Host ("[FEL]  {0}: {1} problem upptäckta" -f $r.Computer, $r.Errors.Count) -ForegroundColor Red
        $r.Errors | ForEach-Object { Write-Host "       $_" -ForegroundColor Red }
    }
}
$results
if ($results | Where-Object { -not $_.Valid }) { exit 2 }
