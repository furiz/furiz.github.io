# PaketWizard: paketering för SCCM och Intune

PaketWizard är en guide (Windows-program) som låter IT-personal utan djupa förkunskaper lägga upp appar för utskick till organisationens Windows 11-datorer:

- **SCCM / Configuration Manager:** skapar *Application* (med distributionstyp och detektering) eller *Package/Program*, kopierar källfilerna till paketkällan, distribuerar innehållet till distributionspunkter och skickar ut appen till en *collection*.
- **Microsoft Intune:** paketerar till `.intunewin`, skapar en *Win32-app* med detekteringsregel, laddar upp innehållet och tilldelar appen till en *Entra ID-grupp*.

Verktyget är **bara ett gränssnitt**. Allt körs med den inloggade administratörens egna behörigheter. Den som inte får skapa appar i SCCM eller Intune kan inte heller göra det via PaketWizard.

Dessutom finns en **baslinjemodul för tredjepartsprodukter** (Chrome, Adobe Reader, Firefox m.fl.) som lyfter SCCM- och Intune-apparna i takt med att winget uppdaterar klienterna. Se [docs/Baslinje.md](docs/Baslinje.md).

Alla åtgärder **loggas** med vem, vad, när, var och resultat i en manipuleringsskyddad revisionslogg som är byggd för att stödja kraven i NIS2 (se [docs/NIS2.md](docs/NIS2.md)).

---

## Så fungerar guiden

| Steg | Vad användaren gör | Vad verktyget gör automatiskt |
|---|---|---|
| 1. Start | Väljer SCCM eller Intune och klickar **Anslut** | Ansluter med användarens Windows-konto (SCCM) eller interaktiv inloggning med MFA (Intune). Visar användarens roller. |
| 2. Installationsfil | Bläddrar fram `.msi`, `.exe`, `.ps1` eller PSADT | Läser namn, version, tillverkare och produktkod, känner igen installationsramverket (Inno, NSIS, WiX, InstallShield …), kontrollerar digital signatur och räknar SHA-256 |
| 3. Appinformation | Kontrollerar namn/version, anger **ärendenummer** och ansvarig | Förifyller fälten från filen |
| 4. Installation | Kontrollerar kommandona | Föreslår tysta installations- och avinstallationskommandon, med en bedömning av hur säkert förslaget är |
| 5. Detektering | Väljer hur appen känns igen | Förifyller MSI-produktkod eller ett förslag på fil/register |
| 6. Målgrupp | Söker och väljer collection/grupp, Tillgänglig/Obligatorisk, tider | Spärrar breda collections som *All Systems* |
| 7. Granska | Läser sammanfattningen och bekräftar att paketet är testat | Kör jobbet, visar förlopp och återställer automatiskt om något steg misslyckas |

Till höger i fönstret finns en hjälptext för varje steg som förklarar begreppen på vanlig svenska.

**Testkörning** (kryssruta eller `-DryRun`) visar och loggar vad som skulle hända utan att något skapas. Det passar bra för utbildning.

---

## Krav

| | SCCM-modulen | Intune-modulen |
|---|---|---|
| OS | Windows 10/11 eller Windows Server (admin-klient eller hoppserver) | Samma |
| PowerShell | **Windows PowerShell 5.1** (rekommenderas för ConfigurationManager-modulen) | 5.1 eller 7.x |
| Programvara | Configuration Manager-konsolen installerad | Modulen `Microsoft.Graph.Authentication` och [Microsoft Win32 Content Prep Tool](https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool) (`IntuneWinAppUtil.exe`) |
| Behörighet | En SCCM-säkerhetsroll som får skapa och distribuera appar till aktuella collections, samt skrivrätt på paketkällan | Entra-rollen *Intune Administrator* **eller** en Intune RBAC-roll med *Mobile apps: Create, Assign* (t.ex. *Application Manager*) |
| Nätverk | SMS Provider, paketkällans filserver | `graph.microsoft.com`, `login.microsoftonline.com`, `*.blob.core.windows.net` |

Gemensamt: skrivrätt till revisionsloggens katalog. Källan i Windows händelselogg registreras en gång per dator (se nedan).

---

## Installation

1. Kopiera mappen `paketeringsverktyg` till admin-klienten eller hoppservern, t.ex. `C:\Program Files\PaketWizard`. Låt bara administratörer ha skrivrätt till mappen, så att ingen kan ändra skripten.
2. Kopiera `config\settings.example.json` till `config\settings.json` och anpassa den (se nästa avsnitt).
3. Registrera händelseloggkällan (en gång, som lokal administratör):
   ```powershell
   .\tools\Install-PaketWizardEventSource.ps1
   ```
4. Intune: installera Graph-modulen och Content Prep Tool:
   ```powershell
   Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
   ```
5. Skapa en genväg för användarna:
   ```
   powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "C:\Program Files\PaketWizard\Start-PaketWizard.ps1"
   ```
   Om administratörerna har separata adminkonton startar man genvägen med *Kör som annan användare*.

> **Kodsignering:** i miljöer med `AllSigned` ska skripten signeras med organisationens kodsigneringscertifikat, och `-ExecutionPolicy Bypass` tas bort ur genvägen.

### Rekommenderad appregistrering för Intune

Utan `ClientId` används Microsofts allmänna app *Microsoft Graph Command Line Tools*. För bättre kontroll bör en egen registrering skapas:

1. Entra ID → *App registrations* → *New registration*: "PaketWizard", *Accounts in this organizational directory only*.
2. *Authentication* → *Add a platform* → *Mobile and desktop applications* → redirect URI `http://localhost`. Sätt *Allow public client flows* = **Yes**.
3. *API permissions* → Microsoft Graph → **Delegated**: `DeviceManagementApps.ReadWrite.All`, `GroupMember.Read.All`, `User.Read` → *Grant admin consent*.
   **Inga applikationsbehörigheter och ingen klienthemlighet.**
4. *Enterprise applications* → PaketWizard → *Properties* → *Assignment required* = **Yes**, och tilldela bara gruppen med paketerare.
5. (Rekommenderat) Villkorsstyrd åtkomst: kräv MFA och kompatibel/hanterad enhet (PAW) för appen.
6. Ange `TenantId` och `ClientId` i `settings.json`.

Delegerade behörigheter innebär att appen aldrig kan göra mer än den inloggade användaren. Intune kontrollerar användarens roll vid varje anrop.

---

## Konfiguration (`config/settings.json`)

| Inställning | Beskrivning |
|---|---|
| `General.RequireChangeReference` | Kräver ärende-/ändringsnummer (rekommenderas `true`) |
| `General.RequireTestConfirmation` | Användaren måste bekräfta att paketet är testat |
| `General.RollbackOnFailure` | Tar bort det som hunnit skapas om ett steg misslyckas |
| `Sccm.SiteCode`, `Sccm.ProviderMachineName` | Platskod och SMS Provider |
| `Sccm.ContentRoot` | UNC-rot för paketkällor. Appar läggs som `<rot>\<Tillverkare>\<Namn>\<Version>` |
| `Sccm.DistributionPointGroups` | DP-grupper som innehållet distribueras till |
| `Sccm.BlockedCollections` | Collections som aldrig får användas (skydd mot massutskick) |
| `Sccm.AllowedCollectionPrefixes` | Om satt får bara collections med dessa prefix användas, t.ex. `["APP - ", "PILOT - "]` |
| `Intune.TenantId`, `Intune.ClientId` | Tenant och (valfri) egen appregistrering |
| `Intune.GraphApiVersion` | `beta` (standard) eller `v1.0` |
| `Intune.IntuneWinAppUtilPath` | Sökväg till `IntuneWinAppUtil.exe` |
| `Audit.LogPath` | **Central** loggkatalog (UNC) |
| `Audit.RequireCentralLog` | `true` = verktyget startar inte om den centrala loggen inte går att nå (fail-closed) |
| `Audit.FallbackLogPath` | Lokal reserv, används bara om `RequireCentralLog` är `false` |
| `Audit.EventLog` | Skriv även till Windows händelselogg (för WEF/SIEM) |
| `Audit.Syslog` | Skicka direkt till SIEM via syslog RFC 5424 över TCP/TLS |

---

## Kommandoradsläge

Jobb kan också köras utan gränssnitt, med samma validering och loggning:

```powershell
.\Start-PaketWizard.ps1 -JobFile .\examples\7zip-sccm.json -DryRun   # testkörning
.\Start-PaketWizard.ps1 -JobFile .\examples\7zip-sccm.json
.\Start-PaketWizard.ps1 -JobFile .\examples\notepadpp-intune.json -UseDeviceCode
```

Se `examples\` för jobbformatet.

---

## Baslinje för tredjepartsprodukter

```powershell
.\Start-PwBaselineUpdate.ps1                 # rapport: nuvarande baslinje mot senaste winget-version
.\Start-PwBaselineUpdate.ps1 -Select         # välj vilka som ska lyftas (dina behörigheter)
.\Start-PwBaselineUpdate.ps1 -Apply -DryRun  # visa vad som skulle göras
.\tools\Register-PwBaselineTask.ps1 -Account 'CONTOSO\gmsa-pwbaseline$'   # daglig körning
```

Modulen hämtar exakt samma installationsfil som winget (kontrollerad med SHA-256 och signatur), skapar en ny version med detektering *version ≥ baslinjen*, låter den ersätta (supersede) föregående version, flyttar över utskicken och rensar gamla versioner. Konfiguration i `config/thirdparty-catalog.json` (mall: `thirdparty-catalog.example.json`) och avsnittet `Baseline` i `settings.json`. Fullständig beskrivning: [docs/Baslinje.md](docs/Baslinje.md).

## Revisionslogg

Varje händelse skrivs till tre ställen:

1. **JSONL-fil** i `Audit.LogPath`, en fil per dator och månad (`audit-<DATOR>-<ÅÅÅÅMM>.jsonl`). Varje rad innehåller en SHA-256-hash av föregående rad plus det egna innehållet (hashkedja). Om en rad ändras, tas bort eller läggs till i efterhand bryts kedjan.
2. **Windows händelselogg** (Application, källa *PaketWizard*) med händelse-ID per åtgärdstyp, så att Windows Event Forwarding eller en SIEM-agent kan samla in händelserna direkt.
3. **Syslog till SIEM** (valfritt): RFC 5424 med strukturerade fält, över TLS.

Exempel på en händelse (förkortad):

```json
{
  "schema": "paketwizard.audit/1",
  "timestampUtc": "2026-11-16T09:12:44.512Z",
  "eventId": "4f0c…",
  "sessionId": "9a1e…",
  "correlationId": "c2d7…",
  "action": "SCCM.Application.Deploy",
  "outcome": "Success",
  "platform": "SCCM",
  "via": "PaketWizard 1.0.0",
  "actor": {
    "windowsAccount": "CONTOSO\\adm-anna",
    "windowsSid": "S-1-5-21-…",
    "host": "ADMIN01", "hostIPv4": ["10.1.2.3"],
    "cloudUpn": null, "sccmSite": "PS1"
  },
  "target": { "application": "7-Zip", "collection": "PILOT - Windows 11 klienter", "intent": "Available" },
  "prevHash": "9b2f…"
}
```

Åtgärder som loggas: start/stopp av sessionen, inloggning (lyckad, misslyckad, nekad), jobbstart med fullständig sammanfattning (inklusive installationsfilens SHA-256 och signatur), varje skapat objekt, uppladdning, distribution, utskick/tilldelning, avbrutna bekräftelser, fel, nekad åtkomst och varje återställning.

Dessutom märks själva objekten: SCCM-appens administratörskommentar och Intune-appens *Notes* får texten *"Skapad via PaketWizard av <konto> <tid>. Ärende: <nr>. Korrelations-ID: <id>"*. I SCCM sparas även `_PaketWizard.json` med filmanifest i paketkällan.

### Verktyg för loggen

```powershell
# Verifiera att ingen har ändrat i loggen
.\tools\Test-PaketWizardAuditLog.ps1 -Path \\logserver01\PaketWizardAudit$

# Rapport: vem har lagt upp vad den senaste månaden
.\tools\Get-PaketWizardAuditReport.ps1 -Path \\logserver01\PaketWizardAudit$ -From (Get-Date).AddDays(-30) | Out-GridView
.\tools\Get-PaketWizardAuditReport.ps1 -Path \\logserver01\PaketWizardAudit$ -CsvPath .\rapport.csv
```

---

## Struktur

```
paketeringsverktyg/
├─ Start-PaketWizard.ps1          Startpunkt (GUI eller -JobFile)
├─ Start-PwBaselineUpdate.ps1     Baslinje för tredjepartsprodukter
├─ config/                        settings.example.json, thirdparty-catalog.example.json
├─ modules/
│  ├─ PaketWizard.Audit.psm1      Revisionslogg (hashkedja, händelselogg, syslog)
│  ├─ PaketWizard.Core.psm1       Validering, orkestrering, återställning
│  ├─ PaketWizard.Installer.psm1  Analys av MSI/EXE/PSADT, förslag på kommandon
│  ├─ PaketWizard.Sccm.psm1       ConfigMgr-cmdlets
│  ├─ PaketWizard.Intune.psm1     Graph: Win32-app, uppladdning, tilldelning
│  ├─ PaketWizard.Winget.psm1     winget-katalogen: versioner, manifest, verifierad nedladdning
│  └─ PaketWizard.Baseline.psm1   Baslinje: katalog, status, supersedence, rensning
├─ ui/MainWindow.xaml, Wizard.ps1 Guiden (WPF)
├─ tools/                         Händelseloggkälla, loggverifiering, rapport, schemaläggning av baslinjen
├─ examples/                      Jobbfiler
├─ tests/                         Pester-tester
└─ docs/                          NIS2.md (loggning), Baslinje.md (tredjepartsprodukter)
```

## Tester

```powershell
Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser
Invoke-Pester .\tests -Output Detailed
```

Testerna täcker hashkedjan (även manipulerade och borttagna rader), maskering av hemligheter, fail-closed, igenkänning av installationsramverk, kommandoförslag, validering och testkörning. Anrop mot SCCM och Graph måste testas i en labb- eller testmiljö innan verktyget tas i drift.

## Begränsningar och kända saker att verifiera i labbmiljö

- Parametrarna till ConfigMgr-cmdletarna kan skilja något mellan konsolversioner. Testa mot er version.
- MSIX/APPX stöds inte (hanteras som LOB-app i Intune).
- Guiden skapar inte beroenden (dependencies), ersättningar (supersedence) eller krav (requirements). Baslinjemodulen skapar supersedence automatiskt för katalogprodukter.
- Intune-appen markeras med `minimumSupportedOperatingSystem = Windows 10 1607`, vilket täcker Windows 11. Styr målgruppen med grupper och filter.
