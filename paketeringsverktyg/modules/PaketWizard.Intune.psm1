#Requires -Version 5.1
<#
.SYNOPSIS
    Intune-funktioner (Win32-appar) för PaketWizard via Microsoft Graph.

.DESCRIPTION
    Använder ENBART delegerad autentisering: administratören loggar in med sitt eget
    konto (inklusive MFA och villkorsstyrd åtkomst). Varje Graph-anrop görs med
    administratörens token, så Entra-roller (t.ex. Intune Administrator) och
    Intune RBAC-roller (t.ex. Application Manager) avgör vad som tillåts.
    Det finns ingen klienthemlighet, inget certifikat och inga applikationsbehörigheter.

    Kräver modulen Microsoft.Graph.Authentication och Microsoft Win32 Content Prep Tool
    (IntuneWinAppUtil.exe).
#>

Set-StrictMode -Version Latest

$script:GraphBase   = 'https://graph.microsoft.com'
$script:ApiVersion  = 'beta'
$script:Connected   = $null
$script:Scopes      = @('DeviceManagementApps.ReadWrite.All', 'GroupMember.Read.All', 'User.Read')

function Get-PwGraphUri { param([string]$Path) return ('{0}/{1}/{2}' -f $script:GraphBase, $script:ApiVersion, $Path.TrimStart('/')) }

function Test-PwHttpStatus {
    param($ErrorRecord, [int[]]$Codes)
    $status = $null
    try { $status = [int]$ErrorRecord.Exception.Response.StatusCode } catch { }
    if (-not $status) {
        $m = [regex]::Match([string]$ErrorRecord.Exception.Message, '\b(4\d\d|5\d\d)\b')
        if ($m.Success) { $status = [int]$m.Value }
    }
    return ($Codes -contains $status)
}

function Invoke-PwGraph {
    <# Wrapper med återförsök vid strypning (429/503) och begripliga felmeddelanden vid 401/403. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('GET','POST','PATCH','DELETE','PUT')][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        $Body,
        [hashtable]$Headers
    )
    $uri = $Path
    if (-not $Path.StartsWith('https://')) { $uri = Get-PwGraphUri $Path }
    $params = @{ Method = $Method; Uri = $uri; ErrorAction = 'Stop'; OutputType = 'PSObject' }
    if ($null -ne $Body) {
        $params.Body = ($Body | ConvertTo-Json -Depth 15)
        $params.ContentType = 'application/json'
    }
    if ($Headers) { $params.Headers = $Headers }
    $attempt = 0
    while ($true) {
        try { return (Invoke-MgGraphRequest @params) }
        catch {
            $attempt++
            if ((Test-PwHttpStatus $_ @(429, 502, 503, 504)) -and $attempt -lt 6) {
                Start-Sleep -Seconds ([Math]::Min(60, [Math]::Pow(2, $attempt)))
                continue
            }
            if (Test-PwHttpStatus $_ @(403)) {
                $ex = New-Object System.UnauthorizedAccessException("Åtkomst nekad av Microsoft Graph/Intune ($Method $Path). Ditt konto saknar behörighet för åtgärden. Det krävs t.ex. Entra-rollen 'Intune Administrator' eller en Intune-roll med rättigheten 'Mobile apps: Create/Assign' (t.ex. 'Application Manager'). Detaljer: $($_.Exception.Message)", $_.Exception)
                throw $ex
            }
            if (Test-PwHttpStatus $_ @(401)) {
                throw (New-Object System.UnauthorizedAccessException("Inloggningen har gått ut eller saknar rätt scope. Logga in igen. Detaljer: $($_.Exception.Message)", $_.Exception))
            }
            throw
        }
    }
}

function Connect-PwIntune {
    <#
    .SYNOPSIS
        Interaktiv, delegerad inloggning mot Microsoft Graph med administratörens konto.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$TenantId,
        [string]$ClientId,
        [string]$ApiVersion = 'beta',
        [switch]$UseDeviceCode,
        # Endast för schemalagda baslinjejobb: app-only med certifikat (ingen hemlighet)
        [string]$CertificateThumbprint
    )
    if (-not (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication)) {
        throw "PowerShell-modulen Microsoft.Graph.Authentication saknas. Installera med: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser"
    }
    Import-Module Microsoft.Graph.Authentication -ErrorAction Stop
    $script:ApiVersion = $ApiVersion

    if ($CertificateThumbprint) {
        if (-not $ClientId) { throw 'App-only-inloggning kräver ClientId.' }
        Connect-MgGraph -TenantId $TenantId -ClientId $ClientId -CertificateThumbprint $CertificateThumbprint -ContextScope Process -NoWelcome -ErrorAction Stop | Out-Null
        $ctx = Get-MgContext
        if (-not $ctx -or $ctx.AuthType -ne 'AppOnly') { throw 'App-only-inloggningen misslyckades.' }
        $canRead = $true
        try { Invoke-PwGraph -Method GET -Path ("deviceAppManagement/mobileApps?`$top=1&`$select=id") | Out-Null } catch { $canRead = $false }
        $script:Connected = [pscustomobject]@{
            Upn         = ('app:{0} ({1})' -f $ctx.AppName, $ctx.ClientId)
            DisplayName = $ctx.AppName
            ObjectId    = $null
            TenantId    = $ctx.TenantId
            ClientId    = $ctx.ClientId
            Scopes      = @($ctx.Scopes)
            Roles       = @('Applikationsbehörighet: ' + (@($ctx.Scopes) -join ', '))
            CanReadApps = $canRead
            AppOnly     = $true
        }
        return $script:Connected
    }

    $p = @{ TenantId = $TenantId; Scopes = $script:Scopes; ContextScope = 'Process'; NoWelcome = $true; ErrorAction = 'Stop' }
    if ($ClientId) { $p.ClientId = $ClientId }
    if ($UseDeviceCode) { $p.UseDeviceCode = $true }
    Connect-MgGraph @p | Out-Null

    $ctx = Get-MgContext
    if (-not $ctx -or $ctx.AuthType -ne 'Delegated') { throw 'Inloggningen måste vara delegerad (en riktig administratör). Applikationsinloggning stöds inte av säkerhetsskäl.' }

    $me = Invoke-PwGraph -Method GET -Path ("https://graph.microsoft.com/v1.0/me?`$select=id,userPrincipalName,displayName")

    # Visa vilka Entra-roller som är aktiva (informativt; Intune avgör ändå behörigheten vid varje anrop)
    $roles = @()
    try {
        $r = Invoke-PwGraph -Method GET -Path ("https://graph.microsoft.com/v1.0/me/transitiveMemberOf/microsoft.graph.directoryRole?`$select=displayName")
        $roles = @($r.value | ForEach-Object { $_.displayName })
    } catch { $roles = @('(kunde inte läsa roller)') }

    # Kontrollera läsrätt till appar, vilket är ett tidigt tecken på om användaren har Intune-behörighet alls
    $canRead = $true
    try { Invoke-PwGraph -Method GET -Path ("deviceAppManagement/mobileApps?`$top=1&`$select=id") | Out-Null } catch { $canRead = $false }

    $script:Connected = [pscustomobject]@{
        Upn         = $me.userPrincipalName
        DisplayName = $me.displayName
        ObjectId    = $me.id
        TenantId    = $ctx.TenantId
        ClientId    = $ctx.ClientId
        Scopes      = @($ctx.Scopes)
        Roles       = $roles
        CanReadApps = $canRead
        AppOnly     = $false
    }
    return $script:Connected
}

function Disconnect-PwIntune {
    try { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null } catch { }
    $script:Connected = $null
}

function Find-PwEntraGroup {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Search)
    $s = $Search.Replace("'", "''")
    $path = "groups?`$filter=startswith(displayName,'$s')&`$select=id,displayName,description,groupTypes,membershipRule&`$top=50&`$orderby=displayName&`$count=true"
    $r = Invoke-PwGraph -Method GET -Path ("https://graph.microsoft.com/v1.0/$path") -Headers @{ ConsistencyLevel = 'eventual' }
    return @($r.value | ForEach-Object {
        $dyn = $false
        if ($_.groupTypes) { $dyn = @($_.groupTypes) -contains 'DynamicMembership' }
        [pscustomobject]@{ Id = $_.id; DisplayName = $_.displayName; Description = $_.description; Dynamic = $dyn }
    })
}

function Test-PwIntuneAppExists {
    param([Parameter(Mandatory)][string]$DisplayName)
    $n = $DisplayName.Replace("'", "''")
    $r = Invoke-PwGraph -Method GET -Path ("deviceAppManagement/mobileApps?`$filter=displayName eq '$n'&`$select=id,displayName")
    return (@($r.value).Count -gt 0)
}

function New-PwIntuneWinPackage {
    <#
    .SYNOPSIS
        Skapar en .intunewin-fil med Microsoft Win32 Content Prep Tool.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ToolPath,
        [Parameter(Mandatory)][string]$SourceFolder,
        [Parameter(Mandatory)][string]$SetupFile,
        [Parameter(Mandatory)][string]$OutputFolder
    )
    if (-not (Test-Path -LiteralPath $ToolPath)) {
        throw "IntuneWinAppUtil.exe hittades inte på '$ToolPath'. Ladda ner Microsoft Win32 Content Prep Tool från https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool och ange sökvägen i settings.json."
    }
    if (-not (Test-Path -LiteralPath $OutputFolder)) { New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null }
    $argList = @('-c', ('"{0}"' -f $SourceFolder), '-s', ('"{0}"' -f $SetupFile), '-o', ('"{0}"' -f $OutputFolder), '-q')
    $proc = Start-Process -FilePath $ToolPath -ArgumentList $argList -NoNewWindow -Wait -PassThru
    if ($proc.ExitCode -ne 0) { throw "IntuneWinAppUtil.exe avslutades med felkod $($proc.ExitCode)." }
    $expected = Join-Path $OutputFolder (([System.IO.Path]::GetFileNameWithoutExtension($SetupFile)) + '.intunewin')
    if (-not (Test-Path -LiteralPath $expected)) {
        $found = Get-ChildItem -LiteralPath $OutputFolder -Filter '*.intunewin' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $found) { throw 'Ingen .intunewin-fil skapades.' }
        $expected = $found.FullName
    }
    return $expected
}

function Get-PwIntuneWinMetadata {
    <#
    .SYNOPSIS
        Läser Detection.xml ur en .intunewin-fil och packar ut den krypterade innehållsfilen.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$ExtractFolder)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $detEntry = $zip.Entries | Where-Object { $_.FullName -like '*Metadata/Detection.xml' } | Select-Object -First 1
        if (-not $detEntry) { throw 'Detection.xml saknas i .intunewin-filen.' }
        $reader = New-Object System.IO.StreamReader($detEntry.Open())
        try { [xml]$xml = $reader.ReadToEnd() } finally { $reader.Dispose() }
        $ai = $xml.ApplicationInfo
        $contentEntry = $zip.Entries | Where-Object { $_.FullName -like ('*Contents/' + $ai.FileName) } | Select-Object -First 1
        if (-not $contentEntry) { throw 'Krypterat innehåll saknas i .intunewin-filen.' }
        if (-not (Test-Path -LiteralPath $ExtractFolder)) { New-Item -ItemType Directory -Path $ExtractFolder -Force | Out-Null }
        $encPath = Join-Path $ExtractFolder $ai.FileName
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($contentEntry, $encPath, $true)
    } finally { $zip.Dispose() }

    $msi = $null
    $msiNode = $ai.SelectSingleNode('MsiInfo')
    if ($msiNode) {
        $get = { param($n) $x = $msiNode.SelectSingleNode($n); if ($x) { $x.InnerText } else { $null } }
        $msi = [pscustomobject]@{
            ProductCode      = (& $get 'MsiProductCode')
            ProductVersion   = (& $get 'MsiProductVersion')
            UpgradeCode      = (& $get 'MsiUpgradeCode')
            ExecutionContext = (& $get 'MsiExecutionContext')
            RequiresReboot   = ((& $get 'MsiRequiresReboot') -eq 'true')
            Publisher        = (& $get 'MsiPublisher')
        }
    }
    return [pscustomobject]@{
        Name                    = $ai.Name
        FileName                = $ai.FileName
        SetupFile               = $ai.SetupFile
        UnencryptedContentSize  = [long]$ai.UnencryptedContentSize
        EncryptedFilePath       = $encPath
        EncryptedSize           = (Get-Item -LiteralPath $encPath).Length
        EncryptionInfo          = [ordered]@{
            encryptionKey        = $ai.EncryptionInfo.EncryptionKey
            macKey               = $ai.EncryptionInfo.MacKey
            initializationVector = $ai.EncryptionInfo.InitializationVector
            mac                  = $ai.EncryptionInfo.Mac
            profileIdentifier    = 'ProfileVersion1'
            fileDigest           = $ai.EncryptionInfo.FileDigest
            fileDigestAlgorithm  = $ai.EncryptionInfo.FileDigestAlgorithm
        }
        Msi                     = $msi
    }
}

function ConvertTo-PwIntuneDetectionRule {
    param([Parameter(Mandatory)][hashtable]$Detection)
    $is32on64 = $false
    if ($Detection.ContainsKey('Is64Bit')) { $is32on64 = -not [bool]$Detection.Is64Bit }
    switch ($Detection.Type) {
        'MsiProductCode' {
            return [ordered]@{
                '@odata.type'          = '#microsoft.graph.win32LobAppProductCodeRule'
                ruleType               = 'detection'
                productCode            = $Detection.ProductCode
                productVersionOperator = 'notConfigured'
                productVersion         = $null
            }
        }
        'File' {
            $op = 'exists'; $cmpOp = 'notConfigured'; $val = $null
            if ($Detection.Version) { $op = 'version'; $cmpOp = 'greaterThanOrEqual'; $val = $Detection.Version }
            return [ordered]@{
                '@odata.type'         = '#microsoft.graph.win32LobAppFileSystemRule'
                ruleType              = 'detection'
                path                  = $Detection.Path
                fileOrFolderName      = $Detection.FileOrFolder
                check32BitOn64System  = $is32on64
                operationType         = $op
                operator              = $cmpOp
                comparisonValue       = $val
            }
        }
        'Registry' {
            $op = 'exists'; $cmpOp = 'notConfigured'; $val = $null
            if ($Detection.Version) { $op = 'version'; $cmpOp = 'greaterThanOrEqual'; $val = $Detection.Version }
            elseif ($Detection.ValueData) { $op = 'string'; $cmpOp = 'equal'; $val = $Detection.ValueData }
            return [ordered]@{
                '@odata.type'         = '#microsoft.graph.win32LobAppRegistryRule'
                ruleType              = 'detection'
                keyPath               = ($Detection.KeyPath -replace '^HKLM:?\\', 'HKEY_LOCAL_MACHINE\')
                valueName             = $Detection.ValueName
                check32BitOn64System  = $is32on64
                operationType         = $op
                operator              = $cmpOp
                comparisonValue       = $val
            }
        }
        'Script' {
            $content = [System.IO.File]::ReadAllText($Detection.ScriptPath)
            return [ordered]@{
                '@odata.type'          = '#microsoft.graph.win32LobAppPowerShellScriptRule'
                ruleType               = 'detection'
                displayName            = $null
                enforceSignatureCheck  = $false
                runAs32Bit             = $false
                runAsAccount           = $null
                scriptContent          = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($content))
                operationType          = 'notConfigured'
                operator               = 'notConfigured'
                comparisonValue        = $null
            }
        }
    }
    throw "Okänd detekteringstyp: $($Detection.Type)"
}

function New-PwIntuneAppBody {
    <# Bygger JSON-kroppen för win32LobApp. Separat funktion för att kunna testas. #>
    param([Parameter(Mandatory)][hashtable]$Job, [Parameter(Mandatory)]$Metadata, [Parameter(Mandatory)][string]$Notes)
    $restart = switch ($Job.RestartBehavior) {
        'Suppress' { 'suppress' }
        'Force'    { 'force' }
        'App'      { 'allow' }
        default    { 'basedOnReturnCode' }
    }
    $runAs = 'system'
    if ($Job.InstallContext -eq 'User') { $runAs = 'user' }
    $body = [ordered]@{
        '@odata.type'                   = '#microsoft.graph.win32LobApp'
        displayName                     = $Job.Name
        description                     = $(if ($Job.Description) { $Job.Description } else { $Job.Name })
        publisher                       = $Job.Publisher
        displayVersion                  = $Job.Version
        owner                           = $Job.Owner
        notes                           = $Notes
        developer                       = ''
        isFeatured                      = $false
        fileName                        = $Metadata.FileName
        setupFilePath                   = $Metadata.SetupFile
        installCommandLine              = $Job.InstallCommand
        uninstallCommandLine            = $Job.UninstallCommand
        applicableArchitectures         = 'x64,arm64'
        minimumSupportedOperatingSystem = [ordered]@{ v10_1607 = $true }
        installExperience               = [ordered]@{
            '@odata.type'          = '#microsoft.graph.win32LobAppInstallExperience'
            runAsAccount           = $runAs
            deviceRestartBehavior  = $restart
            maxRunTimeInMinutes    = [int]$Job.MaxRuntimeMinutes
        }
        returnCodes                     = @(
            [ordered]@{ returnCode = 0;    type = 'success' }
            [ordered]@{ returnCode = 1707; type = 'success' }
            [ordered]@{ returnCode = 3010; type = 'softReboot' }
            [ordered]@{ returnCode = 1641; type = 'hardReboot' }
            [ordered]@{ returnCode = 1618; type = 'retry' }
        )
        rules                           = @( (ConvertTo-PwIntuneDetectionRule -Detection $Job.Detection) )
    }
    if ($Metadata.Msi -and $Metadata.Msi.ProductCode) {
        $pkgType = switch ($Metadata.Msi.ExecutionContext) { 'User' { 'perUser' } 'Any' { 'dualPurpose' } default { 'perMachine' } }
        $body.msiInformation = [ordered]@{
            productCode    = $Metadata.Msi.ProductCode
            productVersion = $Metadata.Msi.ProductVersion
            upgradeCode    = $Metadata.Msi.UpgradeCode
            requiresReboot = [bool]$Metadata.Msi.RequiresReboot
            packageType    = $pkgType
            productName    = $Job.Name
            publisher      = $Job.Publisher
        }
    }
    if ($Job.IconPath -and (Test-Path -LiteralPath $Job.IconPath)) {
        $mime = 'image/png'
        if ($Job.IconPath -match '\.jpe?g$') { $mime = 'image/jpeg' }
        $body.largeIcon = [ordered]@{
            '@odata.type' = '#microsoft.graph.mimeContent'
            type  = $mime
            value = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Job.IconPath))
        }
    }
    return $body
}

function Wait-PwContentFileState {
    param([Parameter(Mandatory)][string]$FilePath, [Parameter(Mandatory)][string]$Success, [int]$TimeoutSeconds = 600, [scriptblock]$Pump)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $f = Invoke-PwGraph -Method GET -Path $FilePath
        if ($f.uploadState -eq $Success) { return $f }
        if ($f.uploadState -match 'Failed|TimedOut') { throw "Intune rapporterade fel för innehållsfilen: $($f.uploadState)" }
        if ($Pump) { & $Pump }
        Start-Sleep -Seconds 3
    }
    throw "Tidsgräns: innehållsfilen nådde aldrig läget '$Success'."
}

function Send-PwAzureBlob {
    <# Laddar upp krypterad fil till Azure Storage i block, med förnyad SAS vid behov. #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string]$SasUri,
        [Parameter(Mandatory)][string]$GraphFilePath,
        [scriptblock]$Progress
    )
    $chunkSize = 6MB
    $fs = [System.IO.File]::OpenRead($FilePath)
    $blockIds = New-Object System.Collections.Generic.List[string]
    $renewAt = (Get-Date).AddMinutes(7)
    try {
        $total = [Math]::Ceiling($fs.Length / $chunkSize)
        $buffer = New-Object byte[] $chunkSize
        for ($i = 0; $i -lt $total; $i++) {
            if ((Get-Date) -gt $renewAt) {
                Invoke-PwGraph -Method POST -Path "$GraphFilePath/renewUpload" -Body @{} | Out-Null
                $f = Wait-PwContentFileState -FilePath $GraphFilePath -Success 'azureStorageUriRenewalSuccess'
                $SasUri = $f.azureStorageUri
                $renewAt = (Get-Date).AddMinutes(7)
            }
            $read = $fs.Read($buffer, 0, $chunkSize)
            $chunk = $buffer
            if ($read -lt $chunkSize) { $chunk = New-Object byte[] $read; [Array]::Copy($buffer, $chunk, $read) }
            $id = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes(('block-{0:D6}' -f $i)))
            $blockIds.Add($id)
            $uri = '{0}&comp=block&blockid={1}' -f $SasUri, [uri]::EscapeDataString($id)
            $tries = 0
            while ($true) {
                try {
                    Invoke-WebRequest -Method Put -Uri $uri -Body $chunk -Headers @{ 'x-ms-blob-type' = 'BlockBlob' } -ContentType 'application/octet-stream' -UseBasicParsing -ErrorAction Stop | Out-Null
                    break
                } catch {
                    $tries++
                    if ($tries -ge 4) { throw "Uppladdning av block $i misslyckades: $($_.Exception.Message -replace '(?i)sig=[^&\s]+','sig=[REDACTED]')" }
                    Start-Sleep -Seconds (2 * $tries)
                }
            }
            if ($Progress) { & $Progress ([int](($i + 1) * 100 / $total)) }
        }
    } finally { $fs.Dispose() }
    $xml = '<?xml version="1.0" encoding="utf-8"?><BlockList>' + (($blockIds | ForEach-Object { "<Latest>$_</Latest>" }) -join '') + '</BlockList>'
    Invoke-WebRequest -Method Put -Uri ('{0}&comp=blocklist' -f $SasUri) -Body $xml -ContentType 'application/xml' -UseBasicParsing -ErrorAction Stop | Out-Null
}

function New-PwIntuneWin32App {
    <#
    .SYNOPSIS
        Skapar Win32-appen i Intune, laddar upp innehållet och committar det.
        Returnerar app-ID. Anropar $OnCreated direkt när appobjektet finns, så att det kan återställas vid fel.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Job,
        [Parameter(Mandatory)]$Metadata,
        [Parameter(Mandatory)][string]$Notes,
        [scriptblock]$OnCreated,
        [scriptblock]$Progress,
        [scriptblock]$Pump
    )
    $body = New-PwIntuneAppBody -Job $Job -Metadata $Metadata -Notes $Notes
    $app = Invoke-PwGraph -Method POST -Path 'deviceAppManagement/mobileApps' -Body $body
    $appId = $app.id
    if ($OnCreated) { & $OnCreated $appId }

    $appPath = "deviceAppManagement/mobileApps/$appId/microsoft.graph.win32LobApp"
    if ($Progress) { & $Progress 'Skapar innehållsversion...' 0 }
    $cv = Invoke-PwGraph -Method POST -Path "$appPath/contentVersions" -Body @{}
    $cvId = $cv.id

    $fileBody = [ordered]@{
        '@odata.type' = '#microsoft.graph.mobileAppContentFile'
        name          = $Metadata.FileName
        size          = [long]$Metadata.UnencryptedContentSize
        sizeEncrypted = [long]$Metadata.EncryptedSize
        manifest      = $null
        isDependency  = $false
    }
    $file = Invoke-PwGraph -Method POST -Path "$appPath/contentVersions/$cvId/files" -Body $fileBody
    $filePath = "$appPath/contentVersions/$cvId/files/$($file.id)"

    $f = Wait-PwContentFileState -FilePath $filePath -Success 'azureStorageUriRequestSuccess' -Pump $Pump
    if ($Progress) { & $Progress 'Laddar upp innehåll...' 0 }
    $uploadProgress = { param($pct) if ($Progress) { & $Progress 'Laddar upp innehåll...' $pct }; if ($Pump) { & $Pump } }.GetNewClosure()
    Send-PwAzureBlob -FilePath $Metadata.EncryptedFilePath -SasUri $f.azureStorageUri -GraphFilePath $filePath -Progress $uploadProgress

    if ($Progress) { & $Progress 'Bekräftar uppladdning (commit)...' 100 }
    Invoke-PwGraph -Method POST -Path "$filePath/commit" -Body @{ fileEncryptionInfo = $Metadata.EncryptionInfo } | Out-Null
    Wait-PwContentFileState -FilePath $filePath -Success 'commitFileSuccess' -Pump $Pump | Out-Null

    Invoke-PwGraph -Method PATCH -Path "deviceAppManagement/mobileApps/$appId" -Body ([ordered]@{
        '@odata.type'           = '#microsoft.graph.win32LobApp'
        committedContentVersion = $cvId
    }) | Out-Null

    return [pscustomobject]@{ AppId = $appId; ContentVersion = $cvId; FileName = $Metadata.FileName }
}

function Set-PwIntuneAssignment {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$AppId, [Parameter(Mandatory)][hashtable]$Job)
    $intent = 'available'
    if ($Job.Target.Intent -eq 'Required') { $intent = 'required' }
    $settings = [ordered]@{
        '@odata.type'                = '#microsoft.graph.win32LobAppAssignmentSettings'
        notifications                = 'showAll'
        deliveryOptimizationPriority = 'notConfigured'
        restartSettings              = $null
        installTimeSettings          = $null
    }
    if ($Job.Target.AvailableTime -or $Job.Target.DeadlineTime) {
        $its = [ordered]@{ useLocalTime = $true; startDateTime = $null; deadlineDateTime = $null }
        if ($Job.Target.AvailableTime) { $its.startDateTime = ([datetime]$Job.Target.AvailableTime).ToString('yyyy-MM-ddTHH:mm:ss') }
        if ($intent -eq 'required' -and $Job.Target.DeadlineTime) { $its.deadlineDateTime = ([datetime]$Job.Target.DeadlineTime).ToString('yyyy-MM-ddTHH:mm:ss') }
        $settings.installTimeSettings = $its
    }
    $body = @{
        mobileAppAssignments = @(
            [ordered]@{
                '@odata.type' = '#microsoft.graph.mobileAppAssignment'
                intent        = $intent
                target        = [ordered]@{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = $Job.Target.GroupId }
                settings      = $settings
            }
        )
    }
    Invoke-PwGraph -Method POST -Path "deviceAppManagement/mobileApps/$AppId/assign" -Body $body | Out-Null
    return [pscustomobject]@{ AppId = $AppId; GroupId = $Job.Target.GroupId; GroupName = $Job.Target.GroupName; Intent = $intent }
}

function Remove-PwIntuneApp {
    param([Parameter(Mandatory)][string]$AppId)
    Invoke-PwGraph -Method DELETE -Path "deviceAppManagement/mobileApps/$AppId" | Out-Null
}

#region Livscykel för baslinjeappar

function Get-PwPropValue {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name)) { return $Object[$Name] } else { return $null } }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function Get-PwIntuneAppVersions {
    <#
    .SYNOPSIS
        Hittar alla versioner av en baslinjeapp (Win32) via namnkonventionen "<Prefix> <version>".
        Returnerar nyaste först.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$NamePrefix)
    $rx = '^' + [regex]::Escape($NamePrefix) + ' (\d[\w\.\-]*)$'
    $uri = "deviceAppManagement/mobileApps?`$filter=isof('microsoft.graph.win32LobApp')&`$select=id,displayName,displayVersion,notes,createdDateTime"
    $all = New-Object System.Collections.Generic.List[object]
    while ($uri) {
        $r = Invoke-PwGraph -Method GET -Path $uri
        foreach ($a in @($r.value)) { $all.Add($a) }
        $uri = Get-PwPropValue $r '@odata.nextLink'
    }
    $list = foreach ($a in $all) {
        $m = [regex]::Match([string]$a.displayName, $rx)
        if (-not $m.Success) { continue }
        [pscustomobject]@{ Name = $a.displayName; Version = $m.Groups[1].Value; Id = $a.id; Created = $a.createdDateTime }
    }
    return @($list | Sort-Object -Property @{ Expression = { ConvertTo-PwVersionKey $_.Version } } -Descending)
}

function Get-PwIntuneAssignments {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$AppId)
    $r = Invoke-PwGraph -Method GET -Path "deviceAppManagement/mobileApps/$AppId/assignments"
    return @(@($r.value) | ForEach-Object {
        $t = $_.target
        [pscustomobject]@{
            Intent     = $_.intent
            TargetType = (Get-PwPropValue $t '@odata.type')
            GroupId    = (Get-PwPropValue $t 'groupId')
            FilterId   = (Get-PwPropValue $t 'deviceAndAppManagementAssignmentFilterId')
            FilterType = (Get-PwPropValue $t 'deviceAndAppManagementAssignmentFilterType')
        }
    })
}

function Set-PwIntuneAssignments {
    <#
    .SYNOPSIS
        Ersätter en apps tilldelningar. Används för att flytta tilldelningar från föregående version
        (inklusive exkluderingar och filter). Tom lista tar bort alla tilldelningar.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AppId,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Assignments,
        [int]$RequiredDeadlineDays = 3
    )
    $now = Get-Date
    $list = foreach ($a in $Assignments) {
        $target = [ordered]@{ '@odata.type' = $a.TargetType }
        if ($a.GroupId) { $target.groupId = $a.GroupId }
        if ($a.FilterId) {
            $target.deviceAndAppManagementAssignmentFilterId = $a.FilterId
            $target.deviceAndAppManagementAssignmentFilterType = $a.FilterType
        }
        $settings = $null
        if ($a.TargetType -ne '#microsoft.graph.exclusionGroupAssignmentTarget') {
            $its = $null
            if ($a.Intent -eq 'required') {
                $its = [ordered]@{ useLocalTime = $true; startDateTime = $now.ToString('yyyy-MM-ddTHH:mm:ss'); deadlineDateTime = $now.AddDays($RequiredDeadlineDays).ToString('yyyy-MM-ddTHH:mm:ss') }
            }
            $settings = [ordered]@{
                '@odata.type'                = '#microsoft.graph.win32LobAppAssignmentSettings'
                notifications                = 'showReboot'
                deliveryOptimizationPriority = 'notConfigured'
                restartSettings              = $null
                installTimeSettings          = $its
            }
        }
        [ordered]@{ '@odata.type' = '#microsoft.graph.mobileAppAssignment'; intent = $a.Intent; target = $target; settings = $settings }
    }
    Invoke-PwGraph -Method POST -Path "deviceAppManagement/mobileApps/$AppId/assign" -Body @{ mobileAppAssignments = @($list) } | Out-Null
}

function Set-PwIntuneSupersedence {
    <# Låter appen ersätta (uppgradera) en äldre version. Tom OldAppId tar bort alla relationer. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$AppId, [string]$OldAppId)
    $rel = @()
    if ($OldAppId) {
        $rel = @([ordered]@{ '@odata.type' = '#microsoft.graph.mobileAppSupersedence'; targetId = $OldAppId; supersedenceType = 'update' })
    }
    Invoke-PwGraph -Method POST -Path "deviceAppManagement/mobileApps/$AppId/updateRelationships" -Body @{ relationships = $rel } | Out-Null
}

#endregion

Export-ModuleMember -Function Get-PwIntuneAppVersions, Get-PwIntuneAssignments, Set-PwIntuneAssignments, Set-PwIntuneSupersedence,
    Connect-PwIntune, Disconnect-PwIntune, Invoke-PwGraph, Find-PwEntraGroup, Test-PwIntuneAppExists,
    New-PwIntuneWinPackage, Get-PwIntuneWinMetadata, ConvertTo-PwIntuneDetectionRule, New-PwIntuneAppBody, New-PwIntuneWin32App,
    Set-PwIntuneAssignment, Remove-PwIntuneApp
