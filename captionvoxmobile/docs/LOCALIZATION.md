# Lokalizacja FielvioPhone

UI korzysta z angielskiego, polskiego, niemieckiego, francuskiego, hiszpańskiego i włoskiego. Właścicielem tekstów jest [Localizable.xcstrings](../Resources/Localizable.xcstrings). Zakres języków wybiera [config/languages.json](../config/languages.json). Nazwy i dane języków pochodzą z przypiętej kopii katalogu.

Dodaj każdy klucz we wszystkich sześciu językach, z komentarzem oraz zgodnymi typami argumentów. W Swift używaj `MobileText`, `MobileLabel` i `MobileStringKey`. Wygenerowanego pliku kluczy nie edytuj ręcznie. Tekst prośby o mikrofon to `mobile.callsMicrophoneExplanation`. Generator projektu umieszcza go w sześciu plikach `InfoPlist.strings` oraz w bazowym `Info.plist` przez ustawienie budowania.

Uruchom kolejno z katalogu aplikacji.

~~~sh
python3 scripts/localization_contract.py --generate
python3 scripts/generate_resources.py
python3 scripts/generate_project.py
python3 scripts/localization_contract.py
python3 scripts/generate_resources.py --check
python3 -m unittest discover -s Tests/ResourceTests
~~~

Testy aplikacji obejmują odczyt wszystkich kluczy z bundla, zmianę języka i wariantu regionalnego oraz rzeczywistą zawartość podpisywanego `Info.plist`. Host UI testuje też lokalizację nazwy rozmowy, ustawienia, czytelność przy większym tekście i link kontaktowy.
