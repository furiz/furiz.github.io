#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\modules\PaketWizard.Installer.psm1') -Force
}

Describe 'Igenkänning av installationsramverk' {
    It 'känner igen <Name>' -ForEach @(
        @{ Name = 'InnoSetup'; Text = 'xx Inno Setup Setup Data xx' }
        @{ Name = 'NSIS'; Text = 'Nullsoft Install System v3' }
        @{ Name = 'WixBurn'; Text = 'abc.wixburn def' }
        @{ Name = 'InstallShield'; Text = 'InstallShield(R) Setup' }
        @{ Name = 'Unknown'; Text = 'helt vanlig exe' }
    ) {
        Get-PwFrameworkFromText -Text $Text | Should -Be $Name
    }
}

Describe 'Föreslagna kommandon' {
    It 'MSI får tyst installation och avinstallation via produktkod' {
        $c = Get-PwSilentCommand -InstallerType MSI -FileName 'app.msi' -ProductCode '{11111111-2222-3333-4444-555555555555}' -AppName 'Min App'
        $c.Install | Should -Match '^msiexec\.exe /i "app\.msi" /qn /norestart'
        $c.Uninstall | Should -Match '/x \{11111111-2222-3333-4444-555555555555\} /qn'
        $c.Confidence | Should -Be 'High'
    }
    It 'NSIS får /S' {
        (Get-PwSilentCommand -InstallerType EXE -FileName 'setup.exe' -Framework NSIS).Install | Should -Be '"setup.exe" /S'
    }
    It 'okänd EXE får platshållare och låg säkerhet' {
        $c = Get-PwSilentCommand -InstallerType EXE -FileName 'setup.exe'
        $c.Confidence | Should -Be 'Low'
        $c.Install | Should -Match '<'
    }
    It 'PSADT v4 använder Invoke-AppDeployToolkit.exe' {
        (Get-PwSilentCommand -InstallerType PSADT4 -FileName 'x').Install | Should -Match 'Invoke-AppDeployToolkit\.exe'
    }
}
