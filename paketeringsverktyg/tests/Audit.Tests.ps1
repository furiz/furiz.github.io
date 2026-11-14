#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
# Kör: Invoke-Pester .\tests

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\modules\PaketWizard.Audit.psm1') -Force
    function New-TestConfig([string]$dir) {
        [pscustomobject]@{
            LogPath           = $dir
            FallbackLogPath   = $null
            RequireCentralLog = $true
            EventLog          = [pscustomobject]@{ Enabled = $false; LogName = 'Application'; Source = 'PaketWizard' }
            Syslog            = [pscustomobject]@{ Enabled = $false; Server = ''; Port = 0; UseTls = $false; AppName = 'PaketWizard' }
        }
    }
}

Describe 'Revisionslogg' {
    BeforeEach {
        $script:dir = Join-Path ([System.IO.Path]::GetTempPath()) ('pwtest-' + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:dir | Out-Null
        Initialize-PwAudit -Config (New-TestConfig $script:dir) -ToolVersion 'test' | Out-Null
    }
    AfterEach { Remove-Item -LiteralPath $script:dir -Recurse -Force -ErrorAction SilentlyContinue }

    It 'skriver händelser med aktör, åtgärd och tidsstämpel' {
        Write-PwAuditEvent -Action 'SCCM.Application.Create' -Outcome 'Success' -Platform 'SCCM' -Target @{ name = '7-Zip' } | Out-Null
        $file = Get-ChildItem $script:dir -Filter 'audit-*.jsonl' | Select-Object -First 1
        $lines = Get-Content $file.FullName
        $lines.Count | Should -Be 2   # Session.Started + händelsen
        $lines[1] | Should -Match '"action":"SCCM.Application.Create"'
        $lines[1] | Should -Match '"windowsAccount":'
        $lines[1] | Should -Match '"timestampUtc":"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z"'
        $lines[1] | Should -Match '"via":"PaketWizard test"'
    }

    It 'har en giltig hashkedja' {
        1..5 | ForEach-Object { Write-PwAuditEvent -Action "Test.$_" -Outcome 'Info' | Out-Null }
        $r = Test-PwAuditLog -Path $script:dir
        $r.Valid | Should -BeTrue
        $r.Records | Should -Be 6
    }

    It 'upptäcker ändrat innehåll' {
        1..3 | ForEach-Object { Write-PwAuditEvent -Action "Test.$_" -Outcome 'Success' | Out-Null }
        $file = (Get-ChildItem $script:dir -Filter 'audit-*.jsonl').FullName
        $content = [System.IO.File]::ReadAllText($file)
        [System.IO.File]::WriteAllText($file, $content.Replace('"action":"Test.2","outcome":"Success"', '"action":"Test.2","outcome":"Failure"'))
        $r = Test-PwAuditLog -Path $script:dir
        $r.Valid | Should -BeFalse
        ($r.Errors -join ' ') | Should -Match 'ändrats'
    }

    It 'upptäcker borttagen rad' {
        1..3 | ForEach-Object { Write-PwAuditEvent -Action "Test.$_" -Outcome 'Success' | Out-Null }
        $file = (Get-ChildItem $script:dir -Filter 'audit-*.jsonl').FullName
        $lines = [System.IO.File]::ReadAllLines($file)
        [System.IO.File]::WriteAllLines($file, ($lines | Where-Object { $_ -notmatch '"action":"Test.2"' }))
        $r = Test-PwAuditLog -Path $script:dir
        $r.Valid | Should -BeFalse
        ($r.Errors -join ' ') | Should -Match 'kedjebrott'
    }

    It 'fortsätter kedjan efter omstart av verktyget' {
        Write-PwAuditEvent -Action 'Test.A' -Outcome 'Info' | Out-Null
        Initialize-PwAudit -Config (New-TestConfig $script:dir) -ToolVersion 'test' | Out-Null
        Write-PwAuditEvent -Action 'Test.B' -Outcome 'Info' | Out-Null
        (Test-PwAuditLog -Path $script:dir).Valid | Should -BeTrue
    }

    It 'maskerar hemligheter i detaljer' {
        Write-PwAuditEvent -Action 'Test.Secret' -Outcome 'Info' -Details @{ password = 'hemligt'; uri = 'https://x.blob.core.windows.net/a?sv=1&sig=ABC123'; encryptionKey = 'k' } | Out-Null
        $text = Get-Content (Get-ChildItem $script:dir -Filter 'audit-*.jsonl').FullName -Raw
        $text | Should -Not -Match 'hemligt'
        $text | Should -Not -Match 'ABC123'
        $text | Should -Match 'REDACTED'
    }

    It 'stoppar (fail-closed) om central logg saknas och RequireCentralLog är på' {
        # En sökväg under en befintlig fil går inte att skapa, varken på Windows eller Linux
        $blocker = Join-Path $script:dir 'fil.txt'
        Set-Content -LiteralPath $blocker -Value 'x'
        $cfg = New-TestConfig (Join-Path $blocker 'logg')
        { Initialize-PwAudit -Config $cfg } | Should -Throw
    }
}
