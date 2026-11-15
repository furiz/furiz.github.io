# Baslinje för tredjepartsprodukter (winget + SCCM/Intune)

Baslinjemodulen gör samma jobb som kommersiella verktyg för tredjepartspatchning: den håller
appar som Google Chrome, Adobe Acrobat Reader, Firefox, 7-Zip med flera aktuella i SCCM och Intune.
Skillnaden är att **klienterna själva uppdaterar med winget**, och att modulen ser till att
SCCM/Intune *följer med* i stället för att motarbeta winget.

## Problemet som modulen löser

Utan baslinjemodulen händer typiskt följande:

1. SCCM skickar ut *Google Chrome 130* med detektering "MSI-produktkod {…130…}".
2. Winget uppdaterar Chrome till 131 på klienten. Produktkoden byts.
3. SCCM:s utvärdering ser att *Chrome 130* saknas och installerar om den gamla versionen, eller rapporterar fel.
4. Nya datorer får fortfarande version 130 och är sårbara tills winget hinner köra.

## Så fungerar modulen

```
            winget-pkgs (GitHub)                       Klienter (Windows 11)
            ───────────────────                       ─────────────────────
  Google.Chrome 131.0.6778.86  ◄── samma källa ──►  winget upgrade (t.ex. Winget-AutoUpdate)
            │
            ▼  Start-PwBaselineUpdate.ps1 (dagligen eller manuellt)
  1. Senaste version i winget  >  senaste "Google Chrome <ver>" i SCCM/Intune?
  2. Hämta exakt samma installationsfil som winget. Kontrollera SHA-256 mot manifestet
     och signaturen mot ExpectedSigner. Annars stopp.
  3. Skapa "Google Chrome 131.0.6778.86" via samma kärna som guiden.
     Detektering: chrome.exe version >= 131.0.6778.86
  4. Ny version ersätter (supersedes) föregående, utskick/tilldelningar flyttas över,
     föregående version pensioneras och versioner utöver RetainVersions tas bort.
```

**Detektering "version ≥ baslinjen" är nyckeln:**

| Klientens läge | Resultat |
|---|---|
| Winget har redan uppdaterat till samma eller nyare version | Räknas som installerad. SCCM/Intune gör ingenting och nedgraderar aldrig. |
| Winget har inte hunnit (eller misslyckats) | SCCM/Intune uppgraderar via supersedence. Utskicket fungerar som skyddsnät. |
| Ny dator (OSD/Autopilot) | Får direkt den aktuella baslinjen. |
| Compliance-rapport | Visar hur många datorer som ligger under baslinjen. |

## Godkännande och behörigheter

| Läge | Kommando | Identitet | Ändrar något? |
|---|---|---|---|
| Rapport | `.\Start-PwBaselineUpdate.ps1` | Din | Nej |
| Välj och genomför | `.\Start-PwBaselineUpdate.ps1 -Select` | Din (dina SCCM-/Intune-roller) | Ja, de valda |
| Genomför alla | `.\Start-PwBaselineUpdate.ps1 -Apply` | Din | Ja |
| Testkörning | lägg till `-DryRun` | Din | Nej (loggas som DryRun) |
| Schemalagd | `-Unattended` (via `tools\Register-PwBaselineTask.ps1`) | Tjänsteidentitet | Bara om `Baseline.AutoApprove = true`, annars rapport |

Rekommenderat arbetssätt:

1. Börja med `AutoApprove = false`: den schemalagda körningen rapporterar varje morgon och en administratör kör `-Select`.
2. När katalogen är intrimmad kan `AutoApprove = true` aktiveras för produkter med låg risk. Ärendenumret i `Baseline.ChangeReference` bör då vara en godkänd **standardändring**.

### Tjänsteidentitet vid schemalagd körning

- **SCCM:** den schemalagda aktiviteten körs som ett gMSA. Ge kontot en egen säkerhetsroll (minsta behörighet) med säkerhetsomfång som bara omfattar baslinjeapparna och deras collections.
- **Intune:** ett schemalagt jobb kan inte logga in interaktivt, så det krävs en appregistrering med **certifikat** (ingen klienthemlighet) och applikationsbehörigheten `DeviceManagementApps.ReadWrite.All`. Tänk på att applikationsbehörigheter inte begränsas av Intune-roller eller omfångstaggar. Skydda certifikatets privata nyckel (endast gMSA får läsa), och överväg villkorsstyrd åtkomst för arbetsbelastningsidentiteter.
- Revisionsloggen visar `runMode: "Scheduled"` och identiteten (`CONTOSO\gmsa-pwbaseline$` respektive `app:PaketWizard-Baseline (<clientId>)`).

## Produktkatalogen (`config/thirdparty-catalog.json`)

| Fält | Beskrivning |
|---|---|
| `Id` | Kort, unikt ID (`chrome`). Används i loggar och i SCCM/Intune-märkningen `[PW:chrome]`. |
| `WingetId` | Paket-ID i winget (`Google.Chrome`). Sök med `winget search`. |
| `DisplayName` | Namnprefix. Apparna heter `<DisplayName> <version>`. **Ändra inte** när appar finns. |
| `Publisher`, `Description`, `Owner` | Visas i Software Center/Företagsportalen. |
| `Platforms` | `["SCCM"]`, `["Intune"]` eller båda. |
| `Installer` | `Architecture`, `Scope`, `InstallerTypes` (prioritetsordning), `Locales`. |
| `ExpectedSigner` | Text som måste finnas i signaturcertifikatets ämne (t.ex. `Google LLC`). Rekommenderas starkt. |
| `InstallCommand` / `UninstallCommand` | Mallar med `{File}`, `{ProductCode}`, `{Version}`, `{Id}`, `{LogDir}`, `{Silent}`. Kan utelämnas för MSI. |
| `Detection` | `Type` (`File`/`Registry`/`Script`), `Path`, `FileOrFolder`, `KeyPath`, `ValueName`, `Is64Bit`, `VersionSource` (`Package`/`DisplayVersion`), `VersionSegments`, `UseVersion`. |
| `InitialTargets` | Utskick för **första** versionen: `Sccm: [{CollectionName, Intent}]`, `Intune: [{GroupId, GroupName, Intent}]`. Därefter ärver varje ny version föregående versions utskick, så ändringar du gör i konsolen följer med. |
| `RetainVersions` | Antal versioner som behålls (standard 2). |
| `ChangeReference` | Ärende för produkten (annars `Baseline.ChangeReference`). |

`Enabled` är `false` i exemplet. Aktivera en produkt i taget efter test i labbmiljö.

## Synka listan med klienternas winget

Använder ni [Winget-AutoUpdate](https://github.com/Romanitho/Winget-AutoUpdate) i whitelist-läge kan listan över produkter skapas från katalogen, så att klienterna uppdaterar exakt det som baslinjen underhåller:

```powershell
.\Start-PwBaselineUpdate.ps1 -ExportWingetList \\fileserver01\WAU$\included_apps.txt
```

Leverantörernas egna uppdaterare (Adobe, Google Update osv.) bör styras med policy så att bara en mekanism uppdaterar.

## Spårbarhet

Varje körning loggas i revisionsloggen:

- `Baseline.Run.Start` och `Baseline.Run.Complete`: läge, identitet, antal kontrollerade/uppdaterade/misslyckade
- `Baseline.Status`: nuvarande och senaste version per produkt
- `Baseline.Download`: URL, SHA-256 (fil och manifest), signatur och utfärdare
- `Job.*`, `SCCM.*` och `Intune.*`: samma händelser som när guiden används, med `automated: true` och verifieringsdetaljer
- `Baseline.*.Deploy/Assign`, `Supersede`, `Retire`, `Delete`: varje livscykelsteg med samma korrelations-ID

Rapporter i CSV sparas i `Baseline.ReportFolder`.

## Begränsningar

- Klientens versionsnummer och winget-versionen måste vara jämförbara. Använd `VersionSource: DisplayVersion` eller `VersionSegments` när de skiljer sig (verifiera i labb).
- Produkter som bara finns som MSIX eller zip/portable stöds inte.
- Om ett efterföljande steg misslyckas (t.ex. borttag av gammalt utskick) finns den nya appen kvar och felet loggas. Nya utskick skapas alltid **innan** gamla tas bort, så klienterna står aldrig utan app.
- GitHub begränsar anonyma API-anrop till 60 per timme. Vid stora kataloger: sätt en GitHub-token (utan behörigheter) i miljövariabeln `PW_GITHUB_TOKEN`.
