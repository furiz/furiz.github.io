#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    foreach ($m in 'Audit', 'Installer', 'Core', 'Winget', 'Sccm', 'Intune', 'Baseline') {
        Import-Module (Join-Path $PSScriptRoot "..\modules\PaketWizard.$m.psm1") -Force -DisableNameChecking -Global
    }
    $script:settings = Get-Content (Join-Path $PSScriptRoot '..\config\settings.example.json') -Raw | ConvertFrom-Json
    $script:src = Join-Path ([System.IO.Path]::GetTempPath()) ('pwsrc-' + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $script:src | Out-Null
    $script:msi = Join-Path $script:src 'app.msi'
    Set-Content -LiteralPath $script:msi -Value 'x'

    function New-ValidJob {
        $j = New-PwJob
        $j.Platform = 'SCCM'; $j.SourcePath = $script:msi; $j.Name = 'App'; $j.Publisher = 'Lev'; $j.Version = '1.0'
        $j.ChangeReference = 'CHG-1'; $j.InstallCommand = 'msiexec /i app.msi /qn'; $j.UninstallCommand = 'msiexec /x {11111111-2222-3333-4444-555555555555} /qn'
        $j.Detection.Type = 'MsiProductCode'; $j.Detection.ProductCode = '{11111111-2222-3333-4444-555555555555}'
        $j.Target.CollectionName = 'PILOT - Klienter'; $j.TestedConfirmed = $true
        return $j
    }
}
AfterAll { Remove-Item -LiteralPath $script:src -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'Validering av jobb' {
    It 'godkänner ett komplett jobb' {
        @(Test-PwJob -Job (New-ValidJob) -Settings $script:settings).Count | Should -Be 0
    }
    It 'kräver ärendenummer' {
        $j = New-ValidJob; $j.ChangeReference = ''
        (Test-PwJob -Job $j -Settings $script:settings) -join ' ' | Should -Match 'Ärende'
    }
    It 'spärrar All Systems' {
        $j = New-ValidJob; $j.Target.CollectionName = 'All Systems'
        (Test-PwJob -Job $j -Settings $script:settings) -join ' ' | Should -Match 'spärrad'
    }
    It 'kräver deadline vid obligatorisk installation' {
        $j = New-ValidJob; $j.Target.Intent = 'Required'; $j.Target.DeadlineTime = $null
        (Test-PwJob -Job $j -Settings $script:settings) -join ' ' | Should -Match 'deadline'
    }
    It 'stoppar platshållare i kommandon' {
        $j = New-ValidJob; $j.UninstallCommand = '"%ProgramFiles%\<Appmapp>\uninstall.exe" /S'
        (Test-PwJob -Job $j -Settings $script:settings) -join ' ' | Should -Match 'platshållare'
    }
    It 'kräver giltig produktkod' {
        $j = New-ValidJob; $j.Detection.ProductCode = '1234'
        (Test-PwJob -Job $j -Settings $script:settings) -join ' ' | Should -Match 'produktkod'
    }
    It 'kräver testbekräftelse' {
        $j = New-ValidJob; $j.TestedConfirmed = $false
        (Test-PwJob -Job $j -Settings $script:settings) -join ' ' | Should -Match 'testad'
    }
}

Describe 'Intune-appens JSON' {
    It 'bygger win32LobApp med detekteringsregel och anteckning om vem som skapade' {
        $j = New-ValidJob; $j.Platform = 'Intune'
        $meta = [pscustomobject]@{ FileName = 'IntunePackage.intunewin'; SetupFile = 'app.msi'; Msi = $null }
        $body = New-PwIntuneAppBody -Job $j -Metadata $meta -Notes 'Skapad via PaketWizard av anna@contoso.se'
        $body.'@odata.type' | Should -Be '#microsoft.graph.win32LobApp'
        $body.rules[0].'@odata.type' | Should -Be '#microsoft.graph.win32LobAppProductCodeRule'
        $body.notes | Should -Match 'PaketWizard'
        $body.installExperience.runAsAccount | Should -Be 'system'
    }
    It 'översätter filregel med version' {
        $r = ConvertTo-PwIntuneDetectionRule -Detection @{ Type = 'File'; Path = '%ProgramFiles%\X'; FileOrFolder = 'x.exe'; Version = '1.2'; Is64Bit = $true }
        $r.operationType | Should -Be 'version'
        $r.operator | Should -Be 'greaterThanOrEqual'
        $r.check32BitOn64System | Should -BeFalse
    }
}

Describe 'Testkörning' {
    It 'skapar inget men loggar DryRun' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('pwaudit-' + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $dir | Out-Null
        $cfg = [pscustomobject]@{ LogPath = $dir; FallbackLogPath = $null; RequireCentralLog = $true
            EventLog = [pscustomobject]@{ Enabled = $false; Source = 'PaketWizard' }; Syslog = [pscustomobject]@{ Enabled = $false } }
        Initialize-PwAudit -Config $cfg -ToolVersion 'test' | Out-Null
        Mock -ModuleName PaketWizard.Core Test-PwSccmApplicationExists { $false }
        Mock -ModuleName PaketWizard.Core Get-PwSccmContentPath { '\\server\share\Lev\App\1.0' }
        $r = Invoke-PwJob -Job (New-ValidJob) -Settings $script:settings -DryRun -Progress { }
        $r.Success | Should -BeTrue
        $r.DryRun | Should -BeTrue
        (Get-Content (Get-ChildItem $dir -Filter '*.jsonl').FullName -Raw) | Should -Match '"outcome":"DryRun"'
        (Test-PwAuditLog -Path $dir).Valid | Should -BeTrue
        Remove-Item $dir -Recurse -Force
    }
}
