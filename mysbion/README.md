# 🍿 Mysbion

Familjens egen barnbio för YouTube, för barn i åldern 0–5 år. Barnen ser **bara videor ni har godkänt**,
i ett stort och enkelt gränssnitt utan YouTubes förslag, kommentarer eller länkar vidare.
Föräldrar sköter allt från en egen vy med inloggning och kan följa hur mycket som tittats.

Allt körs i **en Docker-container på er Proxmox**. Den nås hemifrån och på språng via **Cloudflare Tunnel**,
vilket fungerar bakom CGNAT eftersom inga portar behöver öppnas.

```
 iPad / iPhone / TV ──https──▶ Cloudflare ◀──tunnel (utgående)── cloudflared ─┐
                                                                               │ Proxmox (LXC/VM)
                                         PocketBase (SQLite + API + webb) ◀────┘
                                           ├─ pb_public/   barnvy + föräldravy (HTML/CSS/JS, inget byggsteg)
                                           ├─ pb_hooks/    regler, "algoritm", jobb (JS)
                                           └─ pb_data/     databas och uppladdade bilder (backa upp!)
```

## Funktioner

**Barnvyn** (`/`)
- Programknappar (Babblarna, Bamse, …) med egna bilder, en flik med allt och en med favoriter ❤️.
- Stora kort med play-knapp. Videon spelas i YouTubes officiella inbäddade spelare med YouTubes egna knappar avstängda.
  Under uppspelning ligger ett osynligt lager över videon, så att barnet inte kan klicka sig vidare till YouTube.
  Bion har egna stora knappar: 🏠 Tillbaka och ⏸ Paus.
- Biljetter 🎟️ (t.ex. 5 filmer per dag) och/eller minuter per dag. Läggdags 🌙 stänger bion.
  Gränserna räknas på servern och gäller för alla skärmar tillsammans.
- Profil per barn. Om skärmen inte är låst till ett barn visas ”Vem ska titta?” vid start.
- Vuxenspärr: håll inne 🔒 och lös ett räknetal. Därifrån kan man byta barn, öppna föräldravyn eller koppla bort skärmen.

**Föräldravyn** (`/parent.html`)
- **Översikt:** minuter per dag och barn, per program, mest sedda, senaste visningar och status för de automatiska jobben.
- **Granska:** förhandsvisa och godkänn eller neka AI-förslag och klipp från kanaler. Inget visas för barnen innan det är godkänt.
- **Lägg till:** klistra in länkar. En video godkänns direkt. En kanal eller spellista blir en *källa*: nya klipp hämtas
  var 6:e timme och godkänns automatiskt eller läggs i granskning, som du väljer. Shorts hoppas över.
- **Videor, Kanaler & listor, Program, Barn, Skärmar, Inställningar.**

**”Algoritmen”** (`pb_hooks/lib/core.js` → `feed()`):
1. Bara godkända videor, och bara de program barnet får se.
2. Ingen upprepning samma dag (kan stängas av).
3. ”Snabba program” (t.ex. PAW Patrol) högst N per dag (standard 1).
4. Svenskt tal prioriteras, favoriter och nya klipp syns lite oftare och nyligen sedda lite mer sällan.
5. Programmen blandas så att samma program inte kommer två gånger i rad. Ordningen är stabil under dagen.

**Automatiskt i bakgrunden**
- Var 6:e timme hämtas nya klipp från godkända kanaler och spellistor.
- Varje natt kontrolleras alla klipp mot YouTube. Borttagna, privata och icke-inbäddningsbara klipp plockas bort.
- Varje morgon (valfritt) söker **Claude** efter nya klipp som liknar det ni godkänt och undviker sådant ni nekat.
  Förslagen hamnar under *Granska*.

**🇸🇪 / 🇵🇱 Svenska och polska**
- I barnvyns sidhuvud finns flaggknapparna 🇸🇪 och 🇵🇱. Ett tryck byter **både gränssnittets språk och vilka filmer som visas**.
  Valet gäller oavsett vilket barn som tittar och sparas på skärmen.
  - 🇸🇪-läget visar svenska filmer och 🇵🇱-läget polska. Filmer *utan tal*, på engelska eller på andra språk syns i båda lägena.
  - Program som saknar filmer på det valda språket döljs.
- Som förälder anger du filmens språk när du lägger till eller godkänner en video, kanal eller spellista.
  Nya klipp från en kanal ärver kanalens språk.
- Föräldravyn har en egen språkväljare uppe till höger, som sparas i webbläsaren.
- AI-förslagen fördelas mellan svenska och polska klipp.
- Alla texter finns i `pb_public/i18n.js`.

---

## Installation på Proxmox

### 1. Container eller VM med Docker
Enklast är en Debian 12/13-LXC (2 GB disk räcker gott, 512 MB RAM).
Under *Options → Features* bockar du i **nesting** och **keyctl** för att Docker ska fungera i LXC.
En liten VM går lika bra.

```bash
apt update && apt install -y git curl
curl -fsSL https://get.docker.com | sh
```

### 2. Hämta koden och konfigurera
```bash
git clone https://github.com/furiz/furiz.github.io.git
cd furiz.github.io/mysbion
cp .env.example .env
nano .env        # fyll i BION_SETUP_CODE och CLOUDFLARE_TUNNEL_TOKEN (se nedan)
```

### 3. Cloudflare Tunnel (fungerar bakom CGNAT)
1. Cloudflare-dashboarden → **Zero Trust → Networks → Tunnels → Create a tunnel** → *Cloudflared*.
2. Ge den ett namn, t.ex. `mysbion`, och kopiera **token** (den långa strängen efter `--token`) till `CLOUDFLARE_TUNNEL_TOKEN` i `.env`.
3. Under **Public Hostname** lägger du till t.ex. `bio.dindomän.se` med *Service* **HTTP** och `mysbion:8090`.
4. **Rekommenderat:** skydda PocketBase-admin. Zero Trust → Access → Applications → *Self-hosted*,
   domän `bio.dindomän.se`, sökväg `_/*`, med en policy som bara släpper in din e-post.
   (Barn- och föräldravyn har egen inloggning och ska *inte* ligga bakom Access, annars krånglar iPad-appen.)

### 4. Starta
```bash
docker compose up -d --build
docker compose logs -f mysbion     # kolla att den startar
```

### 5. Första föräldrakontot
Öppna `https://bio.dindomän.se/parent.html`. Ange installationskoden från `BION_SETUP_CODE`,
din e-post och ett lösenord (minst 10 tecken). Koden fungerar bara så länge inget föräldrakonto finns.
Fler föräldrar lägger du till i PocketBase-admin (`/_/` → `users`). Admin-kontot skapas med:
```bash
docker compose exec mysbion /pb/pocketbase superuser upsert du@example.se ettLångtLösenord --dir /pb/pb_data
```

### 6. Fyll bion
1. **Program:** t.ex. Babblarna 🎈, Bamse 🐻, Pino 🐧, Greta Gris 🐷, PAW Patrol 🐶 (markera den som *snabbt program*).
   Ladda gärna upp egna bilder.
2. **Barn:** namn, emoji, biljetter och minuter per dag, läggdags och vilka program som är tillåtna.
3. **Lägg till:** klistra in länkar till videor, spellistor eller kanaler.

---

## Barnskärmar

### iPad / iPhone
1. Öppna `https://bio.dindomän.se` i **Safari** → **Dela** → **Lägg till på hemskärmen**.
2. Öppna **appen från hemskärmen** och logga in som förälder. Det görs en gång, och appen får sedan en egen
   skärmnyckel som bara kan se godkända videor. (Hemskärmsappen och Safari har separat lagring, så logga in inifrån appen.)
3. Lås iPaden till appen med **Guidad åtkomst**: *Inställningar → Hjälpmedel → Guidad åtkomst* → på.
   Öppna Mysbion och trippelklicka på sidoknappen/hemknappen. Där kan du även stänga av volymknappar och sätta en tidsgräns.

> Tips: på iPad kan första filmen kräva ett tryck på YouTubes röda play-knapp i mitten. iOS tillåter inte
> att ljud startar automatiskt. Under uppspelning är hela videon täckt av bions skydd.

### TV / dator
Öppna adressen i webbläsaren och tryck på F11 för helskärm. Det fungerar på Android TV/Google TV med en webbläsare
(t.ex. TV Bro), i smart-TV-webbläsare och på datorer.

### Google Nest Hub
Nest Hub saknar en riktig webbläsare, så man kan inte öppna egna webbsidor på den direkt.
Alternativ: casta en Chrome-flik (`⋮ → Casta…`) från en dator, eller använd en gammal surfplatta i köket i stället.
Det senare är det inlägget som inspirerade projektet landade i.

---

## AI-förslag (valfritt)
1. Skapa en API-nyckel på https://console.anthropic.com och lägg den i `ANTHROPIC_API_KEY` i `.env`.
2. `docker compose up -d` (läser in den nya miljön).
3. Föräldravyn → **Inställningar** → *Föreslå nya klipp varje dag*. Skriv gärna egna önskemål.
   Testa direkt med **Översikt → AI-förslag → Kör nu**.

Jobbet använder Claude med webbsökning (begränsad till youtube.com) och föreslår konkreta klipp.
Varje förslag kontrolleras sedan via YouTube oEmbed och hamnar alltid i *Granska*. Kostnaden är normalt några kronor per körning.
Sätt `CLAUDE_MODEL=claude-sonnet-5-5` om du vill ha det billigare.
Hoppar över körningen om fler än 40 förslag redan väntar.

## Hela spellistor (valfritt)
Utan nyckel hämtas de 15 senaste klippen i en kanal eller spellista via RSS, och därefter löpande nya.
Vill du importera *hela* listor lägger du en gratis **YouTube Data API v3**-nyckel i `YOUTUBE_API_KEY`
(Google Cloud Console → APIs → YouTube Data API v3 → Credentials).

## Uppdatera
```bash
cd furiz.github.io/mysbion && git pull && docker compose up -d --build
```
Hooks och webbsidor monteras som volymer, så PocketBase läser in ändrade hooks automatiskt.

## Backup
Allt som är värt att spara ligger i `mysbion/pb_data/`. Ta med containern i Proxmox ordinarie backup,
eller använd PocketBase-admin → *Settings → Backups*.

---

## Säkerhet i korthet
- Öppen registrering är avstängd. Föräldrakonton skapas bara via installationskoden (en gång) eller i admin.
- Alla tabeller är låsta till inloggade föräldrar. Barnskärmar har egna konton och når bara `/api/bion/*`,
  som enbart returnerar godkända videor och tillåtna program och kontrollerar biljetter, minuter, läggdags och upprepning på servern.
- En borttagen skärm i föräldravyn loggas ut direkt.
- `.env` och `pb_data/` checkas aldrig in i git.

## Begränsningar
- Videorna strömmas från YouTube, så det krävs internet. Att ladda ner YouTube-videor för offline-läge bryter mot YouTubes villkor.
- Vissa kanaler stänger av inbäddning eller begränsar den per land. Sådana klipp visar ”Den filmen fungerar inte just nu”
  (ingen biljett dras) och rensas bort av nattjobbet när YouTube rapporterar dem.
- Inbäddade YouTube-videor kan visa reklam om kanalen har det påslaget.

## Utveckla lokalt
Ladda ner PocketBase (samma version som i `Dockerfile`) och kör:
```bash
BION_SETUP_CODE=test TZ=Europe/Stockholm ./pocketbase serve \
  --hooksDir=pb_hooks --migrationsDir=pb_migrations --publicDir=pb_public
```
Öppna sedan http://127.0.0.1:8090.

> Mappen ligger i GitHub Pages-repot, så de statiska filerna publiceras även under `furiz.github.io/mysbion/`.
> Där fungerar de inte eftersom backend saknas, men de innehåller inga hemligheter.
> Flytta gärna `mysbion/` till ett eget (privat) repo längre fram.
