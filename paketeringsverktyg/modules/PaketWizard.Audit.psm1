#Requires -Version 5.1
<#
.SYNOPSIS
    Revisionsloggning för PaketWizard. Loggningen är byggd för att stödja NIS2-krav.

.DESCRIPTION
    Varje händelse skrivs till:
      1. En lokal eller central JSONL-fil (en rad per händelse) med SHA-256-hashkedja
         som gör att ändringar eller borttagna rader går att upptäcka.
      2. Windows händelselogg (för Windows Event Forwarding eller en SIEM-agent).
      3. (Valfritt) Syslog RFC 5424 över TCP/TLS direkt till SIEM.

    Varje händelse innehåller vem (Windows-konto + SID + molnidentitet), vad (åtgärd + objekt),
    när (UTC, millisekunder), var (värd, IP), hur (verktyg + version), resultat och
    korrelations-ID som binder ihop alla steg i ett jobb.

    Loggningen är "fail-closed": om händelsen inte går att skriva till den primära loggen
    kastas ett fel och åtgärden avbryts. Det finns alltså inga ospårade ändringar.

    Kompatibel med Windows PowerShell 5.1 och PowerShell 7+.
#>

Set-StrictMode -Version Latest

$script:State = @{
    Initialized     = $false
    Config          = $null
    ToolName        = 'PaketWizard'
    ToolVersion     = '0.0.0'
    SessionId       = [guid]::NewGuid().ToString()
    LogDirectory    = $null
    UsingFallback   = $false
    Actor           = $null
    EventLogOk      = $false
    EventLogWarned  = $false
    MutexName       = 'Global\PaketWizardAuditLog'
}

# Rader i loggfilen har formatet {"hash":"<64 hex>","entry":<json>}
$script:LinePrefix   = '{"hash":"'
$script:LineMiddle   = '","entry":'
$script:HashLength   = 64
$script:GenesisHash  = ('0' * 64)

#region Hjälpfunktioner

function Test-PwIsWindows {
    return ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
}

function Expand-PwPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    return [System.Environment]::ExpandEnvironmentVariables($Path)
}

function Get-PwSha256Hex {
    param([Parameter(Mandatory)][string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash  = $sha.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function Get-PwLocalIdentity {
    $account = $null; $sid = $null; $authType = $null
    if (Test-PwIsWindows) {
        try {
            $wi = [System.Security.Principal.WindowsIdentity]::GetCurrent()
            $account  = $wi.Name
            $sid      = $wi.User.Value
            $authType = $wi.AuthenticationType
        } catch { }
    }
    if (-not $account) {
        $account = '{0}\{1}' -f [System.Environment]::UserDomainName, [System.Environment]::UserName
    }
    $ips = @()
    try {
        $ips = @([System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
                 Where-Object { $_.AddressFamily -eq 'InterNetwork' -and -not [System.Net.IPAddress]::IsLoopback($_) } |
                 ForEach-Object { $_.ToString() })
    } catch { }
    $fqdn = [System.Environment]::MachineName
    try { $fqdn = [System.Net.Dns]::GetHostEntry([System.Net.Dns]::GetHostName()).HostName } catch { }

    return [ordered]@{
        windowsAccount = $account
        windowsSid     = $sid
        authType       = $authType
        host           = [System.Environment]::MachineName
        hostFqdn       = $fqdn
        hostIPv4       = $ips
        cloudUpn       = $null
        cloudObjectId  = $null
        tenantId       = $null
        sccmSite       = $null
        runMode        = 'Interactive'
    }
}

function Get-PwLogFileName {
    param([datetime]$UtcNow = [datetime]::UtcNow)
    return ('audit-{0}-{1}.jsonl' -f [System.Environment]::MachineName.ToUpperInvariant(), $UtcNow.ToString('yyyyMM'))
}

function Get-PwLastLine {
    <# Läser sista icke-tomma raden i en fil utan att läsa hela filen. #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    try {
        if ($fs.Length -eq 0) { return $null }
        $chunk = [Math]::Min([long]262144, $fs.Length)
        [void]$fs.Seek(-$chunk, 'End')
        $buffer = New-Object byte[] $chunk
        $read = $fs.Read($buffer, 0, $chunk)
        $text = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $read)
        $lines = $text -split "`r?`n" | Where-Object { $_.Trim() -ne '' }
        if (-not $lines) { return $null }
        return @($lines)[-1]
    }
    finally { $fs.Dispose() }
}

function Split-PwLogLine {
    <# Delar en loggrad i hash och den exakta JSON-texten som hashen räknades på. #>
    param([Parameter(Mandatory)][string]$Line)
    $minLen = $script:LinePrefix.Length + $script:HashLength + $script:LineMiddle.Length + 2
    if ($Line.Length -lt $minLen -or -not $Line.StartsWith($script:LinePrefix) -or -not $Line.EndsWith('}')) {
        return $null
    }
    $hash = $Line.Substring($script:LinePrefix.Length, $script:HashLength)
    $mid  = $Line.Substring($script:LinePrefix.Length + $script:HashLength, $script:LineMiddle.Length)
    if ($mid -ne $script:LineMiddle) { return $null }
    $bodyStart = $script:LinePrefix.Length + $script:HashLength + $script:LineMiddle.Length
    $body = $Line.Substring($bodyStart, $Line.Length - $bodyStart - 1)
    return [pscustomobject]@{ Hash = $hash; Body = $body }
}

function Get-PwPreviousHash {
    <# Hämtar hashen från den senaste händelsen för den här datorn, även från föregående månads fil. #>
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][string]$CurrentFile)
    $candidates = @()
    if (Test-Path -LiteralPath $CurrentFile) { $candidates += $CurrentFile }
    $pattern = 'audit-{0}-*.jsonl' -f [System.Environment]::MachineName.ToUpperInvariant()
    $older = @(Get-ChildItem -LiteralPath $Directory -Filter $pattern -File -ErrorAction SilentlyContinue |
               Sort-Object Name -Descending | Select-Object -ExpandProperty FullName)
    $candidates += $older
    foreach ($file in $candidates) {
        $last = Get-PwLastLine -Path $file
        if ($last) {
            $parts = Split-PwLogLine -Line $last
            if ($parts) { return $parts.Hash }
            throw "Revisionsloggen '$file' har en ogiltig sista rad. Loggen kan ha manipulerats. Kör Test-PwAuditLog och kontakta säkerhetsansvarig."
        }
    }
    return $script:GenesisHash
}

function ConvertTo-PwSafeDetails {
    <# Tar bort värden som aldrig får hamna i en logg (tokens, lösenord, nycklar). #>
    param($Value, [int]$Depth = 0)
    if ($null -eq $Value) { return $null }
    if ($Depth -gt 8) { return '[för djup struktur]' }
    $sensitive = '(?i)(password|passwd|secret|token|apikey|api_key|encryptionkey|mackey|sas|sig=|authorization|credential)'
    if ($Value -is [System.Collections.IDictionary]) {
        $out = [ordered]@{}
        foreach ($k in $Value.Keys) {
            if ([string]$k -match $sensitive) { $out[[string]$k] = '[REDACTED]' }
            else { $out[[string]$k] = ConvertTo-PwSafeDetails -Value $Value[$k] -Depth ($Depth + 1) }
        }
        return $out
    }
    if ($Value -is [pscustomobject]) {
        $out = [ordered]@{}
        foreach ($p in $Value.PSObject.Properties) {
            if ($p.Name -match $sensitive) { $out[$p.Name] = '[REDACTED]' }
            else { $out[$p.Name] = ConvertTo-PwSafeDetails -Value $p.Value -Depth ($Depth + 1) }
        }
        return $out
    }
    if ($Value -is [string]) {
        # Maskera SAS-signaturer i URL:er
        return ($Value -replace '(?i)(sig=)[^&\s"]+', '$1[REDACTED]')
    }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString('o') }
    if ($Value -is [System.Collections.IEnumerable]) {
        return @($Value | ForEach-Object { ConvertTo-PwSafeDetails -Value $_ -Depth ($Depth + 1) })
    }
    return $Value
}

#endregion

#region Publika funktioner

function Initialize-PwAudit {
    <#
    .SYNOPSIS
        Startar revisionsloggningen. Måste anropas innan något annat görs.
    .PARAMETER Config
        Audit-delen av settings.json.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [string]$ToolVersion = '1.0.0'
    )

    $script:State.Config      = $Config
    $script:State.ToolVersion = $ToolVersion
    $script:State.Actor       = Get-PwLocalIdentity

    $primary  = Expand-PwPath $Config.LogPath
    $fallback = Expand-PwPath $Config.FallbackLogPath
    $requireCentral = $true
    if ($Config.PSObject.Properties.Name -contains 'RequireCentralLog') { $requireCentral = [bool]$Config.RequireCentralLog }

    $chosen = $null
    $primaryError = $null
    foreach ($candidate in @($primary)) {
        if (-not $candidate) { continue }
        try {
            if (-not (Test-Path -LiteralPath $candidate)) { New-Item -ItemType Directory -Path $candidate -Force | Out-Null }
            # Testa att vi kan öppna en fil för tillägg
            $probe = Join-Path $candidate (Get-PwLogFileName)
            $fs = [System.IO.File]::Open($probe, 'Append', 'Write', 'ReadWrite')
            $fs.Dispose()
            $chosen = $candidate
        } catch { $primaryError = $_.Exception.Message }
    }

    if (-not $chosen) {
        if ($requireCentral) {
            throw "Den centrala revisionsloggen ($primary) är inte tillgänglig: $primaryError. Enligt inställningen RequireCentralLog får inga ändringar göras utan central loggning."
        }
        if (-not $fallback) { throw 'Ingen revisionslogg är tillgänglig (varken LogPath eller FallbackLogPath).' }
        if (-not (Test-Path -LiteralPath $fallback)) { New-Item -ItemType Directory -Path $fallback -Force | Out-Null }
        $chosen = $fallback
        $script:State.UsingFallback = $true
    }

    $script:State.LogDirectory = $chosen
    $script:State.Initialized  = $true

    # Kontrollera Windows händelselogg
    $script:State.EventLogOk = $false
    if ($Config.EventLog -and $Config.EventLog.Enabled -and (Test-PwIsWindows)) {
        try {
            $script:State.EventLogOk = [System.Diagnostics.EventLog]::SourceExists($Config.EventLog.Source)
        } catch { $script:State.EventLogOk = $false }
    }

    Write-PwAuditEvent -Action 'Session.Started' -Outcome 'Success' -Details ([ordered]@{
        logDirectory   = $chosen
        usingFallback  = $script:State.UsingFallback
        primaryError   = $primaryError
        eventLog       = $script:State.EventLogOk
        syslog         = [bool]($Config.Syslog -and $Config.Syslog.Enabled)
        psVersion      = $PSVersionTable.PSVersion.ToString()
        psEdition      = $PSVersionTable.PSEdition
    })

    return [pscustomobject]@{
        SessionId     = $script:State.SessionId
        LogDirectory  = $chosen
        UsingFallback = $script:State.UsingFallback
        EventLog      = $script:State.EventLogOk
        Actor         = $script:State.Actor
    }
}

function Set-PwAuditIdentity {
    <# Kompletterar aktören med molnidentitet (Intune) eller SCCM-plats. #>
    [CmdletBinding()]
    param([string]$CloudUpn, [string]$CloudObjectId, [string]$TenantId, [string]$SccmSite,
          [ValidateSet('Interactive','Scheduled','CommandLine')][string]$RunMode)
    if (-not $script:State.Actor) { $script:State.Actor = Get-PwLocalIdentity }
    if ($PSBoundParameters.ContainsKey('CloudUpn'))      { $script:State.Actor.cloudUpn      = $CloudUpn }
    if ($PSBoundParameters.ContainsKey('CloudObjectId')) { $script:State.Actor.cloudObjectId = $CloudObjectId }
    if ($PSBoundParameters.ContainsKey('TenantId'))      { $script:State.Actor.tenantId      = $TenantId }
    if ($PSBoundParameters.ContainsKey('SccmSite'))      { $script:State.Actor.sccmSite      = $SccmSite }
    if ($PSBoundParameters.ContainsKey('RunMode'))       { $script:State.Actor.runMode       = $RunMode }
}

function Get-PwAuditActor { return $script:State.Actor }
function Get-PwAuditSession { return [pscustomobject]$script:State }

function Write-PwAuditEvent {
    <#
    .SYNOPSIS
        Skriver en revisionshändelse. Kastar fel om den primära loggen inte kan skrivas (fail-closed).
    .PARAMETER Action
        Vad som gjordes, t.ex. 'SCCM.Application.Create'.
    .PARAMETER Outcome
        Success, Failure, Denied, Started, Cancelled, DryRun eller Info.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Action,
        [Parameter(Mandatory)][ValidateSet('Success','Failure','Denied','Started','Cancelled','DryRun','Info','RolledBack')][string]$Outcome,
        [string]$CorrelationId,
        [ValidateSet('SCCM','Intune','Tool')][string]$Platform = 'Tool',
        $Target,
        $Details,
        [string]$Message
    )

    if (-not $script:State.Initialized) { throw 'Revisionsloggningen är inte initierad (Initialize-PwAudit).' }

    $now = [datetime]::UtcNow
    $severity = switch ($Outcome) { 'Failure' { 'error' } 'Denied' { 'warning' } 'RolledBack' { 'warning' } default { 'info' } }

    $directory = $script:State.LogDirectory
    $file = Join-Path $directory (Get-PwLogFileName -UtcNow $now)

    $mutex = $null
    $hasLock = $false
    try {
        try { $mutex = New-Object System.Threading.Mutex($false, $script:State.MutexName) } catch { $mutex = $null }
        if ($mutex) {
            try { $hasLock = $mutex.WaitOne(15000) } catch [System.Threading.AbandonedMutexException] { $hasLock = $true }
        }

        $prevHash = Get-PwPreviousHash -Directory $directory -CurrentFile $file

        $entry = [ordered]@{
            schema        = 'paketwizard.audit/1'
            timestampUtc  = $now.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
            eventId       = [guid]::NewGuid().ToString()
            sessionId     = $script:State.SessionId
            correlationId = $CorrelationId
            severity      = $severity
            action        = $Action
            outcome       = $Outcome
            platform      = $Platform
            via           = ('{0} {1}' -f $script:State.ToolName, $script:State.ToolVersion)
            actor         = $script:State.Actor
            target        = (ConvertTo-PwSafeDetails -Value $Target)
            message       = $Message
            details       = (ConvertTo-PwSafeDetails -Value $Details)
            prevHash      = $prevHash
        }

        $body = $entry | ConvertTo-Json -Depth 12 -Compress
        $hash = Get-PwSha256Hex -Text ($prevHash + $body)
        $line = $script:LinePrefix + $hash + $script:LineMiddle + $body + '}'

        $attempt = 0
        while ($true) {
            try {
                $fs = [System.IO.File]::Open($file, 'Append', 'Write', 'Read')
                try {
                    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($line + "`n")
                    $fs.Write($bytes, 0, $bytes.Length)
                    $fs.Flush($true)
                } finally { $fs.Dispose() }
                break
            } catch {
                $attempt++
                if ($attempt -ge 5) { throw "Kunde inte skriva revisionsloggen '$file': $($_.Exception.Message). Åtgärden avbryts." }
                Start-Sleep -Milliseconds (200 * $attempt)
            }
        }
    }
    finally {
        if ($mutex) {
            if ($hasLock) { try { $mutex.ReleaseMutex() } catch { } }
            $mutex.Dispose()
        }
    }

    # Sekundära kanaler. Fel här stoppar inte flödet, men de registreras.
    Write-PwEventLogEntry -Entry $entry -Hash $hash
    Send-PwSyslog -Entry $entry -Hash $hash

    return [pscustomobject]@{ EventId = $entry.eventId; Hash = $hash; File = $file }
}

function Write-PwEventLogEntry {
    param($Entry, [string]$Hash)
    $cfg = $script:State.Config
    if (-not ($cfg.EventLog -and $cfg.EventLog.Enabled)) { return }
    if (-not (Test-PwIsWindows)) { return }
    if (-not $script:State.EventLogOk) {
        if (-not $script:State.EventLogWarned) {
            $script:State.EventLogWarned = $true
            Write-Warning "Händelseloggkällan '$($cfg.EventLog.Source)' finns inte. Kör tools\Install-PaketWizardEventSource.ps1 som lokal administratör."
        }
        return
    }
    $eventId = switch -Wildcard ($Entry.action) {
        'Session.*'  { 1000; break }
        '*.Connect'  { 1100; break }
        'Job.*'      { 1200; break }
        '*.Create'   { 2000; break }
        '*.Deploy'   { 2100; break }
        '*.Assign'   { 2100; break }
        '*.Distribute' { 2200; break }
        '*.Upload'   { 2300; break }
        '*.Delete'   { 2400; break }
        '*.Rollback' { 2400; break }
        default      { 1900; break }
    }
    if ($Entry.outcome -eq 'Failure') { $eventId += 4000 }
    if ($Entry.outcome -eq 'Denied')  { $eventId += 5000 }
    $type = switch ($Entry.severity) { 'error' { 'Error' } 'warning' { 'Warning' } default { 'Information' } }

    $actor = $Entry.actor
    $who = $actor.windowsAccount
    if ($actor.cloudUpn) { $who = '{0} ({1})' -f $actor.windowsAccount, $actor.cloudUpn }
    $targetText = ''
    if ($Entry.target) { $targetText = ($Entry.target | ConvertTo-Json -Depth 4 -Compress) }

    $msg = @(
        "PaketWizard: $($Entry.action) - $($Entry.outcome)"
        "Administratör: $who"
        "Plattform: $($Entry.platform)"
        "Objekt: $targetText"
        "Tid (UTC): $($Entry.timestampUtc)"
        "Korrelations-ID: $($Entry.correlationId)"
        "Händelse-ID: $($Entry.eventId)"
        "Kedjehash: $Hash"
        ''
        ($Entry | ConvertTo-Json -Depth 12 -Compress)
    ) -join "`r`n"
    if ($msg.Length -gt 31000) { $msg = $msg.Substring(0, 31000) + '...[trunkerad]' }

    try {
        [System.Diagnostics.EventLog]::WriteEntry($cfg.EventLog.Source, $msg, $type, $eventId)
    } catch {
        Write-Warning "Kunde inte skriva till Windows händelselogg: $($_.Exception.Message)"
    }
}

function Send-PwSyslog {
    <# RFC 5424 över TCP med oktettsräkning (RFC 6587), TLS valfritt (RFC 5425). #>
    param($Entry, [string]$Hash)
    $cfg = $script:State.Config
    if (-not ($cfg.Syslog -and $cfg.Syslog.Enabled)) { return }
    $sev = switch ($Entry.severity) { 'error' { 3 } 'warning' { 4 } default { 6 } }
    $facility = 13   # log audit
    $pri = $facility * 8 + $sev
    $app = 'PaketWizard'
    if ($cfg.Syslog.AppName) { $app = $cfg.Syslog.AppName }
    $msgId = ($Entry.action -replace '[^A-Za-z0-9\.]', '')
    if ($msgId.Length -gt 32) { $msgId = $msgId.Substring(0, 32) }
    $escape = { param($s) ([string]$s) -replace '([\\\]"])', '\$1' }
    $sd = '[paketwizard@32473 action="{0}" outcome="{1}" user="{2}" upn="{3}" corr="{4}" hash="{5}"]' -f `
        (& $escape $Entry.action), (& $escape $Entry.outcome), (& $escape $Entry.actor.windowsAccount),
        (& $escape $Entry.actor.cloudUpn), (& $escape $Entry.correlationId), $Hash
    $json = $Entry | ConvertTo-Json -Depth 12 -Compress
    $syslogLine = '<{0}>1 {1} {2} {3} {4} {5} {6} {7}' -f $pri, $Entry.timestampUtc, $Entry.actor.hostFqdn, $app, $PID, $msgId, $sd, $json
    $payload = [System.Text.Encoding]::UTF8.GetBytes($syslogLine)
    $frame = [System.Text.Encoding]::ASCII.GetBytes(('{0} ' -f $payload.Length))

    $client = $null; $stream = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $connect = $client.BeginConnect($cfg.Syslog.Server, [int]$cfg.Syslog.Port, $null, $null)
        if (-not $connect.AsyncWaitHandle.WaitOne(5000)) { throw 'Tidsgräns vid anslutning' }
        $client.EndConnect($connect)
        $stream = $client.GetStream()
        if ($cfg.Syslog.UseTls) {
            $ssl = New-Object System.Net.Security.SslStream($stream, $false)
            $ssl.AuthenticateAsClient($cfg.Syslog.Server)
            $stream = $ssl
        }
        $stream.Write($frame, 0, $frame.Length)
        $stream.Write($payload, 0, $payload.Length)
        $stream.Flush()
    } catch {
        Write-Warning "Kunde inte skicka till SIEM via syslog ($($cfg.Syslog.Server):$($cfg.Syslog.Port)): $($_.Exception.Message). Händelsen finns kvar i fil- och händelseloggen."
    } finally {
        if ($stream) { $stream.Dispose() }
        if ($client) { $client.Close() }
    }
}

function Test-PwAuditLog {
    <#
    .SYNOPSIS
        Kontrollerar hashkedjan i en eller flera loggfiler. Upptäcker ändrade, borttagna eller infogade rader.
    .PARAMETER Path
        Katalog med loggfiler eller enskild fil.
    .PARAMETER ComputerName
        Kontrollera bara filer för en viss dator (kedjan gäller per dator).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$ComputerName
    )
    $files = @()
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $files = @(Get-ChildItem -LiteralPath $Path -Filter 'audit-*.jsonl' -File | Sort-Object Name)
    } else {
        $files = @(Get-Item -LiteralPath $Path)
    }
    $groups = $files | Group-Object { ($_.Name -replace '^audit-(.+)-\d{6}\.jsonl$', '$1') }
    $results = @()
    foreach ($g in $groups) {
        if ($ComputerName -and $g.Name -ne $ComputerName.ToUpperInvariant()) { continue }
        $prev = $script:GenesisHash
        $count = 0
        $errors = New-Object System.Collections.Generic.List[string]
        $first = $null; $last = $null
        foreach ($f in ($g.Group | Sort-Object Name)) {
            $lineNo = 0
            foreach ($line in [System.IO.File]::ReadLines($f.FullName)) {
                $lineNo++
                if ($line.Trim() -eq '') { continue }
                $parts = Split-PwLogLine -Line $line
                if (-not $parts) { $errors.Add("$($f.Name):$lineNo felaktigt radformat"); continue }
                $computed = Get-PwSha256Hex -Text ($prev + $parts.Body)
                $entry = $null
                try { $entry = $parts.Body | ConvertFrom-Json } catch { }
                $declaredPrev = $null
                if ($entry) { $declaredPrev = $entry.prevHash }
                if ($declaredPrev -ne $prev) {
                    $errors.Add("$($f.Name):$lineNo kedjebrott (prevHash stämmer inte, rader kan saknas eller ha infogats)")
                }
                if ($computed -ne $parts.Hash) {
                    $errors.Add("$($f.Name):$lineNo innehållet har ändrats (hash stämmer inte)")
                }
                if ($entry) {
                    if (-not $first) { $first = $entry.timestampUtc }
                    $last = $entry.timestampUtc
                }
                $prev = $parts.Hash
                $count++
            }
        }
        $results += [pscustomobject]@{
            Computer   = $g.Name
            Files      = $g.Count
            Records    = $count
            FirstEvent = $first
            LastEvent  = $last
            LastHash   = $prev
            Valid      = ($errors.Count -eq 0)
            Errors     = $errors.ToArray()
        }
    }
    return $results
}

#endregion

Export-ModuleMember -Function Initialize-PwAudit, Set-PwAuditIdentity, Get-PwAuditActor, Get-PwAuditSession,
    Write-PwAuditEvent, Test-PwAuditLog, Get-PwSha256Hex, ConvertTo-PwSafeDetails, Test-PwIsWindows, Expand-PwPath
