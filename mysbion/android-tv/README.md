# Mysbion för Google TV / Android TV

En liten app (~50 kB) som visar `https://kino.undrar.se` i helskärm, styrs med fjärrkontrollen
och syns i TV:ns appmeny. Barnen kan inte lämna bion med Tillbaka-knappen (Hem-knappen fungerar).

## Installera på Google TV
1. På TV:n: *Inställningar → System → Om → Android TV OS-version* – tryck **OK sju gånger** för att bli utvecklare.
2. Installera appen **Downloader** (AFTVnews) från Google Play på TV:n.
3. *Inställningar → Appar → Säkerhet och begränsningar → Okända källor* → slå på **Downloader**.
4. Öppna Downloader, skriv `kino.undrar.se/tv/mysbion-tv.apk` och tryck **Go** → **Installera**.
5. Starta **Mysbion** från appraden. Koppla skärmen en gång som förälder (som på iPaden).

## Fjärrkontrollen
- **Pilar** flyttar, **OK** väljer/spelar, **Tillbaka** stänger filmen.
- **Play/Paus** på fjärrkontrollen pausar.
- **Vuxenspärren:** markera 🔒 och tryck **OK tre gånger** snabbt.

## Bygga själv
```bash
export ANDROID_HOME=/sökväg/till/android-sdk
gradle assembleRelease                                  # standardadress kino.undrar.se
gradle assembleRelease -PkinoUrl=https://annan.adress/  # annan adress
```
APK:n hamnar i `app/build/outputs/apk/release/`. Den signeras med debug-nyckeln, så en framtida
version byggd på en annan dator kan behöva att den gamla avinstalleras först (skärmen kopplas då om).
