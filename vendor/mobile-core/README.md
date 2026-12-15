# Shared CaptionVox sources

Ten katalog zawiera źródła używane podczas budowania aplikacji, bez osobnej aplikacji desktopowej.

- `resources/languages.json`: katalog języków produktu; mobilny zakres wybiera `captionvoxmobile/config/languages.json`.
- `config/runtime.json`: parametry sesji i audio.
- `src/captionvox_shared/`: generator promptów, przykłady tłumaczeń i obsługujące je reguły. Python działa tylko podczas budowania.
- `native/`: wspólny interfejs audio C/C++, implementacja WebRTC i przypięta rewizja. Adapter iOS pozostaje w `captionvoxmobile/native/`.
- `runtime/`: pochodzenie przypiętego kodu oraz informacje o licencjach. Właściwa biblioteka Rust dla iOS jest w `captionvoxmobile/runtime/`.

Ścieżki konsumentów mają jednego właściciela: `captionvoxmobile/scripts/project_paths.py`. Nie twórz kopii katalogu języków ani promptów w widokach Swift. Historyczne nazwy w treści promptów i manifestach pochodzenia nie są ścieżkami aktywnego repozytorium; ich zmiana wymagałaby osobnej oceny zachowania lub pochodzenia.
