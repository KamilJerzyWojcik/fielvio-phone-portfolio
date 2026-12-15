# FielvioPhone dla iPhone’a

FielvioPhone to aplikacja do wychodzących rozmów z dwukierunkowym lektorem dla prywatnej instalacji. Potrzebuje konta OpenAI oraz dostępu do bramki Telnyx. Zobacz [zachowanie aplikacji](APP-BEHAVIOR.md) i [przewodnik użytkownika](docs/USER-FLOW.md).

## Kompilacja

Potrzebne są macOS, Xcode z SDK iOS 27 lub nowszym, Python 3, przypięty Rust i przypięte źródła WebRTC. Własne pliki iOS są w tym katalogu. Kopia wspólnych źródeł jest w `../vendor/mobile-core`. Uruchom polecenia z katalogu `captionvoxmobile`.

~~~sh
python3 ../vendor/verify_mobile_core.py
python3 scripts/build_runtime.py --help
python3 scripts/build_media.py --help
~~~

Szczegóły kompilacji są w instrukcjach dla [Rust](runtime/README.md) i [WebRTC](native/README.md). Umieść oba zbudowane XCFrameworki w `Artifacts/`.

~~~sh
python3 scripts/build.py --destination simulator
python3 scripts/build.py --destination device --configuration Release --team YOUR_TEAM_ID
~~~

Domyślny build pozwala ręcznie skonfigurować prywatną bramkę. Podaj w aplikacji adres HTTPS i osobny kod dostępu instalacji. Aby włączyć logowanie OAuth do Telnyx, przekaż `--calling-url https://twoja-bramka.example` przy kompilacji. Bramka musi obsługiwać powrót FielvioPhone. Sekrety Telnyx i bramki należą do środowiska usługi. Kod dostępu instalacji wpisuje się tylko w aplikacji. Konfigurację opisuje [instrukcja bramki](../services/calling/README.md).

Flaga `--allow-unavailable-native` tworzy diagnostyczny interfejs bez bibliotek. Do tłumaczenia rozmów potrzebny jest pełny build.

## Kontrole lokalne

~~~sh
python3 scripts/generate_resources.py --check
python3 scripts/localization_contract.py
python3 -m unittest discover -s Tests/ResourceTests
xcodebuild -list -project FielvioPhone.xcodeproj
xcrun simctl list devices available
xcodebuild -project FielvioPhone.xcodeproj -scheme FielvioPhone \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test
~~~

W ostatnim poleceniu podstaw swój dostępny model symulatora. Host UI używa przygotowanych danych lokalnych. Regresja nie wykonuje prawdziwych rozmów. Próby z dostawcami pozostają oddzielnymi testami z jawną autoryzacją.

Projekt Xcode generuje `scripts/generate_project.py`. Po zmianie źródeł lub zasobów uruchom ponownie generator. Wersja iOS ma identyfikator `pl.fielvio.phone`, osobne wpisy w pęku kluczy i własne zasoby. Podpisanie wersji na urządzenie wymaga odpowiedniego profilu dla tego identyfikatora.
