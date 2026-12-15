# Uruchamianie dwóch tłumaczeń: review i plan refaktoru

## Problem i granice dowodów

Po naprawie odbiornika sideband rzeczywista próba dwóch równoległych modeli zakończyła się poprawnie: oba kierunki potwierdziły gotowość, wygenerowały audio i zostały kompletnie zamknięte. Następna próba przygotowująca telefon zakończyła się przed wybieraniem numeru. W kierunku przychodzącym gotowe były RTC i kanał danych, ale nie odnotowano potwierdzenia dostawcy w nominalnym oknie 15 sekund po SDP answer. Operator nie utworzył nowego rekordu połączenia ani kosztu.

Nie ustalono, dlaczego zabrakło tego konkretnego potwierdzenia. Szczegółowe historyczne wyniki pozostają w [raporcie rozmów](CALLING-2026-11-11.md). Ten dokument opisuje review i wykonanie refaktoru; jedynym bieżącym opisem działania produktu pozostaje [APP-BEHAVIOR.md](../APP-BEHAVIOR.md).

## Potwierdzone ustalenia review przed refaktorem

1. `CallLiveDirection.waitUntil` stosuje tę samą nazwę błędu dla oferty SDP, transportu i gotowości dostawcy. Nie pozwala to odróżnić rzeczywistego etapu awarii.
2. Pętla 1500 uśpień po 10 ms nie sprawdza ponownie warunku po ostatnim uśpieniu. Może odrzucić sygnał odebrany w tym oknie. Czas oparty na liczbie iteracji rośnie wraz z opóźnieniami planisty.
3. Podobne reguły gotowości są zaimplementowane osobno w Rozmowach i Na żywo, z różnym zachowaniem na końcu oczekiwania.
4. Dekodowanie niektórych komunikatów kanału danych i zewnętrznej koperty natywnej używa `try?`. Nieprawidłowy komunikat może zostać pominięty bez osobnego dowodu błędu, a później wyglądać jak brak gotowości.
5. Pierwotny kanał danych może dostarczyć `session.closed` przed gotowością, lecz obecnie jest ono pomijane. Zamknięcie samego kanału również nie daje natychmiastowego, odrębnego błędu. Wymagają obsługi terminalnej bez tworzenia fikcyjnego kompletnego receipt.
6. Gotowość po Stop jest aktualizowana inaczej w obu modułach. Wynik bramki powinien być zamrożony, a późne zdarzenia i potwierdzenia zamknięcia rejestrowane oddzielnie.
7. Nie znaleziono potwierdzonej luki rejestracji obserwatora. Odbiornik jest przygotowywany przed ofertą i startem, a WebRTC oraz Swift buforują wcześniejsze zdarzenia. Limit 256 KiB w odczytanym źródle SCTP dotyczy wysyłania, nie jest wykazanym limitem odbioru `session.started`.

Ustalenia 1–6 są problemami kodu lub diagnostyki. Nie są dowodem przyczyny ostatniej rzeczywistej próby.

## Dokumentacja i decyzje

- [OpenAI: GPT Live](https://developers.openai.com/api/reference/typescript/resources/live) rozdziela utworzenie połączenia od `session.started`. Samo otwarcie RTC nie zastępuje gotowości sesji.
- [OpenAI: sideband](https://developers.openai.com/api/reference/resources/live/sideband-websocket) opisuje odtworzenie ostatnich 3 sekund zdarzeń, a następnie odbiór bieżących. Nie gwarantuje to otrzymania starszego potwierdzenia startu. Wymaga poprawnej obsługi głównego kanału danych. Pierwszy wynik wyszukiwania zawierał starszy opis bez replay; decyzja opiera się na ponownie odczytanej pełnej stronie, nie na tym fragmencie.
- [OpenAI: zarządzanie sesjami](https://developers.openai.com/api/docs/guides/live-conversations) opisuje `session.updated` jako potwierdzenie zaakceptowanej zmiany konfiguracji. [Przypięty parser Codex](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/codex-api/src/endpoint/realtime_websocket/protocol_frameless_bidi.rs) mapuje jednak `session.started` i `session.updated` do tego samego zdarzenia. Zachowujemy ten alias jako zgodność z używaną wersją, bez dodawania `session.created` z innego protokołu.
- [Chad Hart: praktyczna implementacja Realtime WebRTC](https://webrtchacks.com/the-unofficial-guide-to-openai-realtime-webrtc-api/) oraz [wywiad z Seanem DuBois z OpenAI](https://webrtchacks.com/openai-webrtc-qa-with-sean-dubois/) wskazują niezależne obserwowanie stanu transportu i mierzenie etapu oferta → połączenie. To doświadczenie implementerów Realtime z 2025 roku, nie gwarancja czasu startu ani limitów GPT Live/Codex.
- [Przypięty Codex methods.rs](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/codex-api/src/endpoint/realtime_websocket/methods.rs) nie oczekuje na początkowe potwierdzenie sideband dla już utworzonej rozmowy WebRTC. Nie przenosimy bramki gotowości przed zwrócenie SDP.
- [WebRTC: poprawka kolejności wiadomości](https://webrtc.googlesource.com/src/+/20838941240536b52e24e47ce99ad6c2175dba1a) jest pierwotnym opisem naprawy dostarczania buforowanych wiadomości przed stanem otwarcia. Wspiera odporność na kolejność, ale nie dowodzi wystąpienia tego błędu w naszym pakiecie.
- [Apple: ContinuousClock.sleep](https://developer.apple.com/documentation/swift/continuousclock/sleep(until:tolerance:)) opisuje oczekiwanie do terminu i anulowanie. Wspólny właściciel oczekiwania powinien korzystać z monotonicznego terminu oraz jawnie obsługiwać anulowanie i ostatnie sprawdzenie warunku.

Publiczne GPT Live i używana ścieżka ChatGPT/Codex nie są automatycznie identycznymi kontraktami. Brak publicznej gwarancji czasu startu nie uzasadnia samodzielnie zwiększenia limitu ani pominięcia potwierdzenia.

Odczyt natywnego audio wykluczył dodatkowe uproszczenie: `media.start` otwiera bramkę próbek aplikacji, a nie uruchamia zegar PCM. Po natywnym `StartRecording` ADM przekazuje zerowe próbki także przy zamkniętej bramce. Nie dowodzi to uruchomienia pacera ani odbioru RTP przez OpenAI w konkretnym nieudanym przebiegu. Nie dodajemy mikrofonu przed gotowością w celu obejścia problemu.

## Plan wykonania

1. Zamrozić dowody obu rzeczywistych prób i odtworzyć problemy granicy czasu oraz pomijanego komunikatu w kontrolowanych testach.
2. Wydzielić jednego właściciela etapów i warunków gotowości, z testowalnym zegarem monotonicznym. Podłączyć Rozmowy i Na żywo, zachowując odrębne role limitów tworzenia sesji, gotowości, operatora i zamykania.
3. Rozdzielić błędy oferty, transportu i dostawcy. Zachować komplet warunków gotowości oraz odcięcie audio i wybierania numeru przed gotowością obu kierunków.
4. Uporządkować wspólne dekodowanie komunikatów: nieprawidłowy komunikat daje ustalony błąd, poprawny nieobsługiwany typ nie udaje potwierdzenia. Diagnostyka zawiera wyłącznie ograniczone liczniki, kategorie i czasy etapów, bez payloadów, identyfikatorów, SDP, audio i treści.
5. Sprawdzić kolejność zdarzeń przed i po odpowiedzi RPC, duplikaty z dwóch kanałów, sygnał na końcu oczekiwania, brak potwierdzenia, obcą epokę, Stop i zdarzenie po Stop. Test modelu ma potwierdzać brak połączenia z operatorem przy każdym niepełnym przygotowaniu.
6. Po niezależnym przeglądzie wykonać build i wyłącznie testy zmienionego zakresu. Użytkownik wyłączył ponowne pełne regresje. Rzeczywistą próbę dwóch modeli oceniać oddzielnie, z przypiętym kodem i potwierdzeniem zakończenia obu sesji.
7. Zaktualizować opis działania, wyniki oraz PR do `dev`. Nie publikować tej gałęzi do `main` ani App Store. Kolejna rozmowa nie może być automatycznym ponowieniem zużytego upoważnienia.

## Wyniki wykonania

Wspólny dekoder i adapter natywny przeszły standalone XCTest RED → GREEN: 4 metody PASS, obejmujące poprawny duży komunikat, nieznane poprawne typy, błędne dane, brak wycieku treści i zachowanie sygnału rozpoczęcia wejścia. Niezależny przegląd tej zamrożonej części PASS. Dowody: `cvx-control-decoder/red-complete.log` oraz `green.log`. Nie zmieniono C ABI ani formatu protokołu.

RED właściciela gotowości odtworzył zachowanie starej pętli w rzeczywistym pliku Core: 7 testów, 4 nieudane metody, 7 nieudanych asercji, 3 PASS (`cvx-readiness-red.log`). Potwierdzenie podczas ostatniego oczekiwania było odrzucane; zaobserwowane po 15,001 s mogło zostać przyjęte; brak pojedynczego warunku oraz timeout oferty zgłaszały ogólny kod. Stop, anulowanie, schemat aliasów i ochrona danych przeszły już tę próbę. Wdrożenie zmiany oczekiwania i integracja konsumentów pozostają osobnymi etapami.

Te dowody odtwarzają konkretne problemy kodu, nie identyfikują jeszcze przyczyny historycznego braku potwierdzenia w próbie telefonicznej.


Drugi przegląd wykazał dodatkowe okno pomiędzy rzuceniem timeoutu a rozpoczęciem cleanup konsumenta. W tym oknie późny `session.started` mógł nadal zmienić flagę gotowości. Dodatkowy RED: 3 asercje w 2 metodach (`cvx-readiness-terminal-gap-red.log`). Właściciel zamraża teraz przyjmowanie potwierdzeń przy nieudanym lub anulowanym oczekiwaniu i nie wpuszcza obserwacji po terminie. Osobne liczniki zachowują późne zdarzenia. Sygnał dokładnie na granicy 15,000 s może być przyjęty; z 15,001 s nie może przedłużyć oczekiwania.

Zakres Core po poprawce: 8 rzeczywistych metod XCTest PASS (`cvx-readiness-green.log`), obejmujących granicę terminu, opóźnienie planisty, ofertę i brakujące warunki, anulowanie i Stop, kompatybilne aliasy ze schematem sesji oraz brak treści dostawcy w diagnostyce. To wynik wspólnego właściciela; integracja rzeczywistych konsumentów i próba usługi pozostają oddzielnymi dowodami.


Integracyjny RED Na żywo wykonano na zachowanej wersji `MobileLiveSession` sprzed tego refaktoru, z nowym testem i kontrolowanymi zależnościami. Build PASS; `testInvalidOrClosedSidebandReadinessFailsBeforeCapture` FAIL: nieprawidłowe potwierdzenie oraz terminalne `session.closed` nie kończyły przygotowania, a przechwytywanie uruchamiało się mimo tych komunikatów. Oczekiwany licznik uruchomień 0 miał wartość 1. Dowody: `cvx-live-readiness-red.xcresult`, `cvx-live-readiness-red-build-result.json`. Skrypt w `finally` przywrócił poprawiony plik, sprawdzając jego hash. Nie używano prawdziwego konta OpenAI, mikrofonu ani operatora.

Przegląd kierunku rozmowy znalazł dodatkowy wyścig już po gotowości: błąd w trakcie oczekiwania na uruchomienie mediów lub zmianę gain mógł wyprzedzić callback właściciela i pozwolić metodzie startu zwrócić sukces. Plan naprawy obejmuje natychmiastowe wyciszenie przy pierwszym błędzie oraz ponowne sprawdzenie pierwszej przyczyny, anulowania i zamknięcia po każdym takim oczekiwaniu. Nie tworzy nowego właściciela zamykania.

Ten przypadek odtworzono w symulatorze przed poprawką: `testFirstFaultDuringFinalMediaAwaitsCannotReturnReadyOrReopenOutput` zgłosił 5 zamierzonych niepowodzeń (`cvx-call-finalawait-red.xcresult`). Start zwracał sukces, nie wyciszał od razu, a po błędzie podczas uruchomienia mediów nadal żądał gain. Poprawka zamyka bramkę gotowości i natychmiast wycisza media przy pierwszym błędzie; ponowne sprawdzenie stanu zachowuje pierwszą przyczynę przed ewentualnym anulowaniem. Natywny `MediaOutputGate` nadal odrzuca opóźnione żądanie głośności po Stop. Odrębny przegląd końcowego kodu nie znalazł dalszych blokujących uwag. Testy integracyjne i rzeczywista próba są raportowane poniżej oddzielnie.

Końcowy zakres dziesięciu klas XCTest w symulatorze: 77 metod, 76 PASS, 1 oczekiwany opt-in SKIP, 0 błędów (`cvx-readiness-final-scoped.xcresult`). Obejmuje obu konsumentów gotowości, ich cykl życia, konfigurację modelu rozmów, granice dekodera, zamykanie oraz evaluator. Przypadki obu integracyjnych RED przeszły w tym zakresie. Build Debug i Release bez podpisywania PASS, kontrakt 163 kluczy w sześciu językach oraz projekcja 134 wariantów promptów PASS. Nie powtarzano pełnej regresji ani odbioru UI; wcześniejszy pełny wynik pozostaje historyczny.

Rzeczywista próba dwóch modeli po refaktorze użyła kolejności EN→PL dla kierunku wychodzącego i PL→EN dla przychodzącego, zgodnej z poprzednią nieudaną próbą operatora. Manifest zamienił przypisanie dwóch istniejących syntetycznych próbek; ich zawartość i hash zachowano. Próba nie tworzy bramki Telnyx i nie korzysta z mikrofonu. Wynik: `TECHNICAL_FAILURE / LIVE_PROVIDER_START_TIMEOUT`, 17,95 s (`cvx-readiness-real-dual-provider.xcresult`, `provider-readiness-result-safe.json`). Nie zmieniamy tego wyniku na PASS z powodu poprawnego cleanup.

Kierunek wychodzący otrzymał `session.started` z obu kanałów i był gotowy 5 193 ms po rozpoczęciu etapu gotowości. Kierunek przychodzący miał RTC, kanał oraz odpowiedź RPC, ale przez 15 002 ms nie odnotował ani `session.started`, ani `session.updated`; brakowało tylko warunku dostawcy. Odebrał po cztery inne komunikaty z obu źródeł, bez błędnego JSON, błędnego schematu, `session.created` ani zdarzenia błędu. W czasie zamykania także nie pojawiło się późne potwierdzenie startu. Osiem pozostałych komunikatów jest policzonych, bez zapisywania ich treści. Obie sesje zamknęły się kompletnie, bez audio po Stop; podano 0 próbek, operator nie był użyty.

Nowy wynik zawęża diagnozę do braku potwierdzenia dostawcy w tym przebiegu, ale nie ustala jego przyczyny po stronie OpenAI ani nie dowodzi, że konto odrzuca dwie sesje. Refaktor naprawia odtworzone błędy aplikacji i poprawia dowody. Niezawodność rzeczywistego przygotowania dwóch kierunków nadal wymaga rozwiązania; nie zwiększono limitu, nie pominięto potwierdzenia i nie dodano automatycznego ponawiania.

Końcowa kontrola konfiguracji nie wykazała rozgałęzienia transportu zależnego od kierunku. Oba kierunki mają ten sam model, głos, rolę początkowej wiadomości i strukturę żądania; różnią się językami i przykładami. Używany runtime nie wysyła `allowed_server_events`, a oba natywne peery rejestrują ten sam kanał przed SDP. [Konstrukcja inicjalizacji przypiętego Codex](https://github.com/openai/codex/blob/d27764b82f7118f674371e6d6e76271d9d606edb/codex-rs/codex-api/src/endpoint/realtime_websocket/methods_frameless_bidi.rs) nie daje podstaw do dodania ręcznego `session.start` ani zastąpienia `initial_items` nowszym publicznym kontraktem. Katalog promptów z faktycznie zainstalowanego symulatora i builda odpowiada odczytanemu źródłu, SHA-256 `7d86494b8da0334c54fd1a64cb4e046b2c4136ebcc00c92475b03e3bb4e46f9a`.

Pozostałe rozpoznanie powinno rozdzielić ograniczony agregat `Other` na stałe, znane kategorie zdarzeń oraz skorelować ich czasy z licznikami natywnego pacera ciszy. To propozycja następnego eksperymentu, niewdrożona i niewykonana w tym odbiorze. Same istniejące liczniki nie pozwalają uznać brakującego potwierdzenia za awarię konkretnej strony ani bezpiecznie zmienić protokołu.
