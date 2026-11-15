#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    foreach ($m in 'Audit', 'Installer', 'Core', 'Winget', 'Sccm', 'Intune', 'Baseline') {
        Import-Module (Join-Path $PSScriptRoot "..\modules\PaketWizard.$m.psm1") -Force -DisableNameChecking -Global
    }
    $script:settings = Get-Content (Join-Path $PSScriptRoot '..\config\settings.example.json') -Raw | ConvertFrom-Json
    $script:catalog = Get-PwCatalog -Path (Join-Path $PSScriptRoot '..\config\thirdparty-catalog.example.json')

    $script:yaml = @'
# Created with WinGet Releaser
PackageIdentifier: Google.Chrome
PackageVersion: 131.0.6778.86
InstallerType: wix
Scope: machine
InstallerSwitches:
  Silent: /qn
Installers:
- Architecture: x86
  InstallerUrl: https://dl.google.com/chrome/x86.msi
  InstallerSha256: AAAA
  ProductCode: '{11111111-1111-1111-1111-111111111111}'
- Architecture: x64
  InstallerUrl: https://dl.google.com/chrome/googlechromestandaloneenterprise64.msi
  InstallerSha256: BBBB
  AppsAndFeaturesEntries:
  - DisplayVersion: 131.0.6778.86
    ProductCode: '{22222222-2222-2222-2222-222222222222}'
- Architecture: x64
  Scope: user
  InstallerType: exe
  InstallerUrl: https://dl.google.com/chrome/user.exe
  InstallerSha256: CCCC
ManifestType: installer
ManifestVersion: 1.6.0
'@
}

Describe 'Versionsjämförelse' {
    It '<A> jämfört med <B> ger <R>' -ForEach @(
        @{ A = '131.0.6778.86'; B = '131.0.6778.9';  R = 1 }
        @{ A = '24.004.20220';  B = '24.4.20220';    R = 0 }
        @{ A = '3.0.21';        B = '3.0.21.0';      R = 0 }
        @{ A = '8.7';           B = '8.6.9';         R = 1 }
        @{ A = '10.0';          B = '9.9.9';         R = 1 }
    ) {
        Compare-PwVersion -A $A -B $B | Should -Be $R
    }
    It 'kortar version till N segment' {
        Get-PwVersionTruncated -Version '131.0.6778.86' -Segments 3 | Should -Be '131.0.6778'
    }
}

Describe 'winget-manifest' {
    It 'bygger rätt sökväg' {
        Get-PwWingetManifestPath 'Google.Chrome' | Should -Be 'manifests/g/Google/Chrome'
        Get-PwWingetManifestPath 'Adobe.Acrobat.Reader.64-bit' | Should -Be 'manifests/a/Adobe/Acrobat/Reader/64-bit'
    }
    It 'tolkar installatörer och ärver rotvärden' {
        $i = ConvertFrom-PwWingetInstallerYaml -Yaml $script:yaml
        $i.Count | Should -Be 3
        $i[1].Architecture | Should -Be 'x64'
        $i[1].InstallerType | Should -Be 'wix'
        $i[1].Scope | Should -Be 'machine'
        $i[1].SilentSwitch | Should -Be '/qn'
        $i[1].ProductCode | Should -Be '{22222222-2222-2222-2222-222222222222}'
        $i[1].DisplayVersion | Should -Be '131.0.6778.86'
        $i[2].InstallerType | Should -Be 'exe'
        $i[2].Scope | Should -Be 'user'
    }
    It 'väljer x64 maskininstallation av rätt typ' {
        $i = ConvertFrom-PwWingetInstallerYaml -Yaml $script:yaml
        $sel = Select-PwWingetInstaller -Installers $i -Architecture x64 -InstallerTypes @('msi', 'wix') -Scope machine
        $sel.InstallerSha256 | Should -Be 'BBBB'
    }
    It 'kastar fel när inget matchar' {
        $i = ConvertFrom-PwWingetInstallerYaml -Yaml $script:yaml
        { Select-PwWingetInstaller -Installers $i -Architecture arm64 -InstallerTypes @('msi') } | Should -Throw
    }
}

Describe 'Katalog och jobb' {
    It 'läser katalogen och slår ihop standardvärden' {
        $chrome = $script:catalog | Where-Object Id -eq 'chrome'
        $chrome.InstallContext | Should -Be 'System'
        @($chrome.Platforms) | Should -Contain 'Intune'
    }
    It 'varnar för MSI-produktkod som detektering' {
        $p = [pscustomobject]@{ Id = 'x'; WingetId = 'A.B'; DisplayName = 'X'; Publisher = 'Y'; Detection = [pscustomobject]@{ Type = 'MsiProductCode' } }
        (Test-PwCatalogProduct -Product $p).Warnings -join ' ' | Should -Match 'produktkod'
    }
    It 'kastar fel om platshållare saknar värde' {
        { Expand-PwTemplate -Template 'msiexec /x {ProductCode}' -Values @{ ProductCode = '' } } | Should -Throw
    }
    It 'bygger ett automatiskt jobb med versionsdetektering (>=) och utan målgrupp' {
        $chrome = $script:catalog | Where-Object Id -eq 'chrome'
        $inst = (ConvertFrom-PwWingetInstallerYaml -Yaml $script:yaml)[1]
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('pwbl-' + [guid]::NewGuid())
        New-Item -ItemType Directory $dir | Out-Null
        $file = Join-Path $dir 'googlechromestandaloneenterprise64.msi'
        Set-Content $file 'x'
        $dl = [pscustomobject]@{ Path = $file; FileName = 'googlechromestandaloneenterprise64.msi'; Sha256 = 'BBBB'; Url = $inst.InstallerUrl; Signature = $null }
        $j = New-PwBaselineJob -Product $chrome -Platform SCCM -Version '131.0.6778.86' -Installer $inst -Download $dl -ProductCode $inst.ProductCode -Settings $script:settings
        $j.Name | Should -Be 'Google Chrome 131.0.6778.86'
        $j.InstallCommand | Should -Match '^msiexec\.exe /i "googlechromestandaloneenterprise64\.msi" /qn'
        $j.UninstallCommand | Should -Match '\{22222222-2222-2222-2222-222222222222\}'
        $j.Detection.Type | Should -Be 'File'
        $j.Detection.Version | Should -Be '131.0.6778.86'
        $j.SkipAssignment | Should -BeTrue
        $j.Automated | Should -BeTrue
        $j.CatalogId | Should -Be 'chrome'
        @(Test-PwJob -Job $j -Settings $script:settings).Count | Should -Be 0
        Remove-Item $dir -Recurse -Force
    }
}
