# FielvioPhone na iPhone’a

FielvioPhone obsługuje wychodzące rozmowy Telnyx z dwukierunkowym tłumaczeniem głosu. Ekran rozmów otwiera się po sprawdzeniu dostępu do ChatGPT i usługi rozmów. Numer rozmówcy można wpisać, wkleić w formacie międzynarodowym lub wybrać z lokalnych kontaktów. Każda strona ma osobno wybrany język spośród angielskiego, polskiego, niemieckiego, francuskiego, hiszpańskiego i włoskiego.

## Pierwsze uruchomienie i powrót

1. Zaloguj się przez ChatGPT. Aplikacja przechodzi do kroku Telnyx po potwierdzeniu logowania.
2. Wybierz **Przejdź do Telnyx** i zatwierdź dostęp na stronie Telnyx. Aplikacja sprawdzi, czy konto ma dostęp do numeru przypisanego do tej instalacji.
3. Dotknij numeru wychodzącego. Po potwierdzeniu numeru i sprawdzeniu bramki otworzy się ekran rozmów. Wariant z ręczną konfiguracją bramki otwiera ten ekran po sprawdzeniu podanego adresu i kodu dostępu.

Przy kolejnych otwarciach aplikacja sprawdza zapisane logowanie ChatGPT i dostęp do bramki. Jeśli wcześniejszy dostęp jest jeszcze ważny, ekran rozmów pozostaje widoczny, a akcja dzwonienia jest chwilowo wyłączona. Bramka v1 wydaje podpisany dostęp na maksymalnie godzinę i po jego wygaśnięciu aplikacja ponownie prosi o połączenie z Telnyx. Bramka v2 pozwala odnowić dostęp, jeśli Telnyx wydał token odświeżania. Aplikacja prosi o odnowienie po wygaśnięciu dostępu lub gdy pozostało nie więcej niż pięć minut. W trakcie rozmowy sprawdzenie czeka do jej zakończenia. Przy chwilowym błędzie sieci zapisane połączenie można sprawdzić ponownie. Po cofnięciu zgody lub wygaśnięciu połączenia bez możliwości odnowienia pojawia się krok Telnyx.

## Rozmowa

1. Wybierz numer, języki oraz opcjonalny kontekst, na przykład pisownię nazwy produktu.
2. Poinformuj rozmówcę o tłumaczeniu AI. Przed uruchomieniem aplikacja pokazuje z jakich usług skorzysta i gdzie przekaże dźwięk. Po potwierdzeniu porównuje wybrany numer z opcjonalnym numerem tego iPhone’a zapisanym w Opcjach. Przy zgodności pokazuje ostrzeżenie przed otwarciem mikrofonu i połączeniem z bramką. Przy dostępnościowym rozmiarze tekstu ostrzeżenie otwiera przycisk obok akcji połączenia.
3. Aplikacja przygotowuje mikrofon i obie sesje tłumaczenia, a następnie prosi bramkę o połączenie. Od rozpoczęcia dzwonienia w słuchawce osoby dzwoniącej słychać lokalny sygnał. Milknie przy odebraniu, anulowaniu albo zakończeniu próby. Zgodna bramka przekazuje odebranie osobno od gotowości audio. Starsza bramka przekazuje gotowość rozmowy po obu zdarzeniach. Mikrofon i rozmowa zaczynają przesyłać dźwięk po gotowości strumienia.
4. Każda strona słyszy lektora i ustawioną część oryginalnej wypowiedzi. Pożegnanie jest tłumaczone jak każda inna wypowiedź. Gdy tłumaczenie w jednym kierunku się przerwie, rozmowa trwa dalej z ustawioną głośnością oryginału, a sprawny kierunek nadal tłumaczy. Aplikacja od razu rozpoczyna jedną automatyczną próbę odzyskania danego kierunku. W trakcie próby przy czasie rozmowy widać wskaźnik „Odzyskiwanie tłumaczenia”, a przycisk „Zakończ” pozostaje dostępny. Wskaźnik znika po powrocie lektora. Jeśli tłumaczenie pozostaje niedostępne, możesz wybrać „Wznów tłumaczenie”. Podczas rozmowy możesz zmieniać głośność obu głosów.
5. Wyciszenie mikrofonu odcina lokalny głos i jego tłumaczenie. **Zakończ** natychmiast wstrzymuje dźwięk i zleca rozłączenie. Aplikacja osobno sprawdza zakończenie u operatora i zamknięcie audio na iPhonie. Spóźnione potwierdzenie operatora usuwa blokadę kolejnej rozmowy. Jeśli nie widać potwierdzenia, „Sprawdź status rozmowy” sprawdza poprzednią rozmowę.
6. Przy zgodnej bramce aplikacja próbuje wrócić do tej samej odebranej rozmowy po utracie sieci. Bramka zleca zakończenie po 60 sekundach ciągłego braku łączności z iPhonem. Błąd samego tłumaczenia lub strumienia do operatora nie uruchamia tego licznika. Obowiązuje granica rozmowy u operatora. Starszy protokół zachowuje swoje warunki do czasu aktualizacji obu stron.

## Powrót po błędzie

- Po odmowie dostępu do mikrofonu ekran rozmów otwiera ustawienia FielvioPhone w iOS. Po wygaśnięciu logowania do OpenAI akcja prowadzi do ekranu logowania po zamknięciu poprzedniej sesji.
- Diagnostyka odzyskiwania tłumaczenia zapisuje kierunek, kod błędu, wynik i czas próby.
- Odrzucony dostęp do usługi rozmów prowadzi do konfiguracji Telnyx lub kodu dostępu. Błędy sieci, urządzenia audio, numeru i limitu czasu mają własne komunikaty. Ponowne wybranie numeru wymaga potwierdzenia użytkownika.
- Gdy zakończenie rozmowy pozostaje niepotwierdzone, komunikat na ekranie rozmów otwiera szczegóły i prowadzi do ustawień usługi. Otwarcie ustawień nie usuwa blokady kolejnego połączenia.
- Anulowanie lub zamknięcie ekranu konfiguracji przerywa bieżącą próbę. Spóźniona odpowiedź nie zmienia zapisanej konfiguracji. Okno logowania Telnyx ma dwie minuty na odpowiedź i po upływie tego czasu wyświetla możliwość ponowienia.

## Ustawienia i dane

- W Opcjach wybierasz głos, język interfejsu i otwierasz konfigurację bramki. W polu **Numer tego iPhone’a** możesz zapisać numer z kodem kraju albo usunąć go, zapisując puste pole. Aplikacja używa go lokalnie do porównania po naciśnięciu „Zadzwoń”. Baner kontaktu prowadzi do [fielvio.pl](https://fielvio.pl/).
- Instalacja skonfigurowana do OAuth pokazuje numer wychodzący dostępny w dedykowanej bramce. Odłączenie blokuje nowe rozmowy, unieważnia połączenie z bramką i usuwa zapisany dostęp. Bramka może przechowywać zaszyfrowany token odświeżania Telnyx. Usuwa go po odłączeniu, cofnięciu dostępu lub 30 dniach od ostatniego udanego zatwierdzenia albo odnowienia. Telefon zapisuje klucz dostępu do bramki w pęku kluczy.
- Kontakty i konteksty pozostają na urządzeniu. Jeśli wybierzesz kontekst, jego opis trafia do OpenAI jako wskazówka tłumaczenia. Numer wybranego rozmówcy jest przekazywany do bramki i Telnyx.
- Przycisk Wstecz na liście języków kontaktu wraca do formularza i zachowuje szkic bez zmiany języka.
- Przed wylogowaniem podczas odebranej rozmowy użyj przycisku **Zakończ**. Ustawienia, kontakty, konteksty i niezależny dostęp do bramki pozostają po wylogowaniu. Osobna aplikacja FielvioPhone wymaga własnego logowania, a dane poprzedniej aplikacji nie przenoszą się automatycznie.
- Wbudowana polityka prywatności opisuje mikrofon, OpenAI, bramkę, Telnyx i kontrolę użytkownika. Pomoc jest w [instrukcji użytkownika](docs/USER-FLOW.md).
- Dziennik `CallingSetup` zapisuje etap konfiguracji usługi, wynik i czas wykonania. Pomija numery telefonu, treść rozmów i dane logowania.
- Po zakończeniu próby lokalny dziennik systemowy zapisuje liczniki obu kierunków w kategorii `call-audio-diagnostics`. Obejmują one wejście mikrofonu i rozmówcy, przekazanie do modelu, wyjście dekodera, miks, wysyłkę do bramki, poziomy głośności i użycie wyciszenia. Wpisy `input`, `decoder` i `mix` podają kolejno liczbę ramek, liczbę próbek, liczbę ramek powyżej progu i najwyższy poziom sygnału w PCM16. Bramka z obsługą diagnostyki dołącza liczbę odebranych i przekazanych ramek oraz liczbę ramek powyżej progu. Dziennik nie zawiera nagrań, transkrypcji, numerów, kontekstu ani danych logowania.

## Zakres kontroli

Testy symulatora sprawdzają interfejs i kontrolowane punkty integracji. Testy bramki używają symulowanego operatora. Odbiór na fizycznym iPhonie wymaga rzeczywistego zestawienia połączenia za zgodą uczestników, sprawdzenia obu kierunków, wyciszenia oraz zakończenia u operatora. Próby poprzedniego wydania są w [historycznym raporcie CaptionVox](docs/CALLING-2026-11-11.md).

## Publiczna strona produktu

Strona i pełna polityka prywatności FielvioPhone są dostępne pod adresem https://fielviophone.fielvio.pl/. Odnośnik w aplikacji wybiera dokument zgodny z językiem interfejsu.
