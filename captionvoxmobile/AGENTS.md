# FielvioPhone

## Opis działania

[APP-BEHAVIOR.md](APP-BEHAVIOR.md) jest jedynym źródłem opisowej specyfikacji aktualnego działania aplikacji. Przeczytaj go przed zmianą zachowania. W każdym cyklu zmieniającym ekrany, ustawienia, stany sesji lub przetwarzanie danych aktualizuj odpowiednie fragmenty tego dokumentu.

Przed zakończeniem zadania porównaj opis z implementacją i wynikami odbioru. Nie opisuj planowanych albo niesprawdzonych funkcji jako potwierdzonych. Plany przyszłych prac i historyczne raporty nie są drugim źródłem aktualnej specyfikacji.

## Jakość i zakres

Stosuj wspólny [quality-change-cycle](~/.codex/skills/quality-change-cycle/SKILL.md). Nowe testy twórz w trakcie implementacji i zachowuj razem z kodem. Jednorazowa wymiana dawnych testów jednostkowych podczas przebudowy interfejsu nie oznacza zgody na usuwanie testów przy kolejnych zadaniach.

Zalogowane stany UI sprawdzaj przez oddzielny host testowy korzystający z tych samych widoków. Nie dodawaj fikcyjnego logowania ani danych demonstracyjnych do aplikacji produkcyjnej. Odbiór kontrolowanych stanów nie zastępuje rzeczywistego testu dźwięku i rozłączenia.

Odwołuj się do przypiętych źródeł w `../vendor/mobile-core` przy zmianie rejestru języków, promptów albo natywnych mediów. Reguły rozmów zachowuj w tym repozytorium.

## Wspólne komponenty i układ

Przed dodaniem kontrolki sprawdź [MobileStyle.swift](Sources/UI/MobileStyle.swift). Wybieraj komponent według roli i dodawaj wariant w jego właścicielu, gdy potrzebują go kolejne ekrany.

- `MobileSheetHeader` i `MobileHeaderAction` obsługują nagłówki arkuszy oraz akcje Gotowe, Anuluj i Zapisz. Umieszczaj nagłówek nad przewijaną treścią. Wspólny komponent dopasowuje kapsułę do etykiety. Akcja, stan wyłączenia i identyfikator testowy należą do ekranu.
- `MobileActionStyle` obsługuje główne, drugorzędne i destrukcyjne akcje ekranu. `MobileIconLabel` daje wspólną powierzchnię dotykową akcji ikonowych; nadaj przyciskowi lokalizowaną etykietę VoiceOver.
- `MobileRow` i `MobileCompactRow` obsługują wiersze nawigacji i ich zwarte warianty. `.mobileCardSurface()` rysuje wspólną oprawę kart, także dla [list wyboru](Sources/UI/MobileChoices.swift).
- [MobilePhoneNumberField](Sources/UI/Calling/MobilePhoneNumberField.swift) jest wspólnym polem numeru dla rozmów i kontaktów. Zachowaj systemową kontrolkę wklejania. Alerty, gesty nawigacji i zgody systemowe zachowują własne kontrolki.

Główne ekrany układaj w obszarze bez przewijania. W ekranach z listą przypinaj nagłówek i stałe akcje poza przewijanym obszarem. Długi formularz lub klawiatura mogą wymagać przewinięcia pól. Sprawdź położenie kluczowych akcji bez przewijania oraz po przeciągnięciu ekranu. Zweryfikuj jasny i ciemny wygląd, obie orientacje, dłuższe tłumaczenia, duży tekst i powierzchnie dotykowe co najmniej 44 pt.

## Lokalizacja

Każdy nowy lub zmieniony tekst interfejsu aktualizuj w jednym katalogu we wszystkich sześciu językach: `en`, `pl`, `de`, `fr`, `es`, `it`. Wymagane są niepuste wartości ze stanem `translated`, zgodne identyfikatory i typy placeholderów oraz komentarz wyjaśniający kontekst. Zachowuj nazwy własne i dane użytkownika jako jawne wyjątki, bez używania ich do ukrywania nieprzetłumaczonych etykiet.

Stosuj typowane klucze oraz wspólny resolver z bieżącym językiem interfejsu. Właściciele, dozwolone granice prezentacji, generacja i zakres testów są opisane w [LOCALIZATION.md](docs/LOCALIZATION.md); nie twórz drugiego katalogu ani lokalnej kopii kontraktu w nowym ekranie. Po zmianie katalogu odśwież artefakty zgodnie z tą instrukcją. Przed odbiorem wymagane są `python3 scripts/localization_contract.py`, `python3 scripts/generate_resources.py --check` i właściwe testy zasobów, bundla oraz UI opisane w tej samej instrukcji.

Nowy lub zmieniony ekran obejmij testem rzeczywistych treści przy różnym języku systemu i aplikacji, a także przy zwykłym i dostępnościowym rozmiarze tekstu w obu orientacjach. Sprawdź tekst, VoiceOver, formatowane wartości, dostępność akcji i stronicowanie. Sama obecność klucza, pomyślny build ani brak widocznego prefiksu `mobile.` nie potwierdzają poprawnego języka ekranu.
