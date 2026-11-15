#Requires -Version 5.1
<#
.SYNOPSIS
    SCCM-/ConfigMgr-funktioner för PaketWizard.

.DESCRIPTION
    Alla anrop körs med den inloggade Windows-användarens behörigheter via
    ConfigurationManager-modulen (SMS Provider). Rollbaserad administration (RBAC)
    i ConfigMgr avgör alltså vad användaren får göra. Verktyget ger inga egna rättigheter.

    Kräver att Configuration Manager-konsolen är installerad på datorn.
    Microsoft rekommenderar Windows PowerShell 5.1 för ConfigurationManager-modulen.
#>

Set-StrictMode -Version Latest

$script:SiteCode = $null
$script:Provider = $null

function Invoke-PwInSite {
    <# Kör ett skriptblock i CMSite-providern och återgår sedan till filsystemet. #>
    param([Parameter(Mandatory)][scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
    if (-not $script:SiteCode) { throw 'Inte ansluten till SCCM. Anropa Connect-PwSccm först.' }
    Push-Location ('{0}:\' -f $script:SiteCode)
    try { & $ScriptBlock @ArgumentList }
    finally { Pop-Location }
}

function Connect-PwSccm {
    <#
    .SYNOPSIS
        Ansluter till SCCM-platsen med den inloggade användarens Windows-identitet.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SiteCode,
        [Parameter(Mandatory)][string]$ProviderMachineName
    )
    if (-not (Get-Module -Name ConfigurationManager)) {
        if (-not $env:SMS_ADMIN_UI_PATH) {
            throw 'Configuration Manager-konsolen hittades inte på den här datorn. Installera konsolen (den innehåller PowerShell-modulen) och starta om verktyget.'
        }
        $modulePath = Join-Path (Split-Path $env:SMS_ADMIN_UI_PATH -Parent) 'ConfigurationManager.psd1'
        Import-Module $modulePath -ErrorAction Stop -Global
    }
    if (-not (Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue)) {
        New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $ProviderMachineName -Scope Global -ErrorAction Stop | Out-Null
    }
    $script:SiteCode = $SiteCode
    $script:Provider = $ProviderMachineName

    # Behörighetskontroll: läs platsinformation. Om användaren saknar åtkomst till SMS Provider misslyckas detta.
    $site = Invoke-PwInSite { Get-CMSite -SiteCode $args[0] } -ArgumentList $SiteCode
    if (-not $site) { throw "Kunde inte läsa plats $SiteCode. Kontrollera att ditt konto har en administrativ roll i Configuration Manager." }

    # Roller (informativt). Kontot kan vara medlem via AD-grupp, så hämta alla administrativa användare och matcha.
    $roles = @()
    try {
        $me = '{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME
        $admins = Invoke-PwInSite { Get-CMAdministrativeUser }
        $match = @($admins | Where-Object { $_.LogonName -eq $me })
        foreach ($m in $match) { $roles += @($m.RoleNames) }
        if (-not $roles) { $roles = @('(roll tilldelad via grupp. Se konsolen: Administration > Security > Administrative Users)') }
    } catch { $roles = @('(kunde inte läsa roller)') }

    return [pscustomobject]@{
        SiteCode   = $SiteCode
        SiteName   = $site.SiteName
        Provider   = $ProviderMachineName
        Account    = ('{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME)
        Roles      = $roles
    }
}

function Get-PwSccmCollections {
    [CmdletBinding()]
    param([ValidateSet('Device','User')][string]$Type = 'Device', [string]$NameFilter)
    $list = Invoke-PwInSite {
        param($t)
        Get-CMCollection -CollectionType $t | Select-Object Name, CollectionID, MemberCount, Comment, LimitToCollectionName
    } -ArgumentList $Type
    if ($NameFilter) { $list = $list | Where-Object { $_.Name -like "*$NameFilter*" } }
    return @($list | Sort-Object Name)
}

function Test-PwSccmApplicationExists {
    param([Parameter(Mandatory)][string]$Name)
    $app = Invoke-PwInSite { param($n) Get-CMApplication -Name $n -Fast } -ArgumentList $Name
    return [bool]$app
}

function Test-PwSccmPackageExists {
    param([Parameter(Mandatory)][string]$Name)
    $pkg = Invoke-PwInSite { param($n) Get-CMPackage -Name $n -Fast } -ArgumentList $Name
    return [bool]$pkg
}

function ConvertTo-PwFolderName {
    param([string]$Text)
    $invalid = [System.IO.Path]::GetInvalidFileNameChars() -join ''
    $clean = ($Text -replace ('[{0}]' -f [regex]::Escape($invalid)), '_').Trim().TrimEnd('.')
    if (-not $clean) { $clean = '_' }
    return $clean
}

function Get-PwSccmContentPath {
    param([Parameter(Mandatory)][string]$ContentRoot, [Parameter(Mandatory)][hashtable]$Job)
    return (Join-Path $ContentRoot (Join-Path (ConvertTo-PwFolderName $Job.Publisher) (Join-Path (ConvertTo-PwFolderName $Job.Name) (ConvertTo-PwFolderName $Job.Version))))
}

function Copy-PwSccmContent {
    <#
    .SYNOPSIS
        Kopierar källmappen till paketkällan (UNC) och returnerar SHA-256 för varje fil.
        Skriver aldrig över en befintlig version.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SourceFolder, [Parameter(Mandatory)][string]$Destination)
    if (-not $Destination.StartsWith('\\')) {
        throw "Paketkällan måste vara en UNC-sökväg (\\server\share). SCCM-distributionspunkter kan inte läsa lokala sökvägar. Nuvarande: $Destination"
    }
    if (Test-Path -LiteralPath $Destination) {
        throw "Mappen $Destination finns redan. Ange ett nytt versionsnummer eller ta bort den gamla versionen."
    }
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    Copy-Item -Path (Join-Path $SourceFolder '*') -Destination $Destination -Recurse -Force -ErrorAction Stop
    $manifest = @()
    $base = (Resolve-Path -LiteralPath $Destination).ProviderPath
    foreach ($f in Get-ChildItem -LiteralPath $Destination -Recurse -File) {
        $manifest += [ordered]@{
            path   = $f.FullName.Substring($base.Length).TrimStart('\')
            size   = $f.Length
            sha256 = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
        }
    }
    return $manifest
}

function New-PwSccmDetectionClause {
    param([Parameter(Mandatory)][hashtable]$Detection)
    $is64 = $true
    if ($Detection.ContainsKey('Is64Bit')) { $is64 = [bool]$Detection.Is64Bit }
    switch ($Detection.Type) {
        'MsiProductCode' {
            return (Invoke-PwInSite { param($pc) New-CMDetectionClauseWindowsInstaller -ProductCode $pc -Existence } -ArgumentList $Detection.ProductCode)
        }
        'File' {
            return (Invoke-PwInSite {
                param($d, $x64)
                if ($d.Version) {
                    New-CMDetectionClauseFile -Path $d.Path -FileName $d.FileOrFolder -PropertyType Version -ExpressionOperator GreaterEquals -ExpectedValue $d.Version -Value -Is64Bit:$x64
                } else {
                    New-CMDetectionClauseFile -Path $d.Path -FileName $d.FileOrFolder -Existence -Is64Bit:$x64
                }
            } -ArgumentList $Detection, $is64)
        }
        'Registry' {
            $key = $Detection.KeyPath -replace '^(HKEY_LOCAL_MACHINE|HKLM:?)\\', ''
            return (Invoke-PwInSite {
                param($d, $k, $x64)
                if ($d.Version) {
                    New-CMDetectionClauseRegistryKeyValue -Hive LocalMachine -KeyName $k -ValueName $d.ValueName -PropertyType Version -ExpressionOperator GreaterEquals -ExpectedValue $d.Version -Value -Is64Bit:$x64
                } elseif ($d.ValueData) {
                    New-CMDetectionClauseRegistryKeyValue -Hive LocalMachine -KeyName $k -ValueName $d.ValueName -PropertyType String -ExpressionOperator IsEquals -ExpectedValue $d.ValueData -Value -Is64Bit:$x64
                } else {
                    New-CMDetectionClauseRegistryKeyValue -Hive LocalMachine -KeyName $k -ValueName $d.ValueName -PropertyType String -Existence -Is64Bit:$x64
                }
            } -ArgumentList $Detection, $key, $is64)
        }
        default { throw "Detekteringstypen '$($Detection.Type)' hanteras inte som klausul." }
    }
}

function New-PwSccmApplication {
    <# Skapar en Application i SCCM. Returnerar CI_ID och modell. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Job, [Parameter(Mandatory)][string]$AdminComment)
    $app = Invoke-PwInSite {
        param($j, $comment)
        $p = @{
            Name                 = $j.Name
            Publisher            = $j.Publisher
            SoftwareVersion      = $j.Version
            Description          = $comment
            LocalizedName        = $j.Name
            LocalizedDescription = $j.Description
            AutoInstall          = $true
            ReleaseDate          = (Get-Date)
            ErrorAction          = 'Stop'
        }
        if ($j.Owner) { $p.Owner = $j.Owner }
        if ($j.IconPath -and (Test-Path -LiteralPath $j.IconPath)) { $p.IconLocationFile = $j.IconPath }
        New-CMApplication @p
    } -ArgumentList $Job, $AdminComment
    return [pscustomobject]@{ Name = $app.LocalizedDisplayName; CI_ID = $app.CI_ID; ModelName = $app.ModelName }
}

function Add-PwSccmDeploymentType {
    <#
    .SYNOPSIS
        Lägger till en skriptbaserad distributionstyp (fungerar för MSI, EXE, PSADT och skript)
        med tydlig detektering.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Job, [Parameter(Mandatory)][string]$ContentPath, [Parameter(Mandatory)]$Settings)

    $behavior = 'InstallForSystem'
    $logon = 'WhetherOrNotUserLoggedOn'
    if ($Job.InstallContext -eq 'User') { $behavior = 'InstallForUser'; $logon = 'OnlyWhenUserLoggedOn' }
    $reboot = switch ($Job.RestartBehavior) {
        'Suppress'          { 'NoAction' }
        'Force'             { 'ForceReboot' }
        'App'               { 'ProgramReboot' }
        default             { 'BasedOnExitCode' }
    }
    $estimated = 15
    if ($Settings.Sccm.PSObject.Properties.Name -contains 'EstimatedRuntimeMinutes') { $estimated = [int]$Settings.Sccm.EstimatedRuntimeMinutes }
    $max = [int]$Job.MaxRuntimeMinutes
    if ($estimated -gt $max) { $estimated = $max }

    $params = @{
        ApplicationName          = $Job.Name
        DeploymentTypeName       = ('{0} {1}' -f $Job.Name, $Job.Version)
        ContentLocation          = $ContentPath
        InstallCommand           = $Job.InstallCommand
        UninstallCommand         = $Job.UninstallCommand
        InstallationBehaviorType = $behavior
        LogonRequirementType     = $logon
        UserInteractionMode      = 'Hidden'
        MaximumRuntimeMins       = $max
        EstimatedRuntimeMins     = $estimated
        RebootBehavior           = $reboot
        ContentFallback          = $true
        SlowNetworkDeploymentMode = 'Download'
        ErrorAction              = 'Stop'
    }

    if ($Job.Detection.Type -eq 'Script') {
        $params.ScriptLanguage = 'PowerShell'
        $params.ScriptText = [System.IO.File]::ReadAllText($Job.Detection.ScriptPath)
    } else {
        $params.AddDetectionClause = @(New-PwSccmDetectionClause -Detection $Job.Detection)
    }

    $dt = Invoke-PwInSite { param($p) Add-CMScriptDeploymentType @p } -ArgumentList $params
    return [pscustomobject]@{ Name = $params.DeploymentTypeName; Behavior = $behavior; Reboot = $reboot }
}

function Start-PwSccmDistribution {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('Application','Package')][string]$ObjectType,
        [Parameter(Mandatory)][string[]]$DistributionPointGroups
    )
    Invoke-PwInSite {
        param($n, $t, $groups)
        if ($t -eq 'Application') { Start-CMContentDistribution -ApplicationName $n -DistributionPointGroupName $groups -ErrorAction Stop }
        else { Start-CMContentDistribution -PackageName $n -DistributionPointGroupName $groups -ErrorAction Stop }
    } -ArgumentList $Name, $ObjectType, $DistributionPointGroups
}

function New-PwSccmApplicationDeployment {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Job)
    $d = Invoke-PwInSite {
        param($j)
        $p = @{
            Name              = $j.Name
            CollectionName    = $j.Target.CollectionName
            DeployAction      = 'Install'
            DeployPurpose     = $j.Target.Intent
            UserNotification  = 'DisplaySoftwareCenterOnly'
            AvailableDateTime = $(if ($j.Target.AvailableTime) { [datetime]$j.Target.AvailableTime } else { Get-Date })
            TimeBaseOn        = 'LocalTime'
            ErrorAction       = 'Stop'
        }
        if ($j.Target.Intent -eq 'Required') { $p.DeadlineDateTime = [datetime]$j.Target.DeadlineTime }
        New-CMApplicationDeployment @p
    } -ArgumentList $Job
    return [pscustomobject]@{ AssignmentID = $d.AssignmentID; Collection = $Job.Target.CollectionName; Intent = $Job.Target.Intent }
}

function New-PwSccmPackage {
    <# Skapar ett äldre Package + Program. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Job, [Parameter(Mandatory)][string]$ContentPath, [Parameter(Mandatory)][string]$AdminComment)
    $pkg = Invoke-PwInSite {
        param($j, $path, $comment)
        New-CMPackage -Name $j.Name -Manufacturer $j.Publisher -Version $j.Version -Description $comment -Path $path -ErrorAction Stop
    } -ArgumentList $Job, $ContentPath, $AdminComment

    $runMode = 'RunWithAdministrativeRights'
    $progRun = 'WhetherOrNotUserIsLoggedOn'
    if ($Job.InstallContext -eq 'User') { $runMode = 'RunWithUserRights'; $progRun = 'OnlyWhenUserIsLoggedOn' }
    $after = switch ($Job.RestartBehavior) {
        'Force' { 'ConfigurationManagerRestartsComputer' }
        'App'   { 'ProgramControlsRestart' }
        default { 'NoActionRequired' }
    }
    Invoke-PwInSite {
        param($j, $rm, $pr, $af)
        New-CMProgram -PackageName $j.Name -StandardProgramName 'Installera' -CommandLine $j.InstallCommand `
            -RunType Hidden -ProgramRunType $pr -RunMode $rm -Duration ([int]$j.MaxRuntimeMinutes) -ErrorAction Stop | Out-Null
        try { Set-CMProgram -PackageName $j.Name -ProgramName 'Installera' -StandardProgram -AfterRunningType $af -ErrorAction Stop | Out-Null }
        catch { Write-Warning "Kunde inte sätta omstartsbeteende på programmet: $($_.Exception.Message)" }
        if ($j.UninstallCommand) {
            New-CMProgram -PackageName $j.Name -StandardProgramName 'Avinstallera' -CommandLine $j.UninstallCommand `
                -RunType Hidden -ProgramRunType $pr -RunMode $rm -Duration ([int]$j.MaxRuntimeMinutes) -ErrorAction Stop | Out-Null
        }
    } -ArgumentList $Job, $runMode, $progRun, $after
    return [pscustomobject]@{ Name = $Job.Name; PackageID = $pkg.PackageID }
}

function New-PwSccmPackageDeployment {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Job)
    $d = Invoke-PwInSite {
        param($j)
        $p = @{
            StandardProgram    = $true
            PackageName        = $j.Name
            ProgramName        = 'Installera'
            CollectionName     = $j.Target.CollectionName
            DeployPurpose      = $j.Target.Intent
            AvailableDateTime  = $(if ($j.Target.AvailableTime) { [datetime]$j.Target.AvailableTime } else { Get-Date })
            FastNetworkOption  = 'DownloadContentFromDistributionPointAndRunLocally'
            SlowNetworkOption  = 'DownloadContentFromDistributionPointAndLocally'
            RerunBehavior      = 'RerunIfFailedPreviousAttempt'
            SoftwareInstallation = $false
            SystemRestart      = $false
            ErrorAction        = 'Stop'
        }
        if ($j.Target.Intent -eq 'Required') {
            $p.Schedule = New-CMSchedule -Start ([datetime]$j.Target.DeadlineTime) -Nonrecurring
        }
        New-CMPackageDeployment @p
    } -ArgumentList $Job
    return [pscustomobject]@{ AdvertisementID = $d.AdvertisementID; Collection = $Job.Target.CollectionName; Intent = $Job.Target.Intent }
}

function Remove-PwSccmObject {
    <# Används vid återställning om ett senare steg misslyckas. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('Application','Package','ApplicationDeployment','PackageDeployment')][string]$ObjectType,
          [Parameter(Mandatory)][string]$Name, [string]$CollectionName)
    Invoke-PwInSite {
        param($t, $n, $c)
        switch ($t) {
            'ApplicationDeployment' { Remove-CMApplicationDeployment -Name $n -CollectionName $c -Force -ErrorAction Stop }
            'PackageDeployment'     { Remove-CMPackageDeployment -PackageName $n -CollectionName $c -Force -ErrorAction Stop }
            'Application'           { Remove-CMApplication -Name $n -Force -ErrorAction Stop }
            'Package'               { Remove-CMPackage -Name $n -Force -ErrorAction Stop }
        }
    } -ArgumentList $ObjectType, $Name, $CollectionName
}

#region Livscykel för baslinjeappar

function Get-PwSccmAppVersions {
    <#
    .SYNOPSIS
        Hittar alla versioner av en baslinjeapp via namnkonventionen "<Prefix> <version>".
        Returnerar nyaste först.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$NamePrefix)
    $rx = '^' + [regex]::Escape($NamePrefix) + ' (\d[\w\.\-]*)$'
    $apps = Invoke-PwInSite { param($p) Get-CMApplication -Name ($p + ' *') -Fast } -ArgumentList $NamePrefix
    $list = foreach ($a in @($apps)) {
        if (-not $a) { continue }
        $m = [regex]::Match([string]$a.LocalizedDisplayName, $rx)
        if (-not $m.Success) { continue }
        [pscustomobject]@{
            Name      = $a.LocalizedDisplayName
            Version   = $m.Groups[1].Value
            Id        = $a.CI_ID
            IsDeployed = [bool]$a.IsDeployed
            IsRetired = [bool]$a.IsExpired
        }
    }
    return @($list | Sort-Object -Property @{ Expression = { ConvertTo-PwVersionKey $_.Version } } -Descending)
}

function Get-PwSccmApplicationDeployments {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)
    $deps = Invoke-PwInSite { param($n) Get-CMApplicationDeployment -Name $n } -ArgumentList $Name
    return @(@($deps) | Where-Object { $_ } | ForEach-Object {
        $intent = 'Available'
        if ([int]$_.OfferTypeID -eq 0) { $intent = 'Required' }
        [pscustomobject]@{ CollectionName = $_.CollectionName; Intent = $intent; AssignmentID = $_.AssignmentID }
    })
}

function Add-PwSccmSupersedence {
    <# Låter den nya versionens distributionstyp ersätta den gamlas (uppgradering, ingen avinstallation). #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$NewName, [Parameter(Mandatory)][string]$OldName)
    Invoke-PwInSite {
        param($n, $o)
        $newDt = Get-CMDeploymentType -ApplicationName $n | Select-Object -First 1
        $oldDt = Get-CMDeploymentType -ApplicationName $o | Select-Object -First 1
        if (-not $newDt -or -not $oldDt) { throw "Hittade inte distributionstyper för '$n' eller '$o'." }
        Add-CMDeploymentTypeSupersedence -SupersedingDeploymentType $newDt -SupersededDeploymentType $oldDt -IsUninstall $false -ErrorAction Stop | Out-Null
    } -ArgumentList $NewName, $OldName
}

function Remove-PwSccmSupersedence {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$NewName, [Parameter(Mandatory)][string]$OldName)
    Invoke-PwInSite {
        param($n, $o)
        $newDt = Get-CMDeploymentType -ApplicationName $n | Select-Object -First 1
        $oldDt = Get-CMDeploymentType -ApplicationName $o | Select-Object -First 1
        if ($newDt -and $oldDt) {
            Remove-CMDeploymentTypeSupersedence -SupersedingDeploymentType $newDt -SupersededDeploymentType $oldDt -Force -ErrorAction Stop | Out-Null
        }
    } -ArgumentList $NewName, $OldName
}

function Suspend-PwSccmApplication {
    <# Pensionerar (retire) en app. Befintliga installationer påverkas inte. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)
    Invoke-PwInSite { param($n) Suspend-CMApplication -Name $n -ErrorAction Stop } -ArgumentList $Name
}

#endregion

Export-ModuleMember -Function Get-PwSccmAppVersions, Get-PwSccmApplicationDeployments, Add-PwSccmSupersedence, Remove-PwSccmSupersedence, Suspend-PwSccmApplication,
    Connect-PwSccm, Get-PwSccmCollections, Test-PwSccmApplicationExists, Test-PwSccmPackageExists,
    Get-PwSccmContentPath, Copy-PwSccmContent, New-PwSccmApplication, Add-PwSccmDeploymentType, Start-PwSccmDistribution,
    New-PwSccmApplicationDeployment, New-PwSccmPackage, New-PwSccmPackageDeployment, Remove-PwSccmObject, ConvertTo-PwFolderName
