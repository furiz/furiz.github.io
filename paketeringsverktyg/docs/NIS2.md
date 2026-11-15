# PaketWizard och NIS2: loggning och spårbarhet

Det här dokumentet beskriver hur PaketWizards revisionsloggning stöder kraven i NIS2-direktivet (EU) 2022/2555 och den svenska cybersäkerhetslagen som genomför direktivet. Det beskriver också vad organisationen själv måste göra.

> Ett verktyg kan inte ensamt göra en organisation NIS2-efterlevande. PaketWizard levererar de tekniska kontroller som rör spårbarhet för ändringar i programvarudistributionen. Lagring, skydd, granskning och incidenthantering måste ingå i organisationens ledningssystem för informationssäkerhet.

## Koppling till kraven

| Krav (NIS2 art. 21.2 m.fl.) | Hur PaketWizard stöder kravet |
|---|---|
| **Spårbarhet: vem gjorde vad, när** | Varje händelse innehåller Windows-konto + SID, molnidentitet (UPN, objekt-ID, tenant), värdnamn, FQDN och IP, UTC-tid med millisekunder, åtgärd, objekt, resultat, verktyg och version. |
| **Åtkomststyrning och minsta behörighet** (21.2 i) | Verktyget har inga egna rättigheter. SCCM körs med användarens Windows-identitet (ConfigMgr RBAC) och Intune med delegerad Graph-token (Entra-/Intune-roller). Inga tjänstekonton, hemligheter eller applikationsbehörigheter. Nekade försök loggas som `Denied`. |
| **Multifaktorautentisering** (21.2 j) | Intune-inloggningen sker interaktivt mot Entra ID, så MFA och villkorsstyrd åtkomst gäller. För SCCM gäller organisationens inloggning på admin-klienten/hoppservern. |
| **Loggarnas integritet** | SHA-256-hashkedja per dator; `Test-PaketWizardAuditLog.ps1` upptäcker ändrade, borttagna och infogade rader. Parallell skrivning till Windows händelselogg och SIEM ger kopior utanför användarens kontroll. |
| **Tillgänglighet för loggning (fail-closed)** | Med `RequireCentralLog = true` startar inte verktyget om den centrala loggen inte går att nå. Om en logghändelse inte kan skrivas avbryts åtgärden, så inga ändringar görs utan logg. |
| **Ändringshantering** (21.2 e) | Krav på ärende-/ändringsnummer, bekräftelse av test, sammanfattning före utförande och korrelations-ID som binder ihop alla steg. Objekten i SCCM/Intune märks med vem som skapade dem och ärendenumret. |
| **Säkerhet i leveranskedjan** (21.2 d) | SHA-256 av installationsfilen och av varje fil i paketkällan, samt Authenticode-signaturens status och utfärdare, loggas. Användaren varnas för osignerade filer. |
| **Incidenthantering och rapportering** (21.2 b, art. 23) | Strukturerade JSON-händelser och korrelations-ID gör det snabbt att avgöra vad som distribuerats, till vem och av vem. Det behövs för tidig varning inom 24 h och incidentanmälan inom 72 h. `Get-PaketWizardAuditReport.ps1` ger en sammanställning. |
| **Skydd mot misstag med stor påverkan** | Spärrade collections (All Systems m.fl.), valfria tillåtna prefix, bekräftelsedialog, automatisk återställning vid fel, testkörningsläge. |
| **Sårbarhetshantering och patchning** (21.2 e) | Baslinjemodulen håller tredjepartsprodukter aktuella i SCCM/Intune i takt med winget, och varje lyft baslinje loggas med version, källa, SHA-256 och signatur. Nya datorer får alltid aktuell version. |
| **Automatiserade ändringar** | Schemalagda körningar loggas med `runMode: Scheduled` och tjänsteidentitet (gMSA eller appregistrering med certifikat). Automatiskt godkännande är avstängt som standard och kopplas till en standardändring. |
| **Tidssynkronisering** | Alla tider loggas i UTC. Organisationen ansvarar för att klienterna är tidssynkroniserade (domänhierarki/NTP). |
| **Skydd av känsliga uppgifter i loggar** | Lösenord, tokens, krypteringsnycklar och SAS-signaturer maskeras automatiskt (`[REDACTED]`). |

Kommissionens genomförandeförordning (EU) 2024/2690 (avsnitt 3.2, övervakning och loggning) gäller formellt vissa typer av digitala tjänsteleverantörer, men används ofta som referens för vad en god loggnivå är. PaketWizards loggning omfattar de punkter som rör administrativ aktivitet, tidsstämplar, skydd av loggar och central insamling.

## Organisationens ansvar (checklista)

- [ ] **Central lagring:** `Audit.LogPath` pekar på en filserver med begränsad åtkomst. Paketerare ska kunna skapa och skriva filer men **inte ta bort** dem (neka *Delete* och *Delete subfolders and files*). Endast loggförvaltare får läsa hela katalogen.
- [ ] **SIEM/WEF:** Händelser från källan *PaketWizard* i Application-loggen samlas in med Windows Event Forwarding eller SIEM-agent, alternativt aktiveras syslog/TLS. SIEM-kopian är den som räknas om filkopian skulle ifrågasättas.
- [ ] **Lagringstid:** Bestäm lagringstid i logghanteringspolicyn och konfigurera den i SIEM och på filservern. Säkerhetskopiera loggkatalogen.
- [ ] **Granskning:** Kör `Test-PaketWizardAuditLog.ps1` regelbundet (t.ex. schemalagt varje vecka) och larma vid fel. Gå igenom rapporten för nekade och misslyckade försök.
- [ ] **Larm:** Larma i SIEM för händelse-ID ≥ 6000 (misslyckat) och ≥ 7000 (nekad åtkomst), samt för obligatoriska utskick utanför ordinarie arbetstid.
- [ ] **Behörigheter:** Tilldela minsta möjliga SCCM-roller (begränsade till relevanta collections via säkerhetsomfång) och Intune-roller med omfångstaggar. Använd PIM för Intune Administrator.
- [ ] **Appregistrering:** Egen registrering med *Assignment required* och villkorsstyrd åtkomst (MFA, hanterad enhet).
- [ ] **Skydd av verktyget:** Installera i en katalog där endast administratörer har skrivrätt, och signera skripten.
- [ ] **Tidssynkronisering:** Kontrollera att admin-klienter och servrar synkar tid.
- [ ] **Dokumentation:** Ta med verktyget i förteckningen över system och i rutinen för ändringshantering.

## Händelse-ID i Windows händelselogg

| ID | Betydelse |
|---|---|
| 1000 | Session startad/avslutad |
| 1100 | Inloggning mot SCCM/Intune |
| 1200 | Jobb startat/klart/misslyckat |
| 1900 | Övrigt (förkontroll, paketering m.m.) |
| 2000 | Objekt skapat (Application, Package, distributionstyp, Win32-app) |
| 2100 | Utskick/tilldelning |
| 2200 | Distribution av innehåll |
| 2300 | Uppladdning |
| 2400 | Borttag/återställning |
| +4000 | Samma åtgärd misslyckades (t.ex. 6000) |
| +5000 | Samma åtgärd nekades p.g.a. behörighet (t.ex. 7000) |

## Fält i loggposten

| Fält | Innehåll |
|---|---|
| `timestampUtc` | ISO 8601 UTC med millisekunder |
| `eventId` | Unikt ID för händelsen |
| `sessionId` | En körning av verktyget |
| `correlationId` | Ett jobb (alla steg för ett utskick) |
| `action` | T.ex. `SCCM.Application.Create`, `Intune.Win32App.Assign` |
| `outcome` | `Success`, `Failure`, `Denied`, `Started`, `Cancelled`, `DryRun`, `RolledBack`, `Info` |
| `platform` | `SCCM`, `Intune` eller `Tool` |
| `via` | Verktygets namn och version |
| `actor` | Windows-konto, SID, autentiseringstyp, värd, FQDN, IPv4, UPN, objekt-ID, tenant, SCCM-plats |
| `target` | Det objekt som påverkades |
| `details` | Detaljer (t.ex. jobbsammanfattning, filhashar, fel) |
| `prevHash` | Föregående posts hash (kedja) |
| `hash` (radnivå) | SHA-256(prevHash + post) |
