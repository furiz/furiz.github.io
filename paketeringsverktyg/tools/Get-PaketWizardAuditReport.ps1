#Requires -Version 5.1
<#
.SYNOPSIS
    Sammanställer revisionsloggen: vem skapade vad, när, var och med vilket resultat.
    Används vid uppföljning, internrevision och incidentutredning.

.EXAMPLE
    .\Get-PaketWizardAuditReport.ps1 -Path \\logserver01\PaketWizardAudit$ -From (Get-Date).AddDays(-30) | Out-GridView

.EXAMPLE
    .\Get-PaketWizardAuditReport.ps1 -Path D:\Logg -User 'CONTOSO\adm-anna' -CsvPath .\rapport.csv
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Path,
    [datetime]$From = [datetime]::MinValue,
    [datetime]$To = [datetime]::MaxValue,
    [string]$User,
    [string]$Action = '*',
    [switch]$IncludeSessionEvents,
    [string]$CsvPath
)
$files = Get-ChildItem -LiteralPath $Path -Filter 'audit-*.jsonl' -File | Sort-Object Name
$prefixLen = '{"hash":"'.Length + 64 + '","entry":'.Length
$rows = foreach ($f in $files) {
    foreach ($line in [System.IO.File]::ReadLines($f.FullName)) {
        if ($line.Length -le $prefixLen) { continue }
        $e = $line.Substring($prefixLen, $line.Length - $prefixLen - 1) | ConvertFrom-Json
        $ts = [datetime]::Parse($e.timestampUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        if ($ts -lt $From.ToUniversalTime() -or $ts -gt $To.ToUniversalTime()) { continue }
        if (-not $IncludeSessionEvents -and $e.action -like 'Session.*') { continue }
        if ($e.action -notlike $Action) { continue }
        if ($User -and $e.actor.windowsAccount -ne $User -and $e.actor.cloudUpn -ne $User) { continue }
        $target = ''
        if ($e.target) { $target = ($e.target | ConvertTo-Json -Compress -Depth 4) }
        [pscustomobject]@{
            TidUtc         = $e.timestampUtc
            Administrator  = $e.actor.windowsAccount
            Molnkonto      = $e.actor.cloudUpn
            Dator          = $e.actor.host
            Plattform      = $e.platform
            Atgard         = $e.action
            Resultat       = $e.outcome
            Objekt         = $target
            Meddelande     = $e.message
            KorrelationsId = $e.correlationId
            HandelseId     = $e.eventId
            Verktyg        = $e.via
        }
    }
}
if ($CsvPath) {
    $rows | Export-Csv -LiteralPath $CsvPath -NoTypeInformation -Encoding UTF8 -Delimiter ';'
    Write-Host "Rapport sparad: $CsvPath ($(@($rows).Count) rader)"
}
$rows
