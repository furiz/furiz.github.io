#Requires -Version 5.1
<#
.SYNOPSIS
    Kärnan i PaketWizard: inställningar, validering av jobb och orkestrering av
    SCCM- och Intune-flödena med revisionsloggning och automatisk återställning.

    Både det grafiska gränssnittet och kommandoradsläget använder Invoke-PwJob,
    så samma kontroller och samma loggning gäller oavsett hur verktyget startas.
#>

Set-StrictMode -Version Latest

$script:ToolVersion = '1.0.0'
$script:DefaultBlockedCollections = @('All Systems', 'All Users', 'All Users and User Groups', 'All Desktop and Server Clients',
    'All Unknown Computers', 'All Mobile Devices')

function Get-PwToolVersion { return $script:ToolVersion }

function ConvertTo-PwHashtable {
    <# Konverterar PSCustomObject (från ConvertFrom-Json) till hashtabeller rekursivt (PS 5.1 saknar -AsHashtable). #>
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in $InputObject.Keys) { $h[$k] = ConvertTo-PwHashtable $InputObject[$k] }
        return $h
    }
    if ($InputObject -is [pscustomobject]) {
        $h = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = ConvertTo-PwHashtable $p.Value }
        return $h
    }
    if ($InputObject -is [string]) { return $InputObject }
    if ($InputObject -is [System.Collections.IEnumerable]) { return @($InputObject | ForEach-Object { ConvertTo-PwHashtable $_ }) }
    return $InputObject
}

function Get-PwSetting {
    <# Säker läsning av en inställning med standardvärde (tål StrictMode och saknade nycklar). #>
    param($Object, [string]$Path, $Default = $null)
    $cur = $Object
    foreach ($part in $Path.Split('.')) {
        if ($null -eq $cur) { return $Default }
        if ($cur -is [System.Collections.IDictionary]) {
            if (-not $cur.Contains($part)) { return $Default }
            $cur = $cur[$part]
        } elseif ($cur.PSObject.Properties.Name -contains $part) {
            $cur = $cur.$part
        } else { return $Default }
    }
    if ($null -eq $cur) { return $Default }
    return $cur
}

function Get-PwSettings {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Inställningsfilen '$Path' saknas. Kopiera config\settings.example.json till config\settings.json och anpassa den."
    }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    try { $s = $raw | ConvertFrom-Json } catch { throw "settings.json är inte giltig JSON: $($_.Exception.Message)" }
    return $s
}

function New-PwJob {
    <# Skapar ett tomt jobb med standardvärden. #>
    return @{
        Platform          = 'SCCM'
        SccmObjectType    = 'Application'
        SourcePath        = ''
        SourceFolder      = ''
        InstallerType     = ''
        Name              = ''
        Publisher         = ''
        Version           = ''
        Description       = ''
        Owner             = ''
        ChangeReference   = ''
        IconPath          = ''
        InstallCommand    = ''
        UninstallCommand  = ''
        InstallContext    = 'System'
        RestartBehavior   = 'BasedOnReturnCode'
        MaxRuntimeMinutes = 60
        Detection         = @{ Type = 'MsiProductCode'; ProductCode = ''; Path = ''; FileOrFolder = ''; Version = ''; KeyPath = ''; ValueName = ''; ValueData = ''; ScriptPath = ''; Is64Bit = $true }
        Target            = @{ CollectionName = ''; GroupId = ''; GroupName = ''; Intent = 'Available'; AvailableTime = (Get-Date); DeadlineTime = $null }
        TestedConfirmed   = $false
        RollbackOnFailure = $true
        Installer         = $null
        SkipAssignment    = $false   # Baslinjemodulen sköter utskick/tilldelning själv
        CatalogId         = ''       # Satt för appar som underhålls av baslinjemodulen
        Automated         = $false   # Skapad av automatiserat baslinjejobb
        Verification      = $null    # Hur paketet verifierats vid automatiska jobb
    }
}

function Test-PwJob {
    <#
    .SYNOPSIS
        Validerar ett jobb. Returnerar en lista med felmeddelanden på svenska (tom lista = giltigt).
    .PARAMETER Step
        Validera bara fälten för ett visst steg i guiden: Source, Info, Install, Detection, Target, Summary eller All.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Job,
        [Parameter(Mandatory)]$Settings,
        [ValidateSet('Source','Info','Install','Detection','Target','Summary','All')][string]$Step = 'All'
    )
    $e = New-Object System.Collections.Generic.List[string]
    $all = ($Step -eq 'All')

    if ($all -or $Step -eq 'Source') {
        if ($Job.Platform -notin 'SCCM', 'Intune') { $e.Add('Välj plattform: SCCM eller Intune.') }
        if ($Job.Platform -eq 'SCCM' -and -not (Get-PwSetting $Settings 'Sccm.Enabled' $false)) { $e.Add('SCCM-modulen är avstängd i settings.json.') }
        if ($Job.Platform -eq 'Intune' -and -not (Get-PwSetting $Settings 'Intune.Enabled' $false)) { $e.Add('Intune-modulen är avstängd i settings.json.') }
        if ($Job.Platform -eq 'SCCM' -and $Job.SccmObjectType -notin 'Application', 'Package') { $e.Add('Välj objekttyp: Application eller Package.') }
        if ([string]::IsNullOrWhiteSpace($Job.SourcePath)) { $e.Add('Välj installationsfilen.') }
        elseif (-not (Test-Path -LiteralPath $Job.SourcePath -PathType Leaf)) { $e.Add("Installationsfilen hittades inte: $($Job.SourcePath)") }
    }

    if ($all -or $Step -eq 'Info') {
        if ([string]::IsNullOrWhiteSpace($Job.Name)) { $e.Add('Ange appens namn.') }
        elseif ($Job.Name.Length -gt 200) { $e.Add('Namnet får vara högst 200 tecken.') }
        if ([string]::IsNullOrWhiteSpace($Job.Publisher)) { $e.Add('Ange tillverkare (publisher).') }
        if ([string]::IsNullOrWhiteSpace($Job.Version)) { $e.Add('Ange version.') }
        if ((Get-PwSetting $Settings 'General.RequireChangeReference' $true) -and [string]::IsNullOrWhiteSpace($Job.ChangeReference)) {
            $e.Add('Ange ärende- eller ändringsnummer. Det krävs för spårbarheten.')
        }
        if ($Job.IconPath -and -not (Test-Path -LiteralPath $Job.IconPath)) { $e.Add('Ikonfilen hittades inte.') }
    }

    if ($all -or $Step -eq 'Install') {
        if ([string]::IsNullOrWhiteSpace($Job.InstallCommand)) { $e.Add('Ange installationskommando.') }
        elseif ($Job.InstallCommand -match '<[^>]+>') { $e.Add('Installationskommandot innehåller en platshållare (<...>) som måste ersättas.') }
        if ([string]::IsNullOrWhiteSpace($Job.UninstallCommand)) { $e.Add('Ange avinstallationskommando.') }
        elseif ($Job.UninstallCommand -match '<[^>]+>') { $e.Add('Avinstallationskommandot innehåller en platshållare (<...>) som måste ersättas.') }
        if ($Job.InstallContext -notin 'System', 'User') { $e.Add('Välj installationskontext.') }
        if ($Job.RestartBehavior -notin 'BasedOnReturnCode', 'Suppress', 'Force', 'App') { $e.Add('Välj omstartsbeteende.') }
        $max = 0
        if (-not [int]::TryParse([string]$Job.MaxRuntimeMinutes, [ref]$max) -or $max -lt 15 -or $max -gt 720) {
            $e.Add('Maximal körtid måste vara mellan 15 och 720 minuter.')
        }
    }

    if ($all -or $Step -eq 'Detection') {
        $d = $Job.Detection
        if (-not $d) { $e.Add('Välj detekteringsmetod.') }
        else {
            switch ($d.Type) {
                'MsiProductCode' {
                    if ($d.ProductCode -notmatch '^\{[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\}$') {
                        $e.Add('MSI-produktkoden måste ha formatet {XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}.')
                    }
                }
                'File' {
                    if ([string]::IsNullOrWhiteSpace($d.Path)) { $e.Add('Ange mapp för filen som ska kontrolleras.') }
                    elseif ($d.Path -match '<[^>]+>') { $e.Add('Mappen för detektering innehåller en platshållare (<...>).') }
                    if ([string]::IsNullOrWhiteSpace($d.FileOrFolder)) { $e.Add('Ange filnamn som ska kontrolleras.') }
                    elseif ($d.FileOrFolder -match '<[^>]+>') { $e.Add('Filnamnet för detektering innehåller en platshållare (<...>).') }
                    if ($d.Version -and $d.Version -notmatch '^\d+(\.\d+){0,3}$') { $e.Add('Versionen för detektering måste vara siffror med punkter, t.ex. 1.2.3.4.') }
                }
                'Registry' {
                    if ($d.KeyPath -notmatch '^(HKEY_LOCAL_MACHINE|HKLM:?)\\') { $e.Add('Registersökvägen måste börja med HKEY_LOCAL_MACHINE\ eftersom installationen sker för datorn.') }
                    elseif ($d.KeyPath -match '<[^>]+>') { $e.Add('Registersökvägen innehåller en platshållare (<...>).') }
                    if ([string]::IsNullOrWhiteSpace($d.ValueName)) { $e.Add('Ange registervärdets namn (t.ex. DisplayVersion).') }
                    if ($d.Version -and $d.Version -notmatch '^\d+(\.\d+){0,3}$') { $e.Add('Versionen för detektering måste vara siffror med punkter.') }
                }
                'Script' {
                    if ([string]::IsNullOrWhiteSpace($d.ScriptPath) -or -not (Test-Path -LiteralPath $d.ScriptPath)) { $e.Add('Välj ett detekteringsskript (.ps1).') }
                }
                default { $e.Add('Välj detekteringsmetod.') }
            }
        }
    }

    if (($all -or $Step -eq 'Target') -and -not $Job.SkipAssignment) {
        $t = $Job.Target
        if ($t.Intent -notin 'Available', 'Required') { $e.Add('Välj om appen ska vara Tillgänglig eller Obligatorisk.') }
        if ($Job.Platform -eq 'SCCM') {
            if ([string]::IsNullOrWhiteSpace($t.CollectionName)) { $e.Add('Välj en collection.') }
            else {
                $blocked = @(Get-PwSetting $Settings 'Sccm.BlockedCollections' $script:DefaultBlockedCollections)
                if ($blocked -contains $t.CollectionName) {
                    $e.Add("Collectionen '$($t.CollectionName)' är spärrad i verktyget för att förhindra oavsiktliga massutskick. Använd en avgränsad collection.")
                }
                $prefixes = @(Get-PwSetting $Settings 'Sccm.AllowedCollectionPrefixes' @())
                if ($prefixes.Count -gt 0) {
                    $ok = $false
                    foreach ($p in $prefixes) { if ($t.CollectionName.StartsWith($p, [System.StringComparison]::OrdinalIgnoreCase)) { $ok = $true } }
                    if (-not $ok) { $e.Add("Collectionen måste börja med något av: $($prefixes -join ', ').") }
                }
            }
        } elseif ($Job.Platform -eq 'Intune') {
            if ([string]::IsNullOrWhiteSpace($t.GroupId)) { $e.Add('Välj en Entra ID-grupp.') }
            elseif ($t.GroupId -notmatch '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$') { $e.Add('Grupp-ID har fel format.') }
        }
        if ($t.Intent -eq 'Required') {
            if (-not $t.DeadlineTime) { $e.Add('Ange deadline för obligatorisk installation.') }
            elseif ($t.AvailableTime -and ([datetime]$t.DeadlineTime) -lt ([datetime]$t.AvailableTime)) { $e.Add('Deadline kan inte vara före tillgänglighetstiden.') }
        }
    }

    if ($all -or $Step -eq 'Summary') {
        if ((Get-PwSetting $Settings 'General.RequireTestConfirmation' $true) -and -not $Job.TestedConfirmed -and -not $Job.Automated) {
            $e.Add('Bekräfta att installationen är testad på en testdator innan utskick.')
        }
    }

    return ,$e.ToArray()
}

function Get-PwJobSummary {
    <# Sammanfattning av jobbet för logg och visning. Innehåller inga hemligheter. #>
    param([Parameter(Mandatory)][hashtable]$Job)
    $installer = $null
    if ($Job.Installer) {
        $installer = [ordered]@{
            fileName  = $Job.Installer.FileName
            type      = $Job.Installer.InstallerType
            framework = $Job.Installer.Framework
            sha256    = $Job.Installer.Sha256
            signature = $Job.Installer.Signature
            files     = $Job.Installer.FolderFileCount
            sizeBytes = $Job.Installer.FolderSizeBytes
        }
    }
    return [ordered]@{
        platform        = $Job.Platform
        objectType      = $(if ($Job.Platform -eq 'SCCM') { $Job.SccmObjectType } else { 'Win32LobApp' })
        name            = $Job.Name
        publisher       = $Job.Publisher
        version         = $Job.Version
        owner           = $Job.Owner
        changeReference = $Job.ChangeReference
        sourcePath      = $Job.SourcePath
        installer       = $installer
        installCommand  = $Job.InstallCommand
        uninstallCommand = $Job.UninstallCommand
        installContext  = $Job.InstallContext
        restartBehavior = $Job.RestartBehavior
        maxRuntime      = $Job.MaxRuntimeMinutes
        detection       = $Job.Detection
        target          = [ordered]@{
            collection    = $Job.Target.CollectionName
            groupId       = $Job.Target.GroupId
            groupName     = $Job.Target.GroupName
            intent        = $Job.Target.Intent
            availableTime = $(if ($Job.Target.AvailableTime) { ([datetime]$Job.Target.AvailableTime).ToString('o') } else { $null })
            deadlineTime  = $(if ($Job.Target.DeadlineTime) { ([datetime]$Job.Target.DeadlineTime).ToString('o') } else { $null })
        }
        testedConfirmed = [bool]$Job.TestedConfirmed
        automated       = [bool]$Job.Automated
        catalogId       = $Job.CatalogId
        verification    = $Job.Verification
        skipAssignment  = [bool]$Job.SkipAssignment
    }
}

function Test-PwIsAccessDenied {
    param($ErrorRecord)
    $ex = $ErrorRecord.Exception
    while ($ex) {
        if ($ex -is [System.UnauthorizedAccessException]) { return $true }
        if ($ex.Message -match '(?i)access (is )?denied|åtkomst nekad|forbidden|403|not authorized|insufficient privileges|0x80070005') { return $true }
        $ex = $ex.InnerException
    }
    return $false
}

function Invoke-PwJob {
    <#
    .SYNOPSIS
        Kör ett paketeringsjobb mot SCCM eller Intune.

    .PARAMETER Progress
        Skriptblock som anropas med (text, procent) för förloppsvisning.

    .PARAMETER Pump
        Skriptblock som anropas regelbundet så att gränssnittet hålls responsivt.

    .PARAMETER DryRun
        Validerar och visar vad som skulle göras, men skapar ingenting. Loggas som DryRun.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Job,
        [Parameter(Mandatory)]$Settings,
        [scriptblock]$Progress = { param($text, $pct) Write-Host ("[{0,3}%] {1}" -f $pct, $text) },
        [scriptblock]$Pump = {},
        [switch]$DryRun
    )

    $errors = Test-PwJob -Job $Job -Settings $Settings -Step All
    if ($errors.Count -gt 0) { throw ("Jobbet är inte komplett:`n - " + ($errors -join "`n - ")) }

    $correlationId = [guid]::NewGuid().ToString()
    $platform = $Job.Platform
    $actor = Get-PwAuditActor
    $who = $actor.windowsAccount
    if ($platform -eq 'Intune' -and $actor.cloudUpn) { $who = $actor.cloudUpn }
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm')
    $how = 'via PaketWizard'
    if ($Job.Automated) { $how = 'automatiskt av PaketWizard Baslinje' }
    $comment = "Skapad $how $script:ToolVersion av $who $stamp. Ärende: $($Job.ChangeReference). Korrelations-ID: $correlationId"
    if ($Job.CatalogId) { $comment += " [PW:$($Job.CatalogId)]" }

    $result = [ordered]@{
        CorrelationId = $correlationId
        Platform      = $platform
        DryRun        = [bool]$DryRun
        Success       = $false
        Steps         = New-Object System.Collections.Generic.List[object]
        Objects       = [ordered]@{}
    }
    $undo = New-Object System.Collections.Generic.Stack[object]

    $step = {
        param([string]$Action, [string]$Text, [int]$Pct, $Target, [scriptblock]$Do, [scriptblock]$Undo, [bool]$ReadOnly = $false)
        & $Progress $Text $Pct
        & $Pump
        if ($DryRun -and -not $ReadOnly) {
            Write-PwAuditEvent -Action $Action -Outcome 'DryRun' -Platform $platform -CorrelationId $correlationId -Target $Target -Message "Testkörning: $Text" | Out-Null
            $result.Steps.Add([pscustomobject]@{ Action = $Action; Text = $Text; Outcome = 'DryRun' })
            return $null
        }
        try {
            $out = & $Do
            Write-PwAuditEvent -Action $Action -Outcome 'Success' -Platform $platform -CorrelationId $correlationId -Target $Target -Details $out -Message $Text | Out-Null
            $result.Steps.Add([pscustomobject]@{ Action = $Action; Text = $Text; Outcome = 'Success' })
            if ($Undo) { $undo.Push([pscustomobject]@{ Action = $Action; Target = $Target; Undo = $Undo; Output = $out }) }
            return $out
        } catch {
            $denied = Test-PwIsAccessDenied $_
            $outcome = 'Failure'
            if ($denied) { $outcome = 'Denied' }
            Write-PwAuditEvent -Action $Action -Outcome $outcome -Platform $platform -CorrelationId $correlationId -Target $Target -Message $_.Exception.Message -Details ([ordered]@{
                error = $_.Exception.Message; errorType = $_.Exception.GetType().FullName; accessDenied = $denied
            }) | Out-Null
            $result.Steps.Add([pscustomobject]@{ Action = $Action; Text = $Text; Outcome = $outcome; Error = $_.Exception.Message })
            throw
        }
    }

    $startOutcome = 'Started'
    if ($DryRun) { $startOutcome = 'DryRun' }
    Write-PwAuditEvent -Action 'Job.Start' -Outcome $startOutcome -Platform $platform -CorrelationId $correlationId `
        -Target ([ordered]@{ name = $Job.Name; version = $Job.Version; changeReference = $Job.ChangeReference }) -Details (Get-PwJobSummary $Job) | Out-Null

    try {
        if ($platform -eq 'SCCM') {
            $siteCode = Get-PwSetting $Settings 'Sccm.SiteCode'
            $contentRoot = Expand-PwPath (Get-PwSetting $Settings 'Sccm.ContentRoot')
            $dpGroups = @(Get-PwSetting $Settings 'Sccm.DistributionPointGroups' @())
            $contentPath = Get-PwSccmContentPath -ContentRoot $contentRoot -Job $Job
            $sourceFolder = $Job.SourceFolder
            if (-not $sourceFolder) { $sourceFolder = Split-Path $Job.SourcePath -Parent }
            $objType = $Job.SccmObjectType
            $result.Objects.ContentPath = $contentPath

            # Förkontroller (läsning)
            & $step 'SCCM.Precheck' 'Kontrollerar att namnet är ledigt...' 5 ([ordered]@{ name = $Job.Name; site = $siteCode }) {
                $exists = $false
                if ($objType -eq 'Application') { $exists = Test-PwSccmApplicationExists -Name $Job.Name }
                else { $exists = Test-PwSccmPackageExists -Name $Job.Name }
                if ($exists) { throw "Det finns redan ett objekt ($objType) med namnet '$($Job.Name)'. Välj ett annat namn eller lägg till versionen i namnet." }
                [ordered]@{ nameAvailable = $true }
            } $null $true | Out-Null

            & $step 'SCCM.Content.Copy' "Kopierar filer till $contentPath..." 15 ([ordered]@{ source = $sourceFolder; destination = $contentPath }) {
                $manifest = Copy-PwSccmContent -SourceFolder $sourceFolder -Destination $contentPath
                $jobFile = Join-Path $contentPath '_PaketWizard.json'
                $doc = [ordered]@{ createdBy = $who; createdUtc = [datetime]::UtcNow.ToString('o'); correlationId = $correlationId; tool = "PaketWizard $script:ToolVersion"; job = (Get-PwJobSummary $Job); files = $manifest }
                [System.IO.File]::WriteAllText($jobFile, ($doc | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
                [ordered]@{ fileCount = @($manifest).Count; files = @($manifest | Select-Object -First 200) }
            } { param($o) Remove-Item -LiteralPath $contentPath -Recurse -Force -ErrorAction Stop } | Out-Null

            if ($objType -eq 'Application') {
                & $step 'SCCM.Application.Create' "Skapar application '$($Job.Name)'..." 35 ([ordered]@{ type = 'Application'; name = $Job.Name; version = $Job.Version; site = $siteCode }) {
                    New-PwSccmApplication -Job $Job -AdminComment $comment
                } { param($o) Remove-PwSccmObject -ObjectType Application -Name $Job.Name } | Out-Null

                & $step 'SCCM.DeploymentType.Create' 'Lägger till distributionstyp och detektering...' 50 ([ordered]@{ application = $Job.Name; detection = $Job.Detection.Type }) {
                    Add-PwSccmDeploymentType -Job $Job -ContentPath $contentPath -Settings $Settings
                } $null | Out-Null
            } else {
                & $step 'SCCM.Package.Create' "Skapar package '$($Job.Name)' med program..." 40 ([ordered]@{ type = 'Package'; name = $Job.Name; version = $Job.Version; site = $siteCode }) {
                    New-PwSccmPackage -Job $Job -ContentPath $contentPath -AdminComment $comment
                } { param($o) Remove-PwSccmObject -ObjectType Package -Name $Job.Name } | Out-Null
            }

            if ($dpGroups.Count -gt 0) {
                & $step 'SCCM.Content.Distribute' "Distribuerar innehåll till: $($dpGroups -join ', ')..." 65 ([ordered]@{ name = $Job.Name; dpGroups = $dpGroups }) {
                    Start-PwSccmDistribution -Name $Job.Name -ObjectType $objType -DistributionPointGroups $dpGroups
                    [ordered]@{ distributionStarted = $true }
                } $null | Out-Null
            }

            $collection = $Job.Target.CollectionName
            if ($Job.SkipAssignment) {
                # Utskick hanteras av anroparen (baslinjemodulen)
            }
            elseif ($objType -eq 'Application') {
                & $step 'SCCM.Application.Deploy' "Skapar distribution mot '$collection' ($($Job.Target.Intent))..." 85 ([ordered]@{ application = $Job.Name; collection = $collection; intent = $Job.Target.Intent }) {
                    New-PwSccmApplicationDeployment -Job $Job
                } { param($o) Remove-PwSccmObject -ObjectType ApplicationDeployment -Name $Job.Name -CollectionName $collection } | Out-Null
            } else {
                & $step 'SCCM.Package.Deploy' "Skapar distribution mot '$collection' ($($Job.Target.Intent))..." 85 ([ordered]@{ package = $Job.Name; collection = $collection; intent = $Job.Target.Intent }) {
                    New-PwSccmPackageDeployment -Job $Job
                } { param($o) Remove-PwSccmObject -ObjectType PackageDeployment -Name $Job.Name -CollectionName $collection } | Out-Null
            }
        }
        elseif ($platform -eq 'Intune') {
            $tool = Expand-PwPath (Get-PwSetting $Settings 'Intune.IntuneWinAppUtilPath')
            $workRoot = Expand-PwPath (Get-PwSetting $Settings 'Intune.WorkFolder' '%LOCALAPPDATA%\PaketWizard\work')
            $work = Join-Path $workRoot $correlationId
            $sourceFolder = $Job.SourceFolder
            if (-not $sourceFolder) { $sourceFolder = Split-Path $Job.SourcePath -Parent }
            $setupFile = Split-Path $Job.SourcePath -Leaf
            if ($Job.InstallerType -eq 'PSADT')  { $setupFile = 'Deploy-Application.exe' }
            if ($Job.InstallerType -eq 'PSADT4') { $setupFile = 'Invoke-AppDeployToolkit.exe' }
            $meta = $null
            $appInfo = $null

            try {
                & $step 'Intune.Precheck' 'Kontrollerar att namnet är ledigt i Intune...' 5 ([ordered]@{ name = $Job.Name }) {
                    if (Test-PwIntuneAppExists -DisplayName $Job.Name) {
                        throw "Det finns redan en app i Intune med namnet '$($Job.Name)'. Lägg till versionen i namnet eller välj ett annat namn."
                    }
                    [ordered]@{ nameAvailable = $true }
                } $null $true | Out-Null

                $pkg = & $step 'Intune.Package.Create' 'Paketerar till .intunewin (Win32 Content Prep Tool)...' 15 ([ordered]@{ source = $sourceFolder; setupFile = $setupFile }) {
                    $p = New-PwIntuneWinPackage -ToolPath $tool -SourceFolder $sourceFolder -SetupFile $setupFile -OutputFolder (Join-Path $work 'out')
                    [ordered]@{ intunewin = $p; sha256 = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash; sizeBytes = (Get-Item -LiteralPath $p).Length }
                } $null

                if (-not $DryRun) {
                    $meta = Get-PwIntuneWinMetadata -Path $pkg.intunewin -ExtractFolder (Join-Path $work 'extract')
                    if ($Job.Detection.Type -eq 'MsiProductCode' -and -not $Job.Detection.ProductCode -and $meta.Msi) {
                        $Job.Detection.ProductCode = $meta.Msi.ProductCode
                    }
                }

                $created = [ordered]@{ appId = $null }
                $onCreated = {
                    param($id)
                    $created.appId = $id
                    $result.Objects.AppId = $id
                    # Logga direkt att objektet finns, även om uppladdningen senare skulle misslyckas
                    Write-PwAuditEvent -Action 'Intune.Win32App.Create' -Outcome 'Success' -Platform 'Intune' -CorrelationId $correlationId `
                        -Target ([ordered]@{ type = 'win32LobApp'; appId = $id; name = $Job.Name; version = $Job.Version }) -Message 'Appobjekt skapat i Intune' | Out-Null
                    $undo.Push([pscustomobject]@{ Action = 'Intune.Win32App.Create'; Target = [ordered]@{ appId = $id; name = $Job.Name }; Undo = { param($o) Remove-PwIntuneApp -AppId $o.appId }; Output = [ordered]@{ appId = $id } })
                }.GetNewClosure()

                $appInfo = & $step 'Intune.Win32App.Upload' "Skapar Win32-appen '$($Job.Name)' och laddar upp innehållet..." 30 ([ordered]@{ name = $Job.Name; version = $Job.Version }) {
                    $prog = { param($t, $p) & $Progress $t ([int](30 + $p * 0.5)) }.GetNewClosure()
                    $r = New-PwIntuneWin32App -Job $Job -Metadata $meta -Notes $comment -OnCreated $onCreated -Progress $prog -Pump $Pump
                    [ordered]@{ appId = $r.AppId; contentVersion = $r.ContentVersion; fileName = $r.FileName }
                } $null

                if (-not $DryRun) { $result.Objects.AppId = $appInfo.appId }
                $appIdForAssign = $null
                if ($appInfo) { $appIdForAssign = $appInfo.appId }

                if (-not $Job.SkipAssignment) {
                & $step 'Intune.Win32App.Assign' "Tilldelar gruppen '$($Job.Target.GroupName)' ($($Job.Target.Intent))..." 90 ([ordered]@{ appId = $appIdForAssign; groupId = $Job.Target.GroupId; groupName = $Job.Target.GroupName; intent = $Job.Target.Intent }) {
                    Set-PwIntuneAssignment -AppId $appIdForAssign -Job $Job
                } $null | Out-Null
                }
            }
            finally {
                if ($work -and (Test-Path -LiteralPath $work)) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
            }
        }

        $result.Success = $true
        $endOutcome = 'Success'
        if ($DryRun) { $endOutcome = 'DryRun' }
        Write-PwAuditEvent -Action 'Job.Complete' -Outcome $endOutcome -Platform $platform -CorrelationId $correlationId `
            -Target ([ordered]@{ name = $Job.Name; version = $Job.Version }) -Details $result.Objects -Message 'Jobbet slutfördes' | Out-Null
        & $Progress 'Klart!' 100
    }
    catch {
        $err = $_
        $denied = Test-PwIsAccessDenied $err
        $failOutcome = 'Failure'
        if ($denied) { $failOutcome = 'Denied' }
        Write-PwAuditEvent -Action 'Job.Failed' -Outcome $failOutcome -Platform $platform -CorrelationId $correlationId `
            -Target ([ordered]@{ name = $Job.Name; version = $Job.Version }) -Message $err.Exception.Message -Details ([ordered]@{ accessDenied = $denied }) | Out-Null

        if ($Job.RollbackOnFailure -and $undo.Count -gt 0) {
            & $Progress 'Fel uppstod, återställer det som skapats...' 0
            while ($undo.Count -gt 0) {
                $u = $undo.Pop()
                try {
                    & $u.Undo $u.Output
                    Write-PwAuditEvent -Action ($u.Action + '.Rollback') -Outcome 'RolledBack' -Platform $platform -CorrelationId $correlationId -Target $u.Target -Message 'Återställt efter fel' | Out-Null
                } catch {
                    Write-PwAuditEvent -Action ($u.Action + '.Rollback') -Outcome 'Failure' -Platform $platform -CorrelationId $correlationId -Target $u.Target -Message ("Återställning misslyckades, manuell åtgärd krävs: " + $_.Exception.Message) | Out-Null
                }
            }
        }
        $result.Error = $err.Exception.Message
        $result.AccessDenied = $denied
        $ex = New-Object System.Exception(($err.Exception.Message), $err.Exception)
        $ex.Data['PwResult'] = $result
        throw $ex
    }
    return [pscustomobject]$result
}

Export-ModuleMember -Function Get-PwToolVersion, ConvertTo-PwHashtable, Get-PwSetting, Get-PwSettings, New-PwJob, Test-PwJob,
    Get-PwJobSummary, Test-PwIsAccessDenied, Invoke-PwJob
