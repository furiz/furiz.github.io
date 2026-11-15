#Requires -Version 5.1
<#
.SYNOPSIS
    Läser den officiella winget-katalogen (microsoft/winget-pkgs) för att ta reda på senaste
    version av en produkt och hämta exakt samma installationsfil som winget använder på klienterna.

.DESCRIPTION
    Servern behöver inte ha winget installerat. Manifesten hämtas från GitHub och
    installationsfilen laddas ner från leverantörens URL i manifestet. Filens SHA-256 måste
    stämma med manifestet, annars kastas filen. Det är samma kontroll som winget gör på klienten.

    Kräver utgående HTTPS till api.github.com, raw.githubusercontent.com och leverantörernas
    nedladdningsadresser.
#>

Set-StrictMode -Version Latest

$script:Repo   = 'microsoft/winget-pkgs'
$script:Branch = 'master'
$script:Token  = $null

function Set-PwWingetSource {
    <# Konfigurerar källa och (valfri) GitHub-token för högre gräns för API-anrop. #>
    param([string]$Repository = 'microsoft/winget-pkgs', [string]$Branch = 'master', [string]$Token)
    $script:Repo = $Repository
    $script:Branch = $Branch
    $script:Token = $Token
}

function Enable-PwTls12 {
    try {
        $cur = [System.Net.ServicePointManager]::SecurityProtocol
        if (($cur -band [System.Net.SecurityProtocolType]::Tls12) -eq 0) {
            [System.Net.ServicePointManager]::SecurityProtocol = $cur -bor [System.Net.SecurityProtocolType]::Tls12
        }
    } catch { }
}

#region Versioner

function ConvertTo-PwVersionKey {
    <#
    .SYNOPSIS
        Gör om en versionssträng till en sorterbar nyckel. Klarar 1.2.3, 24.004.20220, 131.0.6778.86, 3.0.21 m.fl.
        Segment som inte är numeriska jämförs som text efter de numeriska.
    #>
    param([AllowEmptyString()][string]$Version)
    if (-not $Version) { return '' }
    $parts = $Version -split '[\.\-_\+]'
    $key = foreach ($p in ($parts + @('0','0','0','0','0','0'))[0..5]) {
        if ($p -match '^\d+$') { $p.TrimStart('0').PadLeft(12, '0') }
        else {
            $m = [regex]::Match($p, '^(\d+)(.*)$')
            if ($m.Success) { $m.Groups[1].Value.TrimStart('0').PadLeft(12, '0') + '~' + $m.Groups[2].Value }
            else { '000000000000~' + $p }
        }
    }
    return ($key -join '.')
}

function Compare-PwVersion {
    <# Returnerar -1, 0 eller 1. #>
    param([Parameter(Mandatory)][string]$A, [Parameter(Mandatory)][string]$B)
    $ka = ConvertTo-PwVersionKey $A
    $kb = ConvertTo-PwVersionKey $B
    $c = [string]::CompareOrdinal($ka, $kb)
    if ($c -lt 0) { return -1 }
    if ($c -gt 0) { return 1 }
    return 0
}

function Get-PwVersionTruncated {
    <# Kortar en version till N segment (för detektering när filversionen har färre segment än paketversionen). #>
    param([string]$Version, [int]$Segments = 0)
    if (-not $Version -or $Segments -le 0) { return $Version }
    return ((($Version -split '\.') | Select-Object -First $Segments) -join '.')
}

#endregion

#region GitHub-åtkomst

function Get-PwWingetManifestPath {
    <# Google.Chrome -> manifests/g/Google/Chrome #>
    param([Parameter(Mandatory)][string]$WingetId)
    $first = $WingetId.Substring(0, 1).ToLowerInvariant()
    return ('manifests/{0}/{1}' -f $first, ($WingetId -replace '\.', '/'))
}

function ConvertTo-PwUrlPath {
    param([string]$Path)
    return (($Path -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
}

function Invoke-PwGitHub {
    param([Parameter(Mandatory)][string]$Uri, [switch]$Raw)
    Enable-PwTls12
    $headers = @{ 'User-Agent' = 'PaketWizard-Baseline'; 'Accept' = 'application/vnd.github+json' }
    if ($script:Token -and -not $Raw) { $headers['Authorization'] = "Bearer $script:Token" }
    $old = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try {
        $attempt = 0
        while ($true) {
            try {
                if ($Raw) { return (Invoke-WebRequest -Uri $Uri -Headers $headers -UseBasicParsing -ErrorAction Stop).Content }
                return (Invoke-RestMethod -Uri $Uri -Headers $headers -ErrorAction Stop)
            } catch {
                $attempt++
                $msg = $_.Exception.Message
                if ($msg -match '403|rate limit') { throw "GitHub nekade anropet (troligen gränsen för API-anrop, 60/timme utan token). Ange en GitHub-token via miljövariabeln i Baseline.GitHubTokenEnvVar. Detaljer: $msg" }
                if ($msg -match '404') { throw "Hittades inte i winget-katalogen: $Uri" }
                if ($attempt -ge 3) { throw }
                Start-Sleep -Seconds (3 * $attempt)
            }
        }
    } finally { $ProgressPreference = $old }
}

function Get-PwWingetVersions {
    <# Alla versioner av ett paket i winget-katalogen, nyaste först. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$WingetId)
    $path = ConvertTo-PwUrlPath (Get-PwWingetManifestPath $WingetId)
    $uri = 'https://api.github.com/repos/{0}/contents/{1}?ref={2}' -f $script:Repo, $path, $script:Branch
    $items = Invoke-PwGitHub -Uri $uri
    $versions = @($items | Where-Object { $_.type -eq 'dir' -and $_.name -match '^\d' } | ForEach-Object { $_.name })
    if (-not $versions) { throw "Inga versioner hittades för '$WingetId' i winget-katalogen. Kontrollera WingetId." }
    return @($versions | Sort-Object -Property @{ Expression = { ConvertTo-PwVersionKey $_ } } -Descending)
}

function Get-PwWingetLatestVersion {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$WingetId)
    return (Get-PwWingetVersions -WingetId $WingetId)[0]
}

#endregion

#region Manifest

function ConvertFrom-PwWingetInstallerYaml {
    <#
    .SYNOPSIS
        Minimal tolkning av ett winget installer-manifest (YAML) utan externa beroenden.
        Returnerar en lista med installatörer där rotens standardvärden är ifyllda.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Yaml)

    $unquote = {
        param([string]$v)
        $v = $v.Trim()
        if ($v.Length -ge 2 -and (($v.StartsWith("'") -and $v.EndsWith("'")) -or ($v.StartsWith('"') -and $v.EndsWith('"')))) {
            $v = $v.Substring(1, $v.Length - 2)
        }
        return $v
    }

    $root = [ordered]@{}
    $installers = New-Object System.Collections.Generic.List[object]
    $rootKey = $null          # aktuellt block på rotnivå
    $item = $null             # aktuell installatör
    $itemIndent = -1
    $nestedKey = $null        # aktuellt underblock i installatören (t.ex. InstallerSwitches)
    $rootNestedKey = $null

    foreach ($rawLine in ($Yaml -split "`r?`n")) {
        if ($rawLine -match '^\s*(#.*)?$') { continue }
        $indent = $rawLine.Length - $rawLine.TrimStart(' ').Length
        $line = $rawLine.Trim()

        if ($indent -eq 0 -and $line -match '^([A-Za-z0-9]+):\s*(.*)$') {
            $rootKey = $Matches[1]
            $val = & $unquote $Matches[2]
            if ($val -ne '') { $root[$rootKey] = $val }
            $rootNestedKey = $rootKey
            $item = $null; $nestedKey = $null
            continue
        }

        if ($rootKey -eq 'Installers') {
            if ($line -match '^-\s+([A-Za-z0-9]+):\s*(.*)$' -and ($null -eq $item -or $indent -le $itemIndent - 2)) {
                $item = [ordered]@{}
                $installers.Add($item)
                $itemIndent = $indent + 2
                $nestedKey = $null
                $k = $Matches[1]; $v = & $unquote $Matches[2]
                if ($v -ne '') { $item[$k] = $v } else { $nestedKey = $k }
                continue
            }
            if ($null -ne $item) {
                if ($indent -eq $itemIndent -and $line -match '^([A-Za-z0-9]+):\s*(.*)$') {
                    $k = $Matches[1]; $v = & $unquote $Matches[2]
                    if ($v -ne '') { $item[$k] = $v; $nestedKey = $null } else { $nestedKey = $k }
                    continue
                }
                if (($indent -gt $itemIndent -or ($indent -eq $itemIndent -and $line.StartsWith('- '))) -and $nestedKey -and $line -match '^(?:-\s+)?([A-Za-z0-9]+):\s*(.*)$') {
                    $full = "$nestedKey.$($Matches[1])"
                    if (-not $item.Contains($full)) { $item[$full] = & $unquote $Matches[2] }
                    continue
                }
            }
            continue
        }

        # Underblock på rotnivå, t.ex. InstallerSwitches: / AppsAndFeaturesEntries:
        if ($rootNestedKey -and ($indent -gt 0 -or $line.StartsWith('- ')) -and $line -match '^(?:-\s+)?([A-Za-z0-9]+):\s*(.*)$') {
            $full = "$rootNestedKey.$($Matches[1])"
            if (-not $root.Contains($full)) { $root[$full] = & $unquote $Matches[2] }
        }
    }

    $inheritable = 'InstallerType', 'Scope', 'InstallerLocale', 'ProductCode', 'UpgradeBehavior', 'NestedInstallerType',
                   'InstallerSwitches.Silent', 'InstallerSwitches.SilentWithProgress', 'InstallerSwitches.Custom',
                   'AppsAndFeaturesEntries.DisplayVersion', 'AppsAndFeaturesEntries.ProductCode', 'AppsAndFeaturesEntries.DisplayName'
    $result = foreach ($i in $installers) {
        foreach ($k in $inheritable) { if (-not $i.Contains($k) -and $root.Contains($k)) { $i[$k] = $root[$k] } }
        [pscustomobject]@{
            PackageIdentifier = $root['PackageIdentifier']
            PackageVersion    = $root['PackageVersion']
            Architecture      = $i['Architecture']
            InstallerType     = $(if ($i.Contains('InstallerType')) { $i['InstallerType'] } else { $null })
            NestedInstallerType = $(if ($i.Contains('NestedInstallerType')) { $i['NestedInstallerType'] } else { $null })
            Scope             = $(if ($i.Contains('Scope')) { $i['Scope'] } else { $null })
            InstallerLocale   = $(if ($i.Contains('InstallerLocale')) { $i['InstallerLocale'] } else { $null })
            InstallerUrl      = $(if ($i.Contains('InstallerUrl')) { $i['InstallerUrl'] } else { $null })
            InstallerSha256   = $(if ($i.Contains('InstallerSha256')) { $i['InstallerSha256'] } else { $null })
            ProductCode       = $(if ($i.Contains('ProductCode')) { $i['ProductCode'] } elseif ($i.Contains('AppsAndFeaturesEntries.ProductCode')) { $i['AppsAndFeaturesEntries.ProductCode'] } else { $null })
            DisplayVersion    = $(if ($i.Contains('AppsAndFeaturesEntries.DisplayVersion')) { $i['AppsAndFeaturesEntries.DisplayVersion'] } else { $null })
            SilentSwitch      = $(if ($i.Contains('InstallerSwitches.Silent')) { $i['InstallerSwitches.Silent'] } else { $null })
            CustomSwitch      = $(if ($i.Contains('InstallerSwitches.Custom')) { $i['InstallerSwitches.Custom'] } else { $null })
        }
    }
    return @($result)
}

function Get-PwWingetInstallers {
    <# Hämtar och tolkar installer-manifestet för en viss version. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$WingetId, [Parameter(Mandatory)][string]$Version)
    $path = ConvertTo-PwUrlPath ('{0}/{1}/{2}.installer.yaml' -f (Get-PwWingetManifestPath $WingetId), $Version, $WingetId)
    $uri = 'https://raw.githubusercontent.com/{0}/{1}/{2}' -f $script:Repo, $script:Branch, $path
    $yaml = Invoke-PwGitHub -Uri $uri -Raw
    if ($yaml -is [byte[]]) { $yaml = [System.Text.Encoding]::UTF8.GetString($yaml) }
    return (ConvertFrom-PwWingetInstallerYaml -Yaml $yaml)
}

function Select-PwWingetInstaller {
    <#
    .SYNOPSIS
        Väljer installatör enligt produktens preferenser: arkitektur, typ (i prioritetsordning), scope och språk.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Installers,
        [string]$Architecture = 'x64',
        [string[]]$InstallerTypes = @('msi', 'wix', 'burn', 'exe', 'inno', 'nullsoft'),
        [string]$Scope = 'machine',
        [string[]]$Locales = @()
    )
    $cands = @($Installers | Where-Object {
        ($_.Architecture -eq $Architecture -or $_.Architecture -eq 'neutral') -and
        $_.InstallerUrl -and $_.InstallerSha256 -and
        $_.InstallerType -notin 'zip', 'msix', 'appx', 'portable', 'pwa' -and
        (-not $Scope -or -not $_.Scope -or $_.Scope -eq $Scope)
    })
    $best = $null; $bestScore = [int]::MaxValue
    foreach ($c in $cands) {
        $ti = [array]::IndexOf([string[]]$InstallerTypes, [string]$c.InstallerType)
        if ($ti -lt 0) { continue }
        $li = 50
        if ($Locales -and $c.InstallerLocale) {
            $idx = [array]::IndexOf([string[]]$Locales, [string]$c.InstallerLocale)
            if ($idx -ge 0) { $li = $idx } else { $li = 90 }
        } elseif (-not $c.InstallerLocale) { $li = 40 }
        $scopeScore = 0
        if ($Scope -and -not $c.Scope) { $scopeScore = 1 }   # exakt scope före ospecificerat
        $score = $ti * 1000 + $li * 10 + $scopeScore
        if ($score -lt $bestScore) { $best = $c; $bestScore = $score }
    }
    if (-not $best) {
        $avail = ($Installers | ForEach-Object { "$($_.Architecture)/$($_.InstallerType)/$($_.Scope)/$($_.InstallerLocale)" }) -join ', '
        throw "Ingen installatör matchar kraven (arkitektur $Architecture, typer $($InstallerTypes -join ','), scope $Scope). Tillgängliga: $avail"
    }
    return $best
}

function Save-PwWingetInstaller {
    <#
    .SYNOPSIS
        Laddar ner installationsfilen och kontrollerar SHA-256 mot manifestet.
        Valfritt även att den digitala signaturen är giltig och utfärdad till väntad leverantör.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Installer,
        [Parameter(Mandatory)][string]$Destination,
        [string]$ExpectedSigner
    )
    Enable-PwTls12
    if (-not (Test-Path -LiteralPath $Destination)) { New-Item -ItemType Directory -Path $Destination -Force | Out-Null }
    $u = [uri]$Installer.InstallerUrl
    if ($u.Scheme -ne 'https') { throw "Installationsfilen måste hämtas över HTTPS: $($Installer.InstallerUrl)" }
    $name = [System.IO.Path]::GetFileName($u.AbsolutePath)
    $name = ($name -replace '[^\w\.\-]', '_')
    if (-not [System.IO.Path]::GetExtension($name)) {
        $ext = '.exe'
        if ($Installer.InstallerType -in 'msi', 'wix') { $ext = '.msi' }
        $name = "$name$ext"
    }
    $file = Join-Path $Destination $name
    $old = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try { Invoke-WebRequest -Uri $u.AbsoluteUri -OutFile $file -UseBasicParsing -Headers @{ 'User-Agent' = 'PaketWizard-Baseline' } -ErrorAction Stop }
    finally { $ProgressPreference = $old }

    $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
    if ($hash -ne ([string]$Installer.InstallerSha256).ToUpperInvariant()) {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
        throw "SHA-256 stämmer inte med winget-manifestet för $name (förväntat $($Installer.InstallerSha256), fick $hash). Filen har kastats."
    }

    $sig = $null
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
        $s = Get-AuthenticodeSignature -LiteralPath $file
        $subject = $null
        if ($s.SignerCertificate) { $subject = $s.SignerCertificate.Subject }
        $sig = [ordered]@{ Status = [string]$s.Status; Signer = $subject; Thumbprint = $(if ($s.SignerCertificate) { $s.SignerCertificate.Thumbprint } else { $null }) }
        if ($ExpectedSigner) {
            if ($s.Status -ne 'Valid') {
                Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
                throw "Installationsfilen $name har ingen giltig signatur (status $($s.Status)). Filen har kastats."
            }
            if ($subject -notmatch [regex]::Escape($ExpectedSigner)) {
                Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
                throw "Installationsfilen $name är signerad av '$subject', men katalogen förväntar '$ExpectedSigner'. Filen har kastats."
            }
        }
    }
    return [pscustomobject]@{ Path = $file; FileName = $name; Sha256 = $hash; Url = $u.AbsoluteUri; Signature = $sig }
}

#endregion

function Export-PwWingetIncludeList {
    <#
    .SYNOPSIS
        Skriver en lista med winget-ID:n (en per rad) från katalogen, t.ex. som "included_apps.txt"
        för Winget-AutoUpdate, så att klienterna uppdaterar exakt de produkter som baslinjen underhåller.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][object[]]$Products, [Parameter(Mandatory)][string]$Path)
    $ids = @($Products | Where-Object { $_.Enabled } | ForEach-Object { $_.WingetId } | Sort-Object -Unique)
    [System.IO.File]::WriteAllLines($Path, [string[]]$ids, (New-Object System.Text.UTF8Encoding($false)))
    return $ids
}

Export-ModuleMember -Function Set-PwWingetSource, ConvertTo-PwVersionKey, Compare-PwVersion, Get-PwVersionTruncated, Get-PwWingetManifestPath,
    Get-PwWingetVersions, Get-PwWingetLatestVersion, ConvertFrom-PwWingetInstallerYaml, Get-PwWingetInstallers, Select-PwWingetInstaller,
    Save-PwWingetInstaller, Export-PwWingetIncludeList
