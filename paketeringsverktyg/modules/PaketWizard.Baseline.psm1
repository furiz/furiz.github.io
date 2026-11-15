#Requires -Version 5.1
<#
.SYNOPSIS
    Baslinje för tredjepartsprodukter: håller SCCM- och Intune-apparna i takt med winget.

.DESCRIPTION
    Klienterna uppdaterar själva med winget (t.ex. Winget-AutoUpdate). Baslinjemodulen ser till att
    SCCM/Intune följer med:

      1. Senaste version i winget-katalogen jämförs med senaste version i SCCM/Intune.
      2. Vid ny version hämtas exakt samma installationsfil som winget använder. SHA-256 kontrolleras
         mot manifestet och signaturen mot förväntad leverantör.
      3. En ny app skapas via samma kärna som guiden (Invoke-PwJob), med detektering
         "version >= baslinjen". Klienter som winget redan uppdaterat räknas då som installerade
         och nedgraderas aldrig.
      4. Den nya versionen ersätter (supersedes) den gamla. Utskick/tilldelningar flyttas över,
         den gamla versionen pensioneras och versioner utöver RetainVersions rensas.

    Alla steg loggas i revisionsloggen med samma korrelations-ID som jobbet.
#>

Set-StrictMode -Version Latest

#region Katalog

function Get-PwCatalog {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Produktkatalogen '$Path' saknas. Kopiera config\thirdparty-catalog.example.json till config\thirdparty-catalog.json och anpassa den."
    }
    $c = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $defaults = Get-PwSetting $c 'Defaults' ([pscustomobject]@{})
    $products = foreach ($p in @(Get-PwSetting $c 'Products' @())) {
        # Slå ihop med standardvärden (produktens värde vinner)
        $merged = [ordered]@{}
        foreach ($prop in $defaults.PSObject.Properties) { $merged[$prop.Name] = $prop.Value }
        foreach ($prop in $p.PSObject.Properties) { $merged[$prop.Name] = $prop.Value }
        [pscustomobject]$merged
    }
    return @($products)
}

function Test-PwCatalogProduct {
    <# Returnerar fel (stoppar) och varningar för en produkt. #>
    param([Parameter(Mandatory)]$Product)
    $errors = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]
    foreach ($req in 'Id', 'WingetId', 'DisplayName', 'Publisher') {
        if (-not (Get-PwSetting $Product $req)) { $errors.Add("Fältet $req saknas.") }
    }
    $id = [string](Get-PwSetting $Product 'Id' '')
    if ($id -and $id -notmatch '^[A-Za-z0-9\.\-_]+$') { $errors.Add('Id får bara innehålla bokstäver, siffror, punkt, bindestreck och understreck.') }
    $det = Get-PwSetting $Product 'Detection'
    $type = Get-PwSetting $det 'Type'
    if (-not $type) { $errors.Add('Detection.Type saknas.') }
    elseif ($type -eq 'MsiProductCode') {
        $warnings.Add('MSI-produktkod som detektering byts vid varje version. Klienter som winget uppdaterat ser då ut att sakna appen. Använd File eller Registry med version.')
    }
    elseif ($type -in 'File', 'Registry' -and -not (Get-PwSetting $det 'UseVersion' $true)) {
        $warnings.Add('Detektering utan versionskontroll: äldre versioner räknas som installerade och uppgraderas inte av SCCM/Intune.')
    }
    if (-not (Get-PwSetting $Product 'ExpectedSigner')) { $warnings.Add('ExpectedSigner saknas: signaturens utfärdare kontrolleras inte (bara SHA-256).') }
    if (-not (Get-PwSetting $Product 'UninstallCommand')) {
        $types = @(Get-PwSetting (Get-PwSetting $Product 'Installer') 'InstallerTypes' @('msi'))
        if (@($types | Where-Object { $_ -notin 'msi', 'wix' }).Count -gt 0) { $warnings.Add('UninstallCommand saknas och kan bara härledas för MSI-installatörer.') }
    }
    return [pscustomobject]@{ Errors = $errors.ToArray(); Warnings = $warnings.ToArray() }
}

function Get-PwProductPlatforms {
    param($Product, $Settings, [string[]]$Only)
    $list = @(Get-PwSetting $Product 'Platforms' @('SCCM'))
    $list = @($list | Where-Object { Get-PwSetting $Settings "$_.Enabled" $false })
    if ($Only) { $list = @($list | Where-Object { $_ -in $Only }) }
    return $list
}

#endregion

#region Bygga jobb

function Expand-PwTemplate {
    <# Ersätter {File}, {ProductCode}, {Version}, {Id}, {LogDir}, {Silent}. Kastar fel om något värde saknas. #>
    param([Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][hashtable]$Values)
    $out = $Template
    foreach ($k in $Values.Keys) {
        $token = '{' + $k + '}'
        if ($out.Contains($token)) {
            if ([string]::IsNullOrWhiteSpace([string]$Values[$k])) { throw "Mallen kräver {$k} men värdet saknas för den här versionen: $Template" }
            $out = $out.Replace($token, [string]$Values[$k])
        }
    }
    $left = [regex]::Match($out, '\{(File|ProductCode|Version|Id|LogDir|Silent)\}')
    if ($left.Success) { throw "Okänd eller tom platshållare $($left.Value) i: $Template" }
    return $out
}

function New-PwBaselineJob {
    <#
    .SYNOPSIS
        Bygger ett jobb (samma format som guiden) för en ny version av en katalogprodukt.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Product,
        [Parameter(Mandatory)][ValidateSet('SCCM','Intune')][string]$Platform,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)]$Installer,     # vald winget-installatör
        [Parameter(Mandatory)]$Download,      # resultat från Save-PwWingetInstaller
        [string]$ProductCode,
        [Parameter(Mandatory)]$Settings
    )
    $isMsi = ($Installer.InstallerType -in 'msi', 'wix')
    $values = @{
        File        = $Download.FileName
        ProductCode = $ProductCode
        Version     = $Version
        Id          = $Product.Id
        LogDir      = '%WINDIR%\Logs\Software'
        Silent      = $Installer.SilentSwitch
    }

    $install = Get-PwSetting $Product 'InstallCommand'
    if (-not $install) {
        if ($isMsi) { $install = 'msiexec.exe /i "{File}" /qn /norestart ALLUSERS=1 /l*v "{LogDir}\{Id}_install.log"' }
        elseif ($Installer.SilentSwitch) { $install = '"{File}" {Silent}' }
        else { throw "InstallCommand saknas för $($Product.Id) och winget-manifestet har inga tysta växlar." }
    }
    $uninstall = Get-PwSetting $Product 'UninstallCommand'
    if (-not $uninstall) {
        if ($isMsi) { $uninstall = 'msiexec.exe /x {ProductCode} /qn /norestart /l*v "{LogDir}\{Id}_uninstall.log"' }
        else { throw "UninstallCommand saknas för $($Product.Id) (krävs för EXE-installatörer)." }
    }

    $det = Get-PwSetting $Product 'Detection'
    $detVersion = $Version
    if ((Get-PwSetting $det 'VersionSource' 'Package') -eq 'DisplayVersion' -and $Installer.DisplayVersion) { $detVersion = $Installer.DisplayVersion }
    $detVersion = Get-PwVersionTruncated -Version $detVersion -Segments ([int](Get-PwSetting $det 'VersionSegments' 0))
    $useVersion = [bool](Get-PwSetting $det 'UseVersion' $true)

    $detection = @{
        Type         = Get-PwSetting $det 'Type'
        ProductCode  = $ProductCode
        Path         = [string](Get-PwSetting $det 'Path' '')
        FileOrFolder = [string](Get-PwSetting $det 'FileOrFolder' '')
        KeyPath      = ''
        ValueName    = [string](Get-PwSetting $det 'ValueName' 'DisplayVersion')
        ValueData    = ''
        Version      = $(if ($useVersion) { $detVersion } else { '' })
        ScriptPath   = [string](Get-PwSetting $det 'ScriptPath' '')
        Is64Bit      = [bool](Get-PwSetting $det 'Is64Bit' $true)
    }
    $keyPath = Get-PwSetting $det 'KeyPath'
    if ($keyPath) { $detection.KeyPath = Expand-PwTemplate -Template $keyPath -Values $values }

    $name = '{0} {1}' -f $Product.DisplayName, $Version
    $changeRef = Get-PwSetting $Product 'ChangeReference' (Get-PwSetting $Settings 'Baseline.ChangeReference' '')

    $j = New-PwJob
    $j.Platform          = $Platform
    $j.SccmObjectType    = 'Application'
    $j.SourcePath        = $Download.Path
    $j.SourceFolder      = Split-Path $Download.Path -Parent
    $j.InstallerType     = $(if ($isMsi) { 'MSI' } else { 'EXE' })
    $j.Name              = $name
    $j.Publisher         = $Product.Publisher
    $j.Version           = $Version
    $j.Description       = [string](Get-PwSetting $Product 'Description' '')
    $j.Owner             = [string](Get-PwSetting $Product 'Owner' '')
    $j.ChangeReference   = $changeRef
    $j.IconPath          = [string](Get-PwSetting $Product 'IconPath' '')
    $j.InstallCommand    = Expand-PwTemplate -Template $install -Values $values
    $j.UninstallCommand  = Expand-PwTemplate -Template $uninstall -Values $values
    $j.InstallContext    = [string](Get-PwSetting $Product 'InstallContext' 'System')
    $j.RestartBehavior   = [string](Get-PwSetting $Product 'RestartBehavior' 'Suppress')
    $j.MaxRuntimeMinutes = [int](Get-PwSetting $Product 'MaxRuntimeMinutes' 60)
    $j.Detection         = $detection
    $j.SkipAssignment    = $true
    $j.Automated         = $true
    $j.CatalogId         = $Product.Id
    $j.RollbackOnFailure = $true
    $j.Installer = [pscustomobject]@{
        FileName = $Download.FileName; InstallerType = $Installer.InstallerType; Framework = $null
        Sha256 = $Download.Sha256; Signature = $Download.Signature; FolderFileCount = 1
        FolderSizeBytes = $(if (Test-Path -LiteralPath $Download.Path) { (Get-Item -LiteralPath $Download.Path).Length } else { $null })
    }
    $j.Verification = [ordered]@{
        source          = 'winget-pkgs'
        wingetId        = $Product.WingetId
        packageVersion  = $Version
        installerType   = $Installer.InstallerType
        architecture    = $Installer.Architecture
        installerUrl    = $Download.Url
        sha256Manifest  = ([string]$Installer.InstallerSha256).ToUpperInvariant()
        sha256File      = $Download.Sha256
        signature       = $Download.Signature
        expectedSigner  = (Get-PwSetting $Product 'ExpectedSigner')
        detectionVersion = $detection.Version
    }
    return $j
}

#endregion

#region Status

function Get-PwBaselineVersions {
    param([Parameter(Mandatory)]$Product, [Parameter(Mandatory)][string]$Platform)
    if ($Platform -eq 'SCCM') { return @(Get-PwSccmAppVersions -NamePrefix $Product.DisplayName) }
    return @(Get-PwIntuneAppVersions -NamePrefix $Product.DisplayName)
}

function Get-PwBaselineStatus {
    <#
    .SYNOPSIS
        Jämför senaste winget-version med nuvarande baslinje i SCCM/Intune för varje produkt och plattform.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Products,
        [Parameter(Mandatory)]$Settings,
        [string[]]$Platforms,
        [string[]]$ProductIds
    )
    $rows = foreach ($p in $Products) {
        if (-not (Get-PwSetting $p 'Enabled' $true)) { continue }
        if ($ProductIds -and $p.Id -notin $ProductIds) { continue }
        $check = Test-PwCatalogProduct -Product $p
        $latest = $null; $latestErr = $null
        if ($check.Errors.Count -eq 0) {
            try { $latest = Get-PwWingetLatestVersion -WingetId $p.WingetId } catch { $latestErr = $_.Exception.Message }
        } else { $latestErr = 'Katalogfel: ' + ($check.Errors -join ' ') }
        foreach ($plat in (Get-PwProductPlatforms -Product $p -Settings $Settings -Only $Platforms)) {
            $current = $null; $count = 0; $err = $latestErr
            if (-not $err) {
                try {
                    $versions = Get-PwBaselineVersions -Product $p -Platform $plat
                    $count = $versions.Count
                    if ($count -gt 0) { $current = $versions[0].Version }
                } catch { $err = $_.Exception.Message }
            }
            $status = 'Error'
            if (-not $err) {
                if (-not $current) { $status = 'New' }
                elseif ((Compare-PwVersion -A $latest -B $current) -gt 0) { $status = 'UpdateAvailable' }
                else { $status = 'UpToDate' }
            }
            [pscustomobject]@{
                ProductId   = $p.Id
                Product     = $p.DisplayName
                WingetId    = $p.WingetId
                Platform    = $plat
                Current     = $current
                Latest      = $latest
                Versions    = $count
                Status      = $status
                Warnings    = ($check.Warnings -join ' ')
                Error       = $err
            }
        }
    }
    return @($rows)
}

#endregion

#region Uppdatering

function Invoke-PwBaselineStep {
    <# Kör ett efterföljande steg och loggar resultatet med jobbets korrelations-ID. #>
    param([string]$Action, [string]$Platform, [string]$CorrelationId, $Target, [scriptblock]$Script, [scriptblock]$Progress, [string]$Text)
    if ($Progress) { & $Progress $Text 95 }
    try {
        $out = & $Script
        Write-PwAuditEvent -Action $Action -Outcome 'Success' -Platform $Platform -CorrelationId $CorrelationId -Target $Target -Message $Text -Details $out | Out-Null
        return $out
    } catch {
        $outcome = 'Failure'
        if (Test-PwIsAccessDenied $_) { $outcome = 'Denied' }
        Write-PwAuditEvent -Action $Action -Outcome $outcome -Platform $Platform -CorrelationId $CorrelationId -Target $Target -Message $_.Exception.Message | Out-Null
        throw
    }
}

function Invoke-PwBaselineProduct {
    <#
    .SYNOPSIS
        Lyfter baslinjen för en produkt på en plattform till senaste winget-version.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Product,
        [Parameter(Mandatory)][ValidateSet('SCCM','Intune')][string]$Platform,
        [Parameter(Mandatory)]$Settings,
        [switch]$DryRun,
        [scriptblock]$Progress = { param($t, $p) Write-Host ("    [{0,3}%] {1}" -f $p, $t) }
    )
    $res = [ordered]@{
        ProductId = $Product.Id; Product = $Product.DisplayName; Platform = $Platform
        From = $null; To = $null; Status = 'Failed'; CorrelationId = $null; AppId = $null; Message = $null
    }
    try {
        $check = Test-PwCatalogProduct -Product $Product
        if ($check.Errors.Count -gt 0) { throw ('Katalogfel: ' + ($check.Errors -join ' ')) }

        $latest = Get-PwWingetLatestVersion -WingetId $Product.WingetId
        $existing = @(Get-PwBaselineVersions -Product $Product -Platform $Platform)
        $current = $null
        if ($existing.Count -gt 0) { $current = $existing[0] }
        $res.To = $latest
        if ($current) { $res.From = $current.Version }
        if ($current -and (Compare-PwVersion -A $latest -B $current.Version) -le 0) {
            $res.Status = 'UpToDate'; $res.Message = 'Baslinjen är redan aktuell.'
            return [pscustomobject]$res
        }

        # Hämta och verifiera installationsfilen
        $instCfg = Get-PwSetting $Product 'Installer' ([pscustomobject]@{})
        $installers = Get-PwWingetInstallers -WingetId $Product.WingetId -Version $latest
        $inst = Select-PwWingetInstaller -Installers $installers `
            -Architecture (Get-PwSetting $instCfg 'Architecture' 'x64') `
            -InstallerTypes @(Get-PwSetting $instCfg 'InstallerTypes' @('msi', 'wix', 'burn', 'exe', 'inno', 'nullsoft')) `
            -Scope (Get-PwSetting $instCfg 'Scope' 'machine') `
            -Locales @(Get-PwSetting $instCfg 'Locales' @())

        $stagingRoot = Expand-PwPath (Get-PwSetting $Settings 'Baseline.StagingFolder' '%PROGRAMDATA%\PaketWizard\Baseline\Staging')
        $staging = Join-Path (Join-Path $stagingRoot $Product.Id) $latest
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
        & $Progress "Hämtar $($Product.DisplayName) $latest från leverantören..." 2
        try {
            $dl = Save-PwWingetInstaller -Installer $inst -Destination $staging -ExpectedSigner (Get-PwSetting $Product 'ExpectedSigner')
            Write-PwAuditEvent -Action 'Baseline.Download' -Outcome 'Success' -Platform $Platform -Target ([ordered]@{ product = $Product.Id; version = $latest }) `
                -Details ([ordered]@{ url = $dl.Url; sha256 = $dl.Sha256; manifestSha256 = $inst.InstallerSha256; signature = $dl.Signature; installerType = $inst.InstallerType }) -Message 'Installationsfil hämtad och verifierad' | Out-Null
        } catch {
            Write-PwAuditEvent -Action 'Baseline.Download' -Outcome 'Failure' -Platform $Platform -Target ([ordered]@{ product = $Product.Id; version = $latest; url = $inst.InstallerUrl }) -Message $_.Exception.Message | Out-Null
            throw
        }

        # Produktkod: läs ur MSI-filen om möjligt (säkrast), annars från manifestet
        $productCode = $inst.ProductCode
        if ($inst.InstallerType -in 'msi', 'wix') {
            try { $pc = (Get-PwMsiProperties -Path $dl.Path).ProductCode; if ($pc) { $productCode = $pc } } catch { }
        }

        $job = New-PwBaselineJob -Product $Product -Platform $Platform -Version $latest -Installer $inst -Download $dl -ProductCode $productCode -Settings $Settings
        $jobResult = Invoke-PwJob -Job $job -Settings $Settings -Progress $Progress -DryRun:$DryRun
        $corr = $jobResult.CorrelationId
        $res.CorrelationId = $corr
        if ($DryRun) {
            $res.Status = 'DryRun'; $res.Message = 'Testkörning: inget skapat.'
            return [pscustomobject]$res
        }

        $newName = $job.Name
        $deadlineDays = [int](Get-PwSetting $Settings 'Baseline.RequiredDeadlineDays' 3)
        $retain = [int](Get-PwSetting $Product 'RetainVersions' (Get-PwSetting $Settings 'Baseline.RetainVersions' 2))
        if ($retain -lt 1) { $retain = 1 }
        $all = @([pscustomobject]@{ Name = $newName; Version = $latest; Id = $null }) + $existing

        if ($Platform -eq 'SCCM') {
            # 1. Utskick: samma collections som föregående version, annars katalogens första målgrupper
            $targets = @()
            if ($current) { $targets = @(Get-PwSccmApplicationDeployments -Name $current.Name) }
            else { $targets = @(Get-PwSetting (Get-PwSetting $Product 'InitialTargets') 'Sccm' @() | ForEach-Object { [pscustomobject]@{ CollectionName = $_.CollectionName; Intent = $_.Intent } }) }
            foreach ($t in $targets) {
                $dj = @{ Name = $newName; Target = @{ CollectionName = $t.CollectionName; Intent = $t.Intent; AvailableTime = (Get-Date); DeadlineTime = (Get-Date).AddDays($deadlineDays) } }
                Invoke-PwBaselineStep -Action 'Baseline.SCCM.Deploy' -Platform 'SCCM' -CorrelationId $corr -Progress $Progress `
                    -Text "Skickar ut $newName till '$($t.CollectionName)' ($($t.Intent))" `
                    -Target ([ordered]@{ application = $newName; collection = $t.CollectionName; intent = $t.Intent }) `
                    -Script { New-PwSccmApplicationDeployment -Job $dj } | Out-Null
            }
            if ($current) {
                # 2. Ersätt föregående version
                Invoke-PwBaselineStep -Action 'Baseline.SCCM.Supersede' -Platform 'SCCM' -CorrelationId $corr -Progress $Progress `
                    -Text "$newName ersätter $($current.Name)" -Target ([ordered]@{ superseding = $newName; superseded = $current.Name }) `
                    -Script { Add-PwSccmSupersedence -NewName $newName -OldName $current.Name; [ordered]@{ ok = $true } } | Out-Null
                # 3. Ta bort gamla utskick och pensionera
                foreach ($t in $targets) {
                    Invoke-PwBaselineStep -Action 'Baseline.SCCM.Deploy.Delete' -Platform 'SCCM' -CorrelationId $corr -Progress $Progress `
                        -Text "Tar bort utskick av $($current.Name) till '$($t.CollectionName)'" -Target ([ordered]@{ application = $current.Name; collection = $t.CollectionName }) `
                        -Script { Remove-PwSccmObject -ObjectType ApplicationDeployment -Name $current.Name -CollectionName $t.CollectionName; [ordered]@{ ok = $true } } | Out-Null
                }
                Invoke-PwBaselineStep -Action 'Baseline.SCCM.Retire' -Platform 'SCCM' -CorrelationId $corr -Progress $Progress `
                    -Text "Pensionerar $($current.Name)" -Target ([ordered]@{ application = $current.Name }) `
                    -Script { Suspend-PwSccmApplication -Name $current.Name; [ordered]@{ ok = $true } } | Out-Null
            }
            # 4. Rensa versioner utöver RetainVersions
            if ($all.Count -gt $retain) {
                $boundary = $all[$retain - 1]
                $first = $true
                foreach ($old in $all[$retain..($all.Count - 1)]) {
                    $deps = @(Get-PwSccmApplicationDeployments -Name $old.Name)
                    if ($deps.Count -gt 0) {
                        Write-PwAuditEvent -Action 'Baseline.SCCM.Prune' -Outcome 'Info' -Platform 'SCCM' -CorrelationId $corr -Target ([ordered]@{ application = $old.Name }) -Message 'Hoppades över: appen har fortfarande utskick.' | Out-Null
                        continue
                    }
                    if ($first) {
                        try { Remove-PwSccmSupersedence -NewName $boundary.Name -OldName $old.Name } catch { }
                        $first = $false
                    }
                    try {
                        Invoke-PwBaselineStep -Action 'Baseline.SCCM.Application.Delete' -Platform 'SCCM' -CorrelationId $corr -Progress $Progress `
                            -Text "Tar bort gammal version $($old.Name)" -Target ([ordered]@{ application = $old.Name }) `
                            -Script { Remove-PwSccmObject -ObjectType Application -Name $old.Name; [ordered]@{ ok = $true } } | Out-Null
                        if (Get-PwSetting $Settings 'Baseline.DeleteContentOnPrune' $true) {
                            $oldJob = @{ Publisher = $Product.Publisher; Name = $old.Name; Version = $old.Version }
                            $oldPath = Get-PwSccmContentPath -ContentRoot (Expand-PwPath (Get-PwSetting $Settings 'Sccm.ContentRoot')) -Job $oldJob
                            if (Test-Path -LiteralPath $oldPath) {
                                Invoke-PwBaselineStep -Action 'Baseline.SCCM.Content.Delete' -Platform 'SCCM' -CorrelationId $corr -Progress $Progress `
                                    -Text "Tar bort paketkälla $oldPath" -Target ([ordered]@{ path = $oldPath }) `
                                    -Script { Remove-Item -LiteralPath $oldPath -Recurse -Force; [ordered]@{ ok = $true } } | Out-Null
                            }
                        }
                    } catch { }   # redan loggat; t.ex. refererad av en task sequence
                }
            }
        }
        else {
            $newId = $jobResult.Objects.AppId
            $res.AppId = $newId
            $all[0].Id = $newId
            # 1. Tilldelningar: kopiera från föregående version (inkl. exkluderingar och filter)
            $assign = @()
            if ($current) { $assign = @(Get-PwIntuneAssignments -AppId $current.Id) }
            else {
                $assign = @(Get-PwSetting (Get-PwSetting $Product 'InitialTargets') 'Intune' @() | ForEach-Object {
                    [pscustomobject]@{ Intent = ([string]$_.Intent).ToLowerInvariant(); TargetType = '#microsoft.graph.groupAssignmentTarget'; GroupId = $_.GroupId; FilterId = $null; FilterType = $null }
                })
            }
            if ($assign.Count -gt 0) {
                Invoke-PwBaselineStep -Action 'Baseline.Intune.Assign' -Platform 'Intune' -CorrelationId $corr -Progress $Progress `
                    -Text "Tilldelar $newName ($($assign.Count) tilldelningar)" -Target ([ordered]@{ appId = $newId; name = $newName; assignments = $assign }) `
                    -Script { Set-PwIntuneAssignments -AppId $newId -Assignments $assign -RequiredDeadlineDays $deadlineDays; [ordered]@{ count = $assign.Count } } | Out-Null
            }
            if ($current) {
                Invoke-PwBaselineStep -Action 'Baseline.Intune.Supersede' -Platform 'Intune' -CorrelationId $corr -Progress $Progress `
                    -Text "$newName ersätter $($current.Name)" -Target ([ordered]@{ superseding = $newId; superseded = $current.Id }) `
                    -Script { Set-PwIntuneSupersedence -AppId $newId -OldAppId $current.Id; [ordered]@{ ok = $true } } | Out-Null
                Invoke-PwBaselineStep -Action 'Baseline.Intune.Assign.Delete' -Platform 'Intune' -CorrelationId $corr -Progress $Progress `
                    -Text "Tar bort tilldelningar från $($current.Name)" -Target ([ordered]@{ appId = $current.Id; name = $current.Name }) `
                    -Script { Set-PwIntuneAssignments -AppId $current.Id -Assignments @(); [ordered]@{ ok = $true } } | Out-Null
            }
            if ($all.Count -gt $retain) {
                $boundary = $all[$retain - 1]
                try {
                    Invoke-PwBaselineStep -Action 'Baseline.Intune.Supersede.Delete' -Platform 'Intune' -CorrelationId $corr -Progress $Progress `
                        -Text "Tar bort ersättningsrelationer från $($boundary.Name) inför rensning" -Target ([ordered]@{ appId = $boundary.Id }) `
                        -Script { Set-PwIntuneSupersedence -AppId $boundary.Id; [ordered]@{ ok = $true } } | Out-Null
                    foreach ($old in $all[$retain..($all.Count - 1)]) {
                        Invoke-PwBaselineStep -Action 'Baseline.Intune.Win32App.Delete' -Platform 'Intune' -CorrelationId $corr -Progress $Progress `
                            -Text "Tar bort gammal version $($old.Name)" -Target ([ordered]@{ appId = $old.Id; name = $old.Name }) `
                            -Script { Remove-PwIntuneApp -AppId $old.Id; [ordered]@{ ok = $true } } | Out-Null
                    }
                } catch { }
            }
        }

        Write-PwAuditEvent -Action 'Baseline.Product.Complete' -Outcome 'Success' -Platform $Platform -CorrelationId $corr `
            -Target ([ordered]@{ product = $Product.Id; from = $res.From; to = $latest }) -Message 'Baslinjen lyft' | Out-Null
        $res.Status = $(if ($current) { 'Updated' } else { 'Created' })
        $res.Message = "Baslinjen är lyft till $latest."
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
    }
    catch {
        $res.Status = 'Failed'
        $res.Message = $_.Exception.Message
        try {
            Write-PwAuditEvent -Action 'Baseline.Product.Failed' -Outcome 'Failure' -Platform $Platform -CorrelationId $res.CorrelationId `
                -Target ([ordered]@{ product = $Product.Id; from = $res.From; to = $res.To }) -Message $res.Message | Out-Null
        } catch { }
    }
    return [pscustomobject]$res
}

#endregion

Export-ModuleMember -Function Get-PwCatalog, Test-PwCatalogProduct, Expand-PwTemplate, New-PwBaselineJob, Get-PwBaselineStatus,
    Invoke-PwBaselineProduct, Get-PwProductPlatforms
