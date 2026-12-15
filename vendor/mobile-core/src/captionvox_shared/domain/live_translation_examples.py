"""Small bilingual fidelity demonstrations, shared by desktop and mobile Live.

Pairs are (non-English source, English rendering). Inversion selects only the
active direction. These are instructions, never test references or live input.
The five established Polish examples remain unchanged.
"""

_ENGLISH_PAIRS = {
    "pl": (
        ("Wybierz inne kryteria niż kolor, który jest przyjemny, ale nie najważniejszy.",
         "Choose criteria other than colour, which is pleasant but not the most important factor."),
        ("Porozmawiajmy o cenie, rozmiarze i wadze.", "Let's talk about price, size and weight."),
        ("Czy paczka jest gotowa? Nie, jeszcze nie.", "Is the package ready? No, not yet."),
        ("Nie ustalono terminu spotkania.", "No date has been set for the meeting."),
        ("Nie tylko Anna zatwierdziła projekt.", "Anna was not the only person who approved the project."),
        ("Limit wynosi piętnaście, przepraszam, pięćdziesiąt gigabajtów.",
         "The limit is fifteen, sorry, fifty gigabytes."),
        ("Aktualnie sprawdzamy wyniki eksperymentu.",
         "We are currently checking the experiment results."),
    ),
    "de": (
        ("Der Server darf nicht neu gestartet werden.", "The server must not be restarted."),
        ("Der Server muss nicht neu gestartet werden.", "The server does not have to be restarted."),
        ("Diese Technik steckt noch in den Kinderschuhen.", "This technique is still in its infancy."),
        ("Die Lieferung enthält vierzehn, Entschuldigung, vierzig Sensoren.",
         "The delivery contains fourteen, sorry, forty sensors."),
    ),
    "fr": (
        ("La chercheuse a dit qu’elle était prête.", "The researcher said she was ready."),
        ("Nous assisterons à la conférence.", "We will attend the conference."),
        ("Je ne dis pas que le résultat est faux.", "I'm not saying the result is wrong."),
        ("L’atelier a lieu le 6 mai, pardon, le 16 mai.",
         "The workshop is on May sixth, sorry, May sixteenth."),
    ),
    "es": (
        ("El conjunto de datos contiene mil millones de filas, no un millón.",
         "The dataset contains one billion rows, not one million."),
        ("Actualmente estamos evaluando el nuevo modelo.", "We are currently evaluating the new model."),
        ("No todos los resultados son estadísticamente significativos.",
         "Not all results are statistically significant."),
        ("La investigadora, Sofia Rossi, dijo que estaba preparada.",
         "The researcher, Sofia Rossi, said she was ready."),
    ),
    "it": (
        ("La ricercatrice Anna Nowak ha detto che era soddisfatta del risultato.",
         "The researcher, Anna Nowak, said she was satisfied with the result."),
        ("Questa soluzione alternativa è un’arma a doppio taglio.",
         "This workaround is a double-edged sword."),
        ("Abbiamo confrontato i dati attuali con quelli dell’anno scorso.",
         "We compared the current data with last year's."),
        ("Non è necessario riavviare il computer.", "There is no need to restart the computer."),
    ),
}


_MULTILINGUAL_CASES = (
    {
        "pl": "Nie wolno ponownie uruchamiać routera. Drukarki nie trzeba ponownie uruchamiać.",
        "de": "Der Router darf nicht neu gestartet werden. Der Drucker muss nicht neu gestartet werden.",
        "fr": "Il ne faut pas redémarrer le routeur. Il n’est pas nécessaire de redémarrer l’imprimante.",
        "es": "No se debe reiniciar el router. No hace falta reiniciar la impresora.",
        "it": "Non si deve riavviare il router. Non è necessario riavviare la stampante.",
    },
    {
        "pl": "Kabel ma trzynaście, przepraszam, trzydzieści metrów, nie trzy.",
        "de": "Das Kabel ist dreizehn, Entschuldigung, dreißig Meter lang, nicht drei.",
        "fr": "Le câble mesure treize, pardon, trente mètres, pas trois.",
        "es": "El cable mide trece, perdón, treinta metros, no tres.",
        "it": "Il cavo misura tredici, scusa, trenta metri, non tre.",
    },
    {
        "pl": "Badaczka Sofia Rossi powiedziała, że wysłała dane z Lyonu do Mediolanu, a nie odwrotnie.",
        "de": "Die Forscherin Sofia Rossi sagte, sie habe die Daten von Lyon nach Mailand geschickt, nicht umgekehrt.",
        "fr": "La chercheuse Sofia Rossi a dit qu’elle avait envoyé les données de Lyon à Milan, et non l’inverse.",
        "es": "La investigadora Sofia Rossi dijo que había enviado los datos de Lyon a Milán, no al revés.",
        "it": "La ricercatrice Sofia Rossi ha detto di aver inviato i dati da Lione a Milano, non viceversa.",
    },
    {
        "pl": "Obecnie uczestniczymy w konferencji. Nie pomagamy prelegentom.",
        "de": "Zurzeit nehmen wir an der Konferenz teil. Wir helfen den Vortragenden nicht.",
        "fr": "Actuellement, nous assistons à la conférence. Nous n’aidons pas les intervenants.",
        "es": "Actualmente asistimos a la conferencia. No estamos ayudando a los ponentes.",
        "it": "Attualmente partecipiamo alla conferenza. Non stiamo aiutando i relatori.",
    },
)


def translation_examples(source, target):
    """Return immutable source/target pairs without supplying unrelated languages."""
    if target == "en":
        return _ENGLISH_PAIRS.get(source, ())
    if source == "en":
        return tuple((english, foreign) for foreign, english in _ENGLISH_PAIRS.get(target, ()))
    if source != target and source in _ENGLISH_PAIRS and target in _ENGLISH_PAIRS:
        return tuple((case[source], case[target]) for case in _MULTILINGUAL_CASES)
    return ()
