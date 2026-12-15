# FielvioPhone

FielvioPhone na iPhone’a tłumaczy rozmowy wychodzące w obie strony. Wybierasz numer i języki. Ty i rozmówca słyszycie lektora w swoich językach. Możesz zapisać kontakty i kontekst oraz regulować głośność lektora i mowy oryginalnej.

- [Aplikacja iOS i instrukcja budowania](captionvoxmobile/README.md)
- [Działanie aplikacji](captionvoxmobile/APP-BEHAVIOR.md)
- [Bramka Telnyx i konfiguracja instalacji](services/calling/README.md)
- [Strona FielvioPhone](https://fielviophone.fielvio.pl/)
- [Zasady dla współtwórców i agentów](captionvoxmobile/AGENTS.md)

Na Macu z Xcode i SDK iOS 27 lub nowszym uruchom poniższe polecenia. Pierwsze sprawdza pochodzenie kodu współdzielonego. Drugie buduje interfejs na symulatorze.

```sh
python3 vendor/verify_mobile_core.py
python3 captionvoxmobile/scripts/build.py --destination simulator --allow-unavailable-native
```

Działające rozmowy wymagają fizycznego iPhone’a, konta OpenAI, przygotowanych bibliotek [Rust](captionvoxmobile/runtime/README.md) i [WebRTC](captionvoxmobile/native/README.md) oraz dostępu do bramki Telnyx. Bramka obsługuje jedną skonfigurowaną instalację i jedną aktywną rozmowę. Konta łączy się osobno na iPhonie. Kontakty i dane logowania pozostają w kontenerze ich pierwotnej aplikacji.

Repozytorium buduje się bez klonowania FielvioVox. Przypięte pliki rdzenia znajdują się w `vendor/mobile-core/`, `captionvoxmobile/runtime/` i `captionvoxmobile/native/`, z [manifestem źródła](vendor/mobile-core.lock.json). Zmiany w rdzeniu wprowadzaj w FielvioVox, a aktualizację migawki przesyłaj tutaj w PR z nowym SHA, sumami i wynikami testów. Pierwszy import pochodzi z commitu `ffd82e9b96017e8355634dbc2d1999fa6dba23e6` prywatnego `captionvox-mobile`.

Zmiany rozwijaj przez PR do `dev`. Publikacja z `main` następuje na polecenie właściciela. Kontrole GitHub budują interfejs w symulatorze i uruchamiają testy bramki z symulowanym operatorem. Odbiór rzeczywistego połączenia odbywa się osobno.

Kod aplikacji jest na licencji [MIT](LICENSE). Runtime i WebRTC zachowują [Apache 2.0](captionvoxmobile/runtime/LICENSE-APACHE), [NOTICE](captionvoxmobile/runtime/NOTICE) oraz [licencje WebRTC](vendor/mobile-core/runtime/native/).

## Pomoc we wdrożeniu

Możesz pobrać kod i zbudować aplikację samodzielnie. Jeśli potrzebujesz pomocy w konfiguracji, wdrożeniu u siebie lub dopasowaniu FielvioPhone do swojej pracy, [skontaktuj się przez stronę Fielvio](https://fielvio.pl/).
