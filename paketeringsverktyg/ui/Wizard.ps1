<#
.SYNOPSIS
    Guiden (WPF). Dot-sourcas från Start-PaketWizard.ps1 och förutsätter att modulerna är laddade
    och att följande variabler finns: $Settings, $AuditInfo, $DryRun, $UseDeviceCode, $PSScriptRoot.

    Händelsehanterare ändrar bara innehållet i hashtabellerna $ui och $state (de tilldelas aldrig om),
    så de fungerar oavsett i vilket scope WPF anropar dem.
#>

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

$xamlPath = Join-Path $PSScriptRoot 'ui\MainWindow.xaml'
[xml]$xaml = Get-Content -LiteralPath $xamlPath -Raw -Encoding UTF8
$window = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))

$ui = @{}
$xNs = 'http://schemas.microsoft.com/winfx/2006/xaml'
$nsm = New-Object System.Xml.XmlNamespaceManager($xaml.NameTable)
$nsm.AddNamespace('x', $xNs)
foreach ($node in $xaml.SelectNodes('//*[@x:Name]', $nsm)) {
    $name = $node.GetAttribute('Name', $xNs)
    $ui[$name] = $window.FindName($name)
}
$ui.Window = $window

$state = @{
    Job           = (New-PwJob)
    Page          = 0
    Connected     = @{ SCCM = $null; Intune = $null }
    Busy          = $false
    Collections   = $null
    Finished      = $false
    LastResult    = $null
}
$state.Job.RollbackOnFailure = [bool](Get-PwSetting $Settings 'General.RollbackOnFailure' $true)

$brushCurrent = [System.Windows.Media.Brushes]::White
$brushDone    = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(0x86, 0xEF, 0xAC))
$brushTodo    = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(0x94, 0xA3, 0xB8))

$pump = { $ui.Window.Dispatcher.Invoke([Action]{ }, [System.Windows.Threading.DispatcherPriority]::Background) }

#region Hjälptexter

function Get-PwHelp {
    param([int]$Page, [string]$Platform)
    $sccm = ($Platform -eq 'SCCM')
    switch ($Page) {
        0 {
            $t = "Verktyget gör inget som du inte redan har behörighet till. Det är bara ett förenklat gränssnitt.`n`n"
            if ($sccm) {
                $t += "SCCM: anslutningen görs med ditt Windows-konto. Rollerna i Configuration Manager (t.ex. 'Application Administrator' eller 'Application Author' + 'Application Deployment Manager') avgör vad du får skapa och vilka collections du får skicka ut till.`n`nKör verktyget med ditt administratörskonto (t.ex. via 'Kör som annan användare') om du har ett separat sådant."
            } else {
                $t += "Intune: du loggar in med ditt eget konto, inklusive MFA. Rollen 'Intune Administrator' i Entra ID, eller en Intune-roll som 'Application Manager', krävs för att skapa och tilldela appar.`n`nOm du använder PIM (Privileged Identity Management) ska du aktivera rollen innan du loggar in."
            }
            $t += "`n`nTestkörning: kryssa i rutan om du vill se vad som skulle hända utan att något skapas. Bra när du lär dig verktyget."
            return @('Inloggning och behörighet', $t)
        }
        1 { return @('Vilken fil ska jag välja?', "• MSI-fil: bäst. Verktyget läser automatiskt namn, version och produktkod.`n`n• EXE-fil: verktyget försöker känna igen installationsprogrammet och föreslår tysta växlar, men kontrollera dem alltid.`n`n• PSAppDeployToolkit: välj Deploy-Application.exe eller Invoke-AppDeployToolkit.exe i paketmappen.`n`n• PowerShell-skript (.ps1): för egna installationsskript.`n`nLadda bara ner installationsfiler från leverantörens officiella webbplats. Verktyget kontrollerar filens digitala signatur och sparar en kontrollsumma (SHA-256) i loggen.") }
        2 { return @('Namn och version', "Namnet visas för användarna. Undvik interna förkortningar.`n`nVersionen ska stämma med leverantörens version. Den används för att skilja olika utgåvor åt.`n`nÄrendenummer: ange numret på beställningen eller ändringsärendet. Det knyter utskicket till ett godkännande och krävs för spårbarheten (NIS2).`n`nAnsvarig: den person eller funktion som äger appen och svarar på frågor om den.") }
        3 { return @('Tyst installation', "Kommandot körs på varje dator utan att någon användare ser det. Det måste därför vara helt tyst och får inte vänta på klick.`n`nInstallera för datorn: rekommenderas för nästan alla appar. Installationen körs som SYSTEM.`n`nInstallera för användaren: bara för appar som installeras i användarprofilen (t.ex. vissa Teams-tillägg).`n`nOmstart: 'Utifrån returkod' betyder att datorn bara startas om när installationsprogrammet begär det (kod 3010/1641), och då med förvarning till användaren.`n`nLoggfiler från MSI-installationer hamnar i C:\Windows\Logs\Software.") }
        4 { return @('Detektering', "Detekteringen svarar på frågan: är appen installerad på den här datorn?`n`n• MSI-produktkod: enklast och säkrast för MSI-filer.`n`n• Fil: välj programmets huvudfil (t.ex. %ProgramFiles%\7-Zip\7z.exe). Med minsta version upptäcks också gamla versioner som ska uppgraderas.`n`n• Register: titta under HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall på en testdator efter installationen.`n`nTesta alltid detekteringen. Fel här är den vanligaste orsaken till misslyckade utskick.") }
        5 {
            if ($sccm) { return @('Collections', "En collection är en grupp datorer (eller användare) i SCCM.`n`nBörja alltid med en pilot- eller testcollection innan du skickar ut till många.`n`nAv säkerhetsskäl är breda standardcollections som 'All Systems' spärrade i verktyget.`n`nTillgänglig: syns i Software Center och användaren installerar själv.`nObligatorisk: installeras automatiskt senast vid deadline.") }
            return @('Grupper i Entra ID', "Sök på gruppens namn (minst två tecken).`n`n• Obligatorisk: fungerar med både enhets- och användargrupper.`n• Tillgänglig: kräver en användargrupp. Appen visas då i Företagsportalen.`n`nBörja alltid med en pilotgrupp. Det kan ta upp till en timme innan datorerna hämtar appen.")
        }
        6 { return @('Innan du skapar', "Gå igenom sammanfattningen.`n`nNär du klickar på Skapa:`n1. Allt loggas med ditt namn, din dator och tidpunkten.`n2. Objekten skapas med dina behörigheter.`n3. Om något steg misslyckas tas det som hunnit skapas bort automatiskt, och även det loggas.`n`nOm du saknar behörighet för något steg stoppas jobbet och försöket loggas som 'Denied'.") }
        7 { return @('Vad händer nu?', "SCCM: innehållet distribueras till distributionspunkterna. Följ förloppet under Monitoring > Distribution Status. Klienterna hämtar policyn vid nästa policycykel.`n`nIntune: appen syns under Appar > Windows. Installationsstatus finns under appens 'Device install status'.`n`nKorrelations-ID:t kopplar ihop alla logghändelser för det här utskicket.") }
    }
}

#endregion

#region Hjälpfunktioner för gränssnittet

function Get-PwPlatform { if ($ui.RbIntune.IsChecked) { 'Intune' } else { 'SCCM' } }

function Get-PwComboTag { param($Combo) if ($Combo.SelectedItem) { [string]$Combo.SelectedItem.Tag } else { $null } }

function Set-PwComboTag {
    param($Combo, [string]$Tag)
    foreach ($item in $Combo.Items) { if ([string]$item.Tag -eq $Tag) { $Combo.SelectedItem = $item; return } }
}

function Get-PwDateTime {
    param($DatePicker, $TimeBox)
    if (-not $DatePicker.SelectedDate) { return $null }
    $d = [datetime]$DatePicker.SelectedDate
    $ts = [timespan]::Zero
    if (-not [timespan]::TryParse(($TimeBox.Text.Trim()), [ref]$ts)) { $ts = New-TimeSpan -Hours 8 }
    return $d.Date.Add($ts)
}

function Add-PwLog {
    param([string]$Text)
    $ui.TxtLog.AppendText(('{0}  {1}{2}' -f (Get-Date).ToString('HH:mm:ss'), $Text, [Environment]::NewLine))
    $ui.TxtLog.ScrollToEnd()
}

function Set-PwBusy {
    param([bool]$Busy)
    $state.Busy = $Busy
    $ui.BtnNext.IsEnabled = -not $Busy
    $ui.BtnBack.IsEnabled = (-not $Busy) -and $state.Page -gt 0 -and $state.Page -lt 7
    $ui.BtnClose.IsEnabled = -not $Busy
    $ui.BtnConnect.IsEnabled = -not $Busy
    if ($Busy) { $ui.Window.Cursor = [System.Windows.Input.Cursors]::Wait } else { $ui.Window.Cursor = $null }
    & $pump
}

function Update-PwDetectionPanels {
    $tag = Get-PwComboTag $ui.CmbDetection
    $ui.PanelMsi.Visibility      = $(if ($tag -eq 'MsiProductCode') { 'Visible' } else { 'Collapsed' })
    $ui.PanelFile.Visibility     = $(if ($tag -eq 'File') { 'Visible' } else { 'Collapsed' })
    $ui.PanelRegistry.Visibility = $(if ($tag -eq 'Registry') { 'Visible' } else { 'Collapsed' })
    $ui.PanelScript.Visibility   = $(if ($tag -eq 'Script') { 'Visible' } else { 'Collapsed' })
    $ui.Chk64Bit.Visibility      = $(if ($tag -in 'File', 'Registry') { 'Visible' } else { 'Collapsed' })
}

function Read-PwPage {
    <# Läser in fälten från aktuell sida till jobbet. #>
    param([int]$Page)
    $j = $state.Job
    switch ($Page) {
        0 { $j.Platform = Get-PwPlatform }
        1 {
            $j.SourcePath = $ui.TxtSourcePath.Text.Trim()
            if ($j.SourcePath) { $j.SourceFolder = Split-Path $j.SourcePath -Parent }
            $j.SccmObjectType = $(if ($ui.RbPackage.IsChecked) { 'Package' } else { 'Application' })
        }
        2 {
            $j.Name = $ui.TxtName.Text.Trim(); $j.Publisher = $ui.TxtPublisher.Text.Trim(); $j.Version = $ui.TxtVersion.Text.Trim()
            $j.Description = $ui.TxtDescription.Text.Trim(); $j.Owner = $ui.TxtOwner.Text.Trim(); $j.ChangeReference = $ui.TxtChange.Text.Trim()
            $j.IconPath = $ui.TxtIcon.Text.Trim()
        }
        3 {
            $j.InstallCommand = $ui.TxtInstallCmd.Text.Trim(); $j.UninstallCommand = $ui.TxtUninstallCmd.Text.Trim()
            $j.InstallContext = Get-PwComboTag $ui.CmbContext; $j.RestartBehavior = Get-PwComboTag $ui.CmbRestart
            $j.MaxRuntimeMinutes = $ui.TxtMaxRuntime.Text.Trim()
        }
        4 {
            $d = $j.Detection
            $d.Type = Get-PwComboTag $ui.CmbDetection
            $d.ProductCode = $ui.TxtProductCode.Text.Trim()
            if ($d.Type -eq 'File') {
                $d.Path = $ui.TxtFilePath.Text.Trim(); $d.FileOrFolder = $ui.TxtFileName.Text.Trim(); $d.Version = $ui.TxtFileVersion.Text.Trim()
            } elseif ($d.Type -eq 'Registry') {
                $d.KeyPath = $ui.TxtRegKey.Text.Trim(); $d.ValueName = $ui.TxtRegValueName.Text.Trim()
                $d.ValueData = $ui.TxtRegValueData.Text.Trim(); $d.Version = $ui.TxtRegVersion.Text.Trim()
            }
            $d.ScriptPath = $ui.TxtScriptPath.Text.Trim()
            $d.Is64Bit = [bool]$ui.Chk64Bit.IsChecked
        }
        5 {
            $t = $j.Target
            $t.Intent = $(if ($ui.RbRequired.IsChecked) { 'Required' } else { 'Available' })
            $t.AvailableTime = Get-PwDateTime $ui.DpAvailable $ui.TxtAvailableTime
            $t.DeadlineTime = $(if ($t.Intent -eq 'Required') { Get-PwDateTime $ui.DpDeadline $ui.TxtDeadlineTime } else { $null })
        }
        6 { $j.TestedConfirmed = [bool]$ui.ChkTested.IsChecked }
    }
}

function Get-PwSummaryText {
    $j = $state.Job
    $intentText = $(if ($j.Target.Intent -eq 'Required') { 'Obligatorisk' } else { 'Tillgänglig' })
    $target = $(if ($j.Platform -eq 'SCCM') { "Collection: $($j.Target.CollectionName)" } else { "Entra-grupp: $($j.Target.GroupName) ($($j.Target.GroupId))" })
    $det = switch ($j.Detection.Type) {
        'MsiProductCode' { "MSI-produktkod $($j.Detection.ProductCode)" }
        'File'     { "Fil $($j.Detection.Path)\$($j.Detection.FileOrFolder)" + $(if ($j.Detection.Version) { " >= $($j.Detection.Version)" } else { ' finns' }) }
        'Registry' { "Register $($j.Detection.KeyPath) [$($j.Detection.ValueName)]" + $(if ($j.Detection.Version) { " >= $($j.Detection.Version)" } elseif ($j.Detection.ValueData) { " = $($j.Detection.ValueData)" } else { ' finns' }) }
        'Script'   { "Skript $($j.Detection.ScriptPath)" }
    }
    $obj = $(if ($j.Platform -eq 'SCCM') { "SCCM $($j.SccmObjectType)" } else { 'Intune Win32-app' })
    $actor = Get-PwAuditActor
    $who = $actor.windowsAccount
    if ($j.Platform -eq 'Intune' -and $actor.cloudUpn) { $who = "$($actor.cloudUpn) (via $($actor.windowsAccount))" }
    $lines = @(
        "Plattform      : $obj"
        "Namn           : $($j.Name)"
        "Tillverkare    : $($j.Publisher)"
        "Version        : $($j.Version)"
        "Ärende         : $($j.ChangeReference)"
        "Ansvarig       : $($j.Owner)"
        "Källa          : $($j.SourcePath)"
        "Installera     : $($j.InstallCommand)"
        "Avinstallera   : $($j.UninstallCommand)"
        "Kontext        : $(if ($j.InstallContext -eq 'User') { 'Användare' } else { 'Dator (SYSTEM)' })"
        "Omstart        : $($j.RestartBehavior)"
        "Max körtid     : $($j.MaxRuntimeMinutes) min"
        "Detektering    : $det"
        "Målgrupp       : $target"
        "Utskickstyp    : $intentText"
        "Tillgänglig    : $(if ($j.Target.AvailableTime) { ([datetime]$j.Target.AvailableTime).ToString('yyyy-MM-dd HH:mm') })"
        "Deadline       : $(if ($j.Target.DeadlineTime) { ([datetime]$j.Target.DeadlineTime).ToString('yyyy-MM-dd HH:mm') } else { '-' })"
        ''
        "Utförs av      : $who"
    )
    if ($j.Platform -eq 'SCCM') {
        $lines += "Paketkälla     : $(Get-PwSccmContentPath -ContentRoot (Expand-PwPath (Get-PwSetting $Settings 'Sccm.ContentRoot')) -Job $j)"
        $dp = @(Get-PwSetting $Settings 'Sccm.DistributionPointGroups' @())
        $lines += "DP-grupper     : $($dp -join ', ')"
    }
    if ($DryRun -or $ui.ChkDryRun.IsChecked) { $lines += ''; $lines += 'TESTKÖRNING: ingenting skapas.' }
    return ($lines -join "`n")
}

function Show-PwPage {
    param([int]$Page)
    $state.Page = $Page
    $ui.Pages.SelectedIndex = $Page
    $ui.TxtErrors.Text = ''
    $platform = Get-PwPlatform
    for ($i = 0; $i -le 7; $i++) {
        $tb = $ui["Step$i"]
        if ($i -eq $Page) { $tb.Foreground = $brushCurrent; $tb.FontWeight = 'SemiBold' }
        elseif ($i -lt $Page) { $tb.Foreground = $brushDone; $tb.FontWeight = 'Normal' }
        else { $tb.Foreground = $brushTodo; $tb.FontWeight = 'Normal' }
    }
    $help = Get-PwHelp -Page $Page -Platform $platform
    $ui.TxtHelpTitle.Text = $help[0]
    $ui.TxtHelp.Text = $help[1]

    $ui.BtnBack.IsEnabled = ($Page -gt 0 -and $Page -lt 7)
    $ui.BtnNext.Visibility = $(if ($Page -eq 7) { 'Collapsed' } else { 'Visible' })
    $isDry = ($DryRun -or $ui.ChkDryRun.IsChecked)
    $ui.BtnNext.Content = $(if ($Page -eq 6) { if ($isDry) { 'Testkör' } else { 'Skapa' } } else { 'Nästa >' })

    switch ($Page) {
        0 { Update-PwConnectHelp }
        1 { $ui.CardSccmType.Visibility = $(if ($platform -eq 'SCCM') { 'Visible' } else { 'Collapsed' }) }
        4 { Update-PwDetectionPanels }
        5 {
            if ($platform -eq 'SCCM') {
                $ui.TxtTargetLead.Text = 'Välj vilken collection appen ska skickas ut till. Skriv i sökrutan för att filtrera listan.'
                if (-not $state.Collections) { Update-PwTargetList }
            } else {
                $ui.TxtTargetLead.Text = 'Sök efter den Entra ID-grupp (enheter eller användare) som appen ska tilldelas.'
            }
        }
        6 { $ui.TxtSummary.Text = Get-PwSummaryText }
    }
}

function Update-PwConnectHelp {
    $p = Get-PwPlatform
    $conn = $state.Connected[$p]
    if ($p -eq 'SCCM') {
        $ui.TxtConnectHelp.Text = "Ansluter till plats $(Get-PwSetting $Settings 'Sccm.SiteCode') på $(Get-PwSetting $Settings 'Sccm.ProviderMachineName') med ditt Windows-konto ($((Get-PwAuditActor).windowsAccount))."
    } else {
        $ui.TxtConnectHelp.Text = "Ett inloggningsfönster från Microsoft öppnas. Logga in med ditt administratörskonto i tenant $(Get-PwSetting $Settings 'Intune.TenantId')."
    }
    if ($conn) {
        $ui.TxtConnectStatus.Text = "✔ Ansluten som $($conn.Account)"
        $ui.TxtConnectStatus.Foreground = [System.Windows.Media.Brushes]::DarkGreen
        $ui.TxtRoles.Text = "Roller: $(@($conn.Roles) -join ', ')"
        $ui.BtnConnect.Content = 'Anslut igen'
    } else {
        $ui.TxtConnectStatus.Text = 'Inte ansluten'
        $ui.TxtConnectStatus.Foreground = [System.Windows.Media.Brushes]::DimGray
        $ui.TxtRoles.Text = ''
        $ui.BtnConnect.Content = 'Anslut'
    }
}

function Update-PwSideIdentity {
    $a = Get-PwAuditActor
    $t = $a.windowsAccount
    if ($a.cloudUpn) { $t += "`n$($a.cloudUpn)" }
    $ui.TxtSideIdentity.Text = $t
}

function Update-PwTargetList {
    $platform = Get-PwPlatform
    $search = $ui.TxtTargetSearch.Text.Trim()
    $items = @()
    try {
        Set-PwBusy $true
        if ($platform -eq 'SCCM') {
            if (-not $state.Collections) {
                $types = @('Device')
                if ($state.Job.InstallContext -eq 'User' -or $state.Job.SccmObjectType -eq 'Package') { $types += 'User' }
                $all = @()
                foreach ($t in $types) {
                    $label = $(if ($t -eq 'User') { 'användare' } else { 'enheter' })
                    $all += @(Get-PwSccmCollections -Type $t | ForEach-Object {
                        [pscustomobject]@{ Name = $_.Name; Info = "$($_.CollectionID) · $($_.MemberCount) $label"; Id = $_.CollectionID }
                    })
                }
                $state.Collections = $all
            }
            $items = @($state.Collections | Where-Object { -not $search -or $_.Name -like "*$search*" })
        } else {
            if ($search.Length -lt 2) { $ui.TxtErrors.Text = 'Skriv minst två tecken av gruppnamnet och klicka på Sök.'; return }
            $items = @(Find-PwEntraGroup -Search $search | ForEach-Object {
                $kind = $(if ($_.Dynamic) { 'Dynamisk' } else { 'Tilldelad' })
                [pscustomobject]@{ Name = $_.DisplayName; Info = "$kind · $($_.Description)"; Id = $_.Id }
            })
        }
        $ui.LstTargets.ItemsSource = $items
        if (-not $items) { $ui.TxtErrors.Text = 'Inga träffar.' }
    } catch {
        $ui.TxtErrors.Text = "Kunde inte hämta målgrupper: $($_.Exception.Message)"
    } finally { Set-PwBusy $false }
}

function Set-PwFromInstaller {
    param($Info)
    $j = $state.Job
    $j.Installer = $Info
    $j.InstallerType = $Info.InstallerType
    if ($Info.ProductName) { $ui.TxtName.Text = $Info.ProductName }
    if ($Info.Publisher) { $ui.TxtPublisher.Text = $Info.Publisher }
    if ($Info.Version) { $ui.TxtVersion.Text = $Info.Version }
    $ui.TxtInstallCmd.Text = $Info.SuggestedInstall
    $ui.TxtUninstallCmd.Text = $Info.SuggestedUninstall
    $conf = switch ($Info.Confidence) { 'High' { 'Hög' } 'Medium' { 'Medel. Kontrollera kommandot' } default { 'Låg. Du måste kontrollera och justera kommandot' } }
    $ui.TxtCmdNote.Text = "Säkerhet i förslaget: $conf.`n$($Info.Note)"

    $d = $Info.SuggestedDetection
    if ($d) {
        Set-PwComboTag $ui.CmbDetection $d.Type
        if ($d.Type -eq 'MsiProductCode') { $ui.TxtProductCode.Text = [string]$d.ProductCode }
        if ($d.Type -eq 'File') { $ui.TxtFilePath.Text = $d.Path; $ui.TxtFileName.Text = $d.FileOrFolder; $ui.TxtFileVersion.Text = [string]$d.Version }
        if ($d.Type -eq 'Registry') { $ui.TxtRegKey.Text = $d.KeyPath; $ui.TxtRegValueName.Text = $d.ValueName }
    }

    $sig = '-'
    if ($Info.Signature) { $sig = "$($Info.Signature.Status) $($Info.Signature.Signer)" }
    $size = '-'
    if ($Info.FolderSizeBytes) { $size = '{0:N1} MB i {1} filer' -f ($Info.FolderSizeBytes / 1MB), $Info.FolderFileCount }
    $fw = ''
    if ($Info.Framework -and $Info.Framework -ne 'Unknown') { $fw = " ($($Info.Framework))" }
    $ui.TxtAnalysis.Text = @(
        "Typ         : $($Info.InstallerType)$fw"
        "Produkt     : $($Info.ProductName)"
        "Tillverkare : $($Info.Publisher)"
        "Version     : $($Info.Version)"
        "Produktkod  : $($Info.ProductCode)"
        "Signatur    : $sig"
        "SHA-256     : $($Info.Sha256)"
        "Paketstorlek: $size"
    ) -join "`n"
    $ui.TxtWarnings.Text = (@($Info.Warnings) | ForEach-Object { "⚠ $_" }) -join "`n"
    $ui.CardAnalysis.Visibility = 'Visible'
}

function Reset-PwWizard {
    $platform = $state.Job.Platform
    $state.Job = New-PwJob
    $state.Job.Platform = $platform
    $state.Job.RollbackOnFailure = [bool](Get-PwSetting $Settings 'General.RollbackOnFailure' $true)
    foreach ($n in 'TxtSourcePath','TxtName','TxtPublisher','TxtVersion','TxtDescription','TxtOwner','TxtChange','TxtIcon','TxtInstallCmd','TxtUninstallCmd',
                   'TxtProductCode','TxtFilePath','TxtFileName','TxtFileVersion','TxtRegKey','TxtRegValueData','TxtRegVersion','TxtScriptPath','TxtTargetSearch','TxtLog','TxtCmdNote') {
        $ui[$n].Text = ''
    }
    $ui.TxtRegValueName.Text = 'DisplayVersion'
    $ui.TxtMaxRuntime.Text = [string](Get-PwSetting $Settings 'General.DefaultMaxRuntimeMinutes' 60)
    $ui.CardAnalysis.Visibility = 'Collapsed'
    $ui.LstTargets.ItemsSource = $null
    $ui.TxtSelectedTarget.Text = 'Ingen målgrupp vald'
    $ui.ChkTested.IsChecked = $false
    $ui.RbAvailable.IsChecked = $true
    $ui.PbProgress.Value = 0
    $ui.TxtProgress.Text = ''
    $ui.DpAvailable.SelectedDate = (Get-Date).Date
    $ui.DpDeadline.SelectedDate = (Get-Date).Date.AddDays(7)
    Set-PwComboTag $ui.CmbContext 'System'
    Set-PwComboTag $ui.CmbRestart 'BasedOnReturnCode'
    Set-PwComboTag $ui.CmbDetection 'MsiProductCode'
}

#endregion

#region Händelser

$ui.RbSccm.Add_Checked({ $state.Collections = $null; Update-PwConnectHelp; Show-PwPage 0 })
$ui.RbIntune.Add_Checked({ $state.Collections = $null; Update-PwConnectHelp; Show-PwPage 0 })
$ui.ChkDryRun.Add_Click({ Show-PwPage $state.Page })

$ui.BtnConnect.Add_Click({
    $p = Get-PwPlatform
    $ui.TxtErrors.Text = ''
    Set-PwBusy $true
    $ui.TxtConnectStatus.Text = 'Ansluter...'
    & $pump
    try {
        if ($p -eq 'SCCM') {
            $c = Connect-PwSccm -SiteCode (Get-PwSetting $Settings 'Sccm.SiteCode') -ProviderMachineName (Get-PwSetting $Settings 'Sccm.ProviderMachineName')
            Set-PwAuditIdentity -SccmSite $c.SiteCode
            $state.Connected.SCCM = [pscustomobject]@{ Account = $c.Account; Roles = $c.Roles; Info = $c }
            $state.Collections = $null
            Write-PwAuditEvent -Action 'SCCM.Connect' -Outcome 'Success' -Platform 'SCCM' -Target ([ordered]@{ site = $c.SiteCode; provider = $c.Provider }) -Details ([ordered]@{ roles = $c.Roles; siteName = $c.SiteName }) | Out-Null
        } else {
            $c = Connect-PwIntune -TenantId (Get-PwSetting $Settings 'Intune.TenantId') -ClientId (Get-PwSetting $Settings 'Intune.ClientId' '') -ApiVersion (Get-PwSetting $Settings 'Intune.GraphApiVersion' 'beta') -UseDeviceCode:$UseDeviceCode
            Set-PwAuditIdentity -CloudUpn $c.Upn -CloudObjectId $c.ObjectId -TenantId $c.TenantId
            $state.Connected.Intune = [pscustomobject]@{ Account = $c.Upn; Roles = $c.Roles; Info = $c }
            Write-PwAuditEvent -Action 'Intune.Connect' -Outcome 'Success' -Platform 'Intune' -Target ([ordered]@{ tenantId = $c.TenantId }) -Details ([ordered]@{ upn = $c.Upn; roles = $c.Roles; scopes = $c.Scopes; canReadApps = $c.CanReadApps; clientId = $c.ClientId }) | Out-Null
            if (-not $c.CanReadApps) { $ui.TxtErrors.Text = 'Varning: ditt konto kunde inte läsa appar i Intune. Du saknar troligen en Intune-roll. Aktivera rollen (PIM) och logga in igen.' }
        }
        Update-PwSideIdentity
    } catch {
        $denied = Test-PwIsAccessDenied $_
        $outcome = $(if ($denied) { 'Denied' } else { 'Failure' })
        try { Write-PwAuditEvent -Action "$p.Connect" -Outcome $outcome -Platform $p -Message $_.Exception.Message | Out-Null } catch { }
        $state.Connected[$p] = $null
        $ui.TxtErrors.Text = "Anslutningen misslyckades: $($_.Exception.Message)"
    } finally {
        Set-PwBusy $false
        Update-PwConnectHelp
    }
})

$ui.BtnBrowse.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = 'Välj installationsfil'
    $dlg.Filter = 'Installationsfiler (*.msi;*.exe;*.ps1)|*.msi;*.exe;*.ps1|Alla filer (*.*)|*.*'
    if ($dlg.ShowDialog($ui.Window)) {
        $ui.TxtSourcePath.Text = $dlg.FileName
        Set-PwBusy $true
        try {
            $info = Get-PwInstallerInfo -Path $dlg.FileName
            Set-PwFromInstaller $info
        } catch {
            $ui.TxtErrors.Text = $_.Exception.Message
            $ui.CardAnalysis.Visibility = 'Collapsed'
        } finally { Set-PwBusy $false }
    }
})

$ui.BtnIcon.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'Bilder (*.png;*.jpg;*.jpeg)|*.png;*.jpg;*.jpeg'
    if ($dlg.ShowDialog($ui.Window)) { $ui.TxtIcon.Text = $dlg.FileName }
})

$ui.BtnScript.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'PowerShell (*.ps1)|*.ps1'
    if ($dlg.ShowDialog($ui.Window)) { $ui.TxtScriptPath.Text = $dlg.FileName }
})

$ui.BtnResetCmd.Add_Click({
    if ($state.Job.Installer) {
        $ui.TxtInstallCmd.Text = $state.Job.Installer.SuggestedInstall
        $ui.TxtUninstallCmd.Text = $state.Job.Installer.SuggestedUninstall
    }
})

$ui.CmbDetection.Add_SelectionChanged({ Update-PwDetectionPanels })
$ui.CmbContext.Add_SelectionChanged({ $state.Job.InstallContext = Get-PwComboTag $ui.CmbContext; $state.Collections = $null })

$ui.RbRequired.Add_Checked({ $ui.PanelDeadline.IsEnabled = $true })
$ui.RbAvailable.Add_Checked({ $ui.PanelDeadline.IsEnabled = $false })

$ui.BtnTargetSearch.Add_Click({ Update-PwTargetList })
$ui.TxtTargetSearch.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { Update-PwTargetList } })

$ui.LstTargets.Add_SelectionChanged({
    $sel = $ui.LstTargets.SelectedItem
    if (-not $sel) { return }
    if ((Get-PwPlatform) -eq 'SCCM') {
        $state.Job.Target.CollectionName = $sel.Name
        $ui.TxtSelectedTarget.Text = "Vald collection: $($sel.Name)"
    } else {
        $state.Job.Target.GroupId = $sel.Id
        $state.Job.Target.GroupName = $sel.Name
        $ui.TxtSelectedTarget.Text = "Vald grupp: $($sel.Name)"
    }
})

$ui.BtnBack.Add_Click({
    if ($state.Busy -or $state.Page -le 0) { return }
    Read-PwPage $state.Page
    Show-PwPage ($state.Page - 1)
})

$ui.BtnClose.Add_Click({ $ui.Window.Close() })

$ui.BtnNew.Add_Click({ Reset-PwWizard; Show-PwPage 1 })

$ui.BtnOpenLog.Add_Click({ Start-Process explorer.exe -ArgumentList ('"{0}"' -f $AuditInfo.LogDirectory) })

$ui.BtnNext.Add_Click({
    if ($state.Busy) { return }
    $page = $state.Page
    Read-PwPage $page
    $errors = @()
    switch ($page) {
        0 {
            $p = Get-PwPlatform
            if (-not $state.Connected[$p]) { $errors = @("Klicka på Anslut för att logga in mot $p först.") }
            elseif ($state.Job.Platform -ne $p) { $state.Job.Platform = $p }
        }
        1 { $errors = Test-PwJob -Job $state.Job -Settings $Settings -Step Source }
        2 { $errors = Test-PwJob -Job $state.Job -Settings $Settings -Step Info }
        3 { $errors = Test-PwJob -Job $state.Job -Settings $Settings -Step Install }
        4 { $errors = Test-PwJob -Job $state.Job -Settings $Settings -Step Detection }
        5 { $errors = Test-PwJob -Job $state.Job -Settings $Settings -Step Target }
        6 { $errors = Test-PwJob -Job $state.Job -Settings $Settings -Step All }
    }
    if (@($errors).Count -gt 0) { $ui.TxtErrors.Text = (@($errors) -join "`n"); return }

    if ($page -lt 6) { Show-PwPage ($page + 1); return }

    # Sida 6: kör jobbet
    $isDry = [bool]($DryRun -or $ui.ChkDryRun.IsChecked)
    if (-not $isDry) {
        $intentText = $(if ($state.Job.Target.Intent -eq 'Required') { 'OBLIGATORISK' } else { 'tillgänglig' })
        $target = $(if ($state.Job.Platform -eq 'SCCM') { $state.Job.Target.CollectionName } else { $state.Job.Target.GroupName })
        $answer = [System.Windows.MessageBox]::Show(
            "Skapa '$($state.Job.Name) $($state.Job.Version)' i $($state.Job.Platform) och skicka ut den som $intentText till '$target'?`n`nÅtgärden utförs med ditt konto och loggas.",
            'Bekräfta utskick', 'YesNo', 'Question')
        if ($answer -ne 'Yes') {
            Write-PwAuditEvent -Action 'Job.Confirm' -Outcome 'Cancelled' -Platform $state.Job.Platform -Target ([ordered]@{ name = $state.Job.Name; version = $state.Job.Version }) -Message 'Användaren avbröt vid bekräftelse' | Out-Null
            return
        }
    }
    Set-PwBusy $true
    $ui.TxtLog.Text = ''
    $progress = {
        param($text, $pct)
        $ui.PbProgress.Value = [Math]::Max(0, [Math]::Min(100, [int]$pct))
        $ui.TxtProgress.Text = $text
        Add-PwLog $text
        & $pump
    }
    try {
        $res = Invoke-PwJob -Job $state.Job -Settings $Settings -Progress $progress -Pump $pump -DryRun:$isDry
        $state.LastResult = $res
        $j = $state.Job
        $intentText = $(if ($j.Target.Intent -eq 'Required') { 'obligatorisk' } else { 'tillgänglig' })
        if ($isDry) {
            $ui.TxtResultTitle.Text = 'Testkörningen är klar'
            $ui.TxtResult.Text = "Ingenting har skapats. Testkörningen loggades med korrelations-ID $($res.CorrelationId).`n`nSteg som skulle ha utförts:`n" + (($res.Steps | ForEach-Object { "• $($_.Text)" }) -join "`n")
        } elseif ($j.Platform -eq 'SCCM') {
            $ui.TxtResultTitle.Text = 'Klart! Appen är upplagd i SCCM'
            $ui.TxtResult.Text = "'$($j.Name) $($j.Version)' har skapats som $($j.SccmObjectType) och skickats ut som $intentText till collection '$($j.Target.CollectionName)'.`n`nPaketkälla: $($res.Objects.ContentPath)`n`nInnehållet distribueras nu till distributionspunkterna. Det kan ta en stund innan datorerna ser appen.`n`nKorrelations-ID: $($res.CorrelationId)`nAllt är loggat med ditt namn ($((Get-PwAuditActor).windowsAccount))."
        } else {
            $ui.TxtResultTitle.Text = 'Klart! Appen är upplagd i Intune'
            $ui.TxtResult.Text = "'$($j.Name) $($j.Version)' har skapats som Win32-app och tilldelats gruppen '$($j.Target.GroupName)' som $intentText.`n`nApp-ID: $($res.Objects.AppId)`n`nDet kan ta upp till en timme innan datorerna hämtar appen.`n`nKorrelations-ID: $($res.CorrelationId)`nAllt är loggat med ditt namn ($((Get-PwAuditActor).cloudUpn))."
        }
        Set-PwBusy $false
        Show-PwPage 7
    } catch {
        Set-PwBusy $false
        $msg = $_.Exception.Message
        Add-PwLog "FEL: $msg"
        $pwResult = $null
        if ($_.Exception.Data.Contains('PwResult')) { $pwResult = $_.Exception.Data['PwResult'] }
        $hint = ''
        if ($pwResult -and $pwResult.AccessDenied) { $hint = "`n`nDu verkar sakna behörighet för det här steget. Kontakta den som tilldelar administratörsroller." }
        if ($state.Job.RollbackOnFailure) { $hint += "`n`nDet som hann skapas har tagits bort automatiskt (se loggen)." }
        $ui.TxtErrors.Text = "Jobbet misslyckades: $msg"
        [System.Windows.MessageBox]::Show("Jobbet misslyckades:`n`n$msg$hint", 'PaketWizard', 'OK', 'Error') | Out-Null
    }
})

$ui.Window.Add_Closing({
    param($s, $e)
    if ($state.Busy) {
        $e.Cancel = $true
        [System.Windows.MessageBox]::Show('Vänta tills jobbet är klart.', 'PaketWizard') | Out-Null
        return
    }
    try { Write-PwAuditEvent -Action 'Session.End' -Outcome 'Info' -Message 'Guiden stängdes' | Out-Null } catch { }
    try { Disconnect-PwIntune } catch { }
})

#endregion

# Startläge
$ui.TxtVersionInfo.Text = "Version $(Get-PwToolVersion)"
$auditText = $AuditInfo.LogDirectory
if ($AuditInfo.UsingFallback) { $auditText += "`n(LOKAL reservlogg, central logg ej nåbar)" }
if (-not $AuditInfo.EventLog) { $auditText += "`n(Händelselogg ej konfigurerad)" }
$ui.TxtSideAudit.Text = $auditText
if (-not (Get-PwSetting $Settings 'Sccm.Enabled' $false)) { $ui.RbSccm.IsEnabled = $false; $ui.RbIntune.IsChecked = $true }
if (-not (Get-PwSetting $Settings 'Intune.Enabled' $false)) { $ui.RbIntune.IsEnabled = $false }
if (-not (Get-PwSetting $Settings 'General.RequireChangeReference' $true)) { $ui.LblChange.Content = 'Ärende-/ändringsnummer' }
if ($DryRun) { $ui.ChkDryRun.IsChecked = $true; $ui.ChkDryRun.IsEnabled = $false }
Reset-PwWizard
Update-PwSideIdentity
Show-PwPage 0
[void]$ui.Window.ShowDialog()
