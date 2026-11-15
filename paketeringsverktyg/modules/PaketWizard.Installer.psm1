#Requires -Version 5.1
<#
.SYNOPSIS
    Analyserar installationsfiler (MSI, EXE, PSADT, skript) och föreslår installations-
    kommandon, avinstallation och detekteringsmetod så att användaren slipper kunna
    tysta växlar utantill.
#>

Set-StrictMode -Version Latest

function Test-PwIsWindowsHost { return ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) }

function Get-PwMsiProperties {
    <# Läser egenskaper ur en MSI-fil via Windows Installer COM. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-PwIsWindowsHost)) { throw 'MSI-analys kräver Windows.' }
    $installer = New-Object -ComObject WindowsInstaller.Installer
    $db = $installer.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $installer, @($Path, 0))
    $props = [ordered]@{}
    foreach ($name in 'ProductName','ProductVersion','Manufacturer','ProductCode','UpgradeCode','ALLUSERS','ProductLanguage') {
        $view = $db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $db, @("SELECT Value FROM Property WHERE Property='$name'"))
        $view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null) | Out-Null
        $record = $view.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $view, $null)
        if ($record) { $props[$name] = $record.GetType().InvokeMember('StringData', 'GetProperty', $null, $record, 1) }
        else { $props[$name] = $null }
        $view.GetType().InvokeMember('Close', 'InvokeMethod', $null, $view, $null) | Out-Null
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($view)
    }
    [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($db)
    [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($installer)
    return [pscustomobject]$props
}

function Get-PwExeInstallerFramework {
    <#
    .SYNOPSIS
        Gissar vilket installationsramverk en EXE är byggd med genom att söka efter kända signaturer.
        Gissningen är bara ett förslag. Användaren ska alltid testa kommandot.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [int]$MaxBytes = 8MB)
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $len = [int][Math]::Min([long]$MaxBytes, $fs.Length)
        $buf = New-Object byte[] $len
        [void]$fs.Read($buf, 0, $len)
    } finally { $fs.Dispose() }
    $text = [System.Text.Encoding]::ASCII.GetString($buf)
    return (Get-PwFrameworkFromText -Text $text)
}

function Get-PwFrameworkFromText {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $signatures = @(
        @{ Name = 'InnoSetup';         Pattern = 'Inno Setup' }
        @{ Name = 'NSIS';              Pattern = 'Nullsoft' }
        @{ Name = 'WixBurn';           Pattern = '.wixburn' }
        @{ Name = 'InstallShield';     Pattern = 'InstallShield' }
        @{ Name = 'AdvancedInstaller'; Pattern = 'Advanced Installer' }
        @{ Name = 'Squirrel';          Pattern = 'Squirrel' }
    )
    foreach ($s in $signatures) {
        if ($Text.IndexOf($s.Pattern, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $s.Name }
    }
    return 'Unknown'
}

function Get-PwSilentCommand {
    <#
    .SYNOPSIS
        Returnerar föreslagna installations- och avinstallationskommandon för en installerartyp.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('MSI','EXE','PSADT','PSADT4','Script')][string]$InstallerType,
        [Parameter(Mandatory)][string]$FileName,
        [string]$Framework = 'Unknown',
        [string]$ProductCode,
        [string]$AppName = 'App'
    )
    $safe = ($AppName -replace '[^A-Za-z0-9_\-]', '')
    if (-not $safe) { $safe = 'App' }
    $logDir = '%WINDIR%\Logs\Software'
    $result = [ordered]@{ Install = ''; Uninstall = ''; Confidence = 'High'; Note = '' }
    switch ($InstallerType) {
        'MSI' {
            $result.Install = 'msiexec.exe /i "{0}" /qn /norestart /l*v "{1}\{2}_install.log"' -f $FileName, $logDir, $safe
            if ($ProductCode) {
                $result.Uninstall = 'msiexec.exe /x {0} /qn /norestart /l*v "{1}\{2}_uninstall.log"' -f $ProductCode, $logDir, $safe
            } else {
                $result.Uninstall = 'msiexec.exe /x "{0}" /qn /norestart' -f $FileName
            }
            $result.Note = 'Standardkommandon för Windows Installer. Fungerar för nästan alla MSI-paket.'
        }
        'PSADT' {
            $result.Install   = 'Deploy-Application.exe -DeploymentType "Install" -DeployMode "Silent"'
            $result.Uninstall = 'Deploy-Application.exe -DeploymentType "Uninstall" -DeployMode "Silent"'
            $result.Note = 'PSAppDeployToolkit v3. Installationslogiken finns i Deploy-Application.ps1.'
        }
        'PSADT4' {
            $result.Install   = 'Invoke-AppDeployToolkit.exe -DeploymentType Install -DeployMode Silent'
            $result.Uninstall = 'Invoke-AppDeployToolkit.exe -DeploymentType Uninstall -DeployMode Silent'
            $result.Note = 'PSAppDeployToolkit v4. Installationslogiken finns i Invoke-AppDeployToolkit.ps1.'
        }
        'Script' {
            $result.Install   = 'powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -File "{0}" -Install' -f $FileName
            $result.Uninstall = 'powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -File "{0}" -Uninstall' -f $FileName
            $result.Confidence = 'Medium'
            $result.Note = 'Kontrollera att skriptet stöder parametrarna -Install och -Uninstall.'
        }
        'EXE' {
            switch ($Framework) {
                'InnoSetup' {
                    $result.Install   = '"{0}" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /LOG="{1}\{2}_install.log"' -f $FileName, $logDir, $safe
                    $result.Uninstall = '"%ProgramFiles%\<Appmapp>\unins000.exe" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART'
                    $result.Confidence = 'Medium'
                    $result.Note = 'Inno Setup upptäckt. Avinstallationssökvägen måste justeras till appens installationsmapp.'
                }
                'NSIS' {
                    $result.Install   = '"{0}" /S' -f $FileName
                    $result.Uninstall = '"%ProgramFiles%\<Appmapp>\uninstall.exe" /S'
                    $result.Confidence = 'Medium'
                    $result.Note = 'NSIS upptäckt. /S är skiftlägeskänsligt. Avinstallationssökvägen måste justeras.'
                }
                'WixBurn' {
                    $result.Install   = '"{0}" /quiet /norestart /log "{1}\{2}_install.log"' -f $FileName, $logDir, $safe
                    $result.Uninstall = '"{0}" /uninstall /quiet /norestart' -f $FileName
                    $result.Note = 'WiX Burn-paket upptäckt.'
                }
                'InstallShield' {
                    $result.Install   = '"{0}" /s /v"/qn /norestart"' -f $FileName
                    $result.Uninstall = '"{0}" /s /x /v"/qn /norestart"' -f $FileName
                    $result.Confidence = 'Low'
                    $result.Note = 'InstallShield upptäckt. Vissa versioner kräver en svarsfil (setup.iss). Kontrollera leverantörens dokumentation.'
                }
                'AdvancedInstaller' {
                    $result.Install   = '"{0}" /exenoui /qn /norestart' -f $FileName
                    $result.Uninstall = '"{0}" /x /exenoui /qn /norestart' -f $FileName
                    $result.Confidence = 'Medium'
                    $result.Note = 'Advanced Installer upptäckt.'
                }
                default {
                    $result.Install   = '"{0}" <tysta växlar>' -f $FileName
                    $result.Uninstall = '<avinstallationskommando>'
                    $result.Confidence = 'Low'
                    $result.Note = 'Installationsramverket kunde inte identifieras. Sök på "<appnamn> silent install" eller kör "{0} /?" för att se vilka växlar som stöds. Om det finns en MSI-version av appen är den att föredra.' -f $FileName
                }
            }
        }
    }
    return [pscustomobject]$result
}

function Get-PwInstallerInfo {
    <#
    .SYNOPSIS
        Analyserar en installationsfil och returnerar allt som guiden kan fylla i automatiskt.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    $folder = $item.DirectoryName
    $ext = $item.Extension.ToLowerInvariant()

    $info = [ordered]@{
        Path          = $item.FullName
        FileName      = $item.Name
        SourceFolder  = $folder
        InstallerType = $null
        Framework     = $null
        ProductName   = $null
        Publisher     = $null
        Version       = $null
        ProductCode   = $null
        UpgradeCode   = $null
        FileSizeBytes = $item.Length
        FolderSizeBytes = $null
        FolderFileCount = $null
        Sha256        = $null
        Signature     = $null
        SuggestedInstall   = $null
        SuggestedUninstall = $null
        Confidence    = $null
        Note          = $null
        SuggestedDetection = $null
        Warnings      = @()
    }

    # Hash av huvudfilen (spårbarhet i leveranskedjan)
    try { $info.Sha256 = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash } catch { }

    # Mappstorlek, eftersom hela mappen paketeras
    try {
        $files = @(Get-ChildItem -LiteralPath $folder -Recurse -File -ErrorAction Stop)
        $info.FolderFileCount = $files.Count
        $info.FolderSizeBytes = ($files | Measure-Object -Property Length -Sum).Sum
        if ($info.FolderFileCount -gt 500) {
            $info.Warnings += "Mappen innehåller $($info.FolderFileCount) filer. Hela mappen kommer med i paketet. Lägg installationsfilen i en egen mapp om det inte är meningen."
        }
    } catch { }

    # Digital signatur
    if (Test-PwIsWindowsHost) {
        try {
            $sig = Get-AuthenticodeSignature -LiteralPath $item.FullName
            $info.Signature = [ordered]@{
                Status     = [string]$sig.Status
                Signer     = $(if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { $null })
                Thumbprint = $(if ($sig.SignerCertificate) { $sig.SignerCertificate.Thumbprint } else { $null })
                Issuer     = $(if ($sig.SignerCertificate) { $sig.SignerCertificate.Issuer } else { $null })
            }
            if ($sig.Status -ne 'Valid' -and $ext -in '.msi', '.exe') {
                $info.Warnings += "Installationsfilen har ingen giltig digital signatur (status: $($sig.Status)). Kontrollera att filen kommer från en betrodd källa."
            }
        } catch { }
    }

    # PSADT upptäcks på filerna i mappen
    $psadt3 = Test-Path -LiteralPath (Join-Path $folder 'Deploy-Application.ps1')
    $psadt4 = Test-Path -LiteralPath (Join-Path $folder 'Invoke-AppDeployToolkit.ps1')

    if ($psadt4) { $info.InstallerType = 'PSADT4' }
    elseif ($psadt3) { $info.InstallerType = 'PSADT' }
    elseif ($ext -eq '.msi') { $info.InstallerType = 'MSI' }
    elseif ($ext -eq '.exe') { $info.InstallerType = 'EXE' }
    elseif ($ext -eq '.ps1') { $info.InstallerType = 'Script' }
    elseif ($ext -in '.msix', '.appx', '.msixbundle') {
        throw 'MSIX/APPX-paket stöds inte av guiden. I Intune laddas de upp som "Line-of-business app" och i SCCM som en "Windows app package"-distributionstyp.'
    }
    else { throw "Filtypen '$ext' stöds inte. Välj en .msi, .exe eller .ps1, eller Deploy-Application.exe/Invoke-AppDeployToolkit.exe för PSADT." }

    if ($info.InstallerType -eq 'MSI') {
        try {
            $msi = Get-PwMsiProperties -Path $item.FullName
            $info.ProductName = $msi.ProductName
            $info.Publisher   = $msi.Manufacturer
            $info.Version     = $msi.ProductVersion
            $info.ProductCode = $msi.ProductCode
            $info.UpgradeCode = $msi.UpgradeCode
        } catch { $info.Warnings += "Kunde inte läsa MSI-egenskaper: $($_.Exception.Message)" }
        $info.SuggestedDetection = [ordered]@{ Type = 'MsiProductCode'; ProductCode = $info.ProductCode }
    }
    elseif ($info.InstallerType -eq 'EXE') {
        try {
            $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($item.FullName)
            $info.ProductName = $vi.ProductName
            $info.Publisher   = $vi.CompanyName
            $ver = $vi.ProductVersion
            if (-not $ver) { $ver = $vi.FileVersion }
            if ($ver) { $info.Version = ($ver -replace ',', '.' -replace '\s', '') }
        } catch { }
        try { $info.Framework = Get-PwExeInstallerFramework -Path $item.FullName } catch { $info.Framework = 'Unknown' }
        $info.SuggestedDetection = [ordered]@{ Type = 'File'; Path = '%ProgramFiles%\<Appmapp>'; FileOrFolder = '<app>.exe'; Version = $info.Version }
    }
    else {
        $info.SuggestedDetection = [ordered]@{ Type = 'Registry'; KeyPath = 'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\<ProduktKod eller Namn>'; ValueName = 'DisplayVersion'; Version = $null }
    }

    $fileForCmd = $item.Name
    if ($info.InstallerType -eq 'PSADT')  { $fileForCmd = 'Deploy-Application.exe' }
    if ($info.InstallerType -eq 'PSADT4') { $fileForCmd = 'Invoke-AppDeployToolkit.exe' }
    $nameForLog = $info.ProductName
    if (-not $nameForLog) { $nameForLog = [System.IO.Path]::GetFileNameWithoutExtension($item.Name) }
    $fw = 'Unknown'
    if ($info.Framework) { $fw = $info.Framework }
    $cmd = Get-PwSilentCommand -InstallerType $info.InstallerType -FileName $fileForCmd -Framework $fw -ProductCode $info.ProductCode -AppName $nameForLog
    $info.SuggestedInstall   = $cmd.Install
    $info.SuggestedUninstall = $cmd.Uninstall
    $info.Confidence = $cmd.Confidence
    $info.Note       = $cmd.Note

    return [pscustomobject]$info
}

Export-ModuleMember -Function Get-PwInstallerInfo, Get-PwSilentCommand, Get-PwFrameworkFromText, Get-PwExeInstallerFramework, Get-PwMsiProperties
