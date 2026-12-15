"""One complete, closed transcript and conservative correction policy."""
from collections import Counter
from dataclasses import dataclass
import json
import re
from .context import validate_optional_context
from .languages import normalize_language
from .prompt_policy import source_instruction
from .prompt_catalog import render_prompt

MODEL = "gpt-6.1-sol"
EFFORT = "high"
TIER = "priority"
MAX_TRANSCRIPT_CHARACTERS = 200_000


def validate_text_model(value):
    if not isinstance(value, str) or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._:-]{0,127}', value):
        raise ValueError('Invalid text model identifier')
    return value


def client_configuration(client):
    value = getattr(client, 'configuration', None)
    if not isinstance(value, dict) or set(value) != {'model', 'effort', 'tier'}:
        raise ValueError('Invalid text client configuration')
    validate_text_model(value['model'])
    if value['effort'] != EFFORT or value['tier'] != TIER:
        raise ValueError('Unsupported text effort or service tier')
    return dict(value)


def correction_instructions(source_language=None, *, prompt_overrides=None):
    return render_prompt('transcript.correction', {'source_instruction': source_instruction(source_language)},
                         overrides=prompt_overrides)


def _string(value, key, maximum):
    item = value.get(key)
    if not isinstance(item, str) or not item.strip() or len(item) > maximum:
        raise ValueError(f"Invalid {key} (limit {maximum} characters)")
    return item


@dataclass(frozen=True)
class TranscriptRequest:
    id: str
    session_id: str
    text: str
    context: dict | None
    model: str = MODEL
    effort: str = EFFORT
    source_language: str | None = None

    @classmethod
    def parse(cls, value):
        if not isinstance(value, dict) or value.get("op") != "correct_transcript":
            raise ValueError("Expected a whole-transcript correction request")
        model = validate_text_model(value.get('model'))
        if value.get("effort") != EFFORT:
            raise ValueError("Only high reasoning effort is supported")
        if "context" not in value:
            raise ValueError("An explicit context object or null is required")
        context = validate_optional_context(value["context"])
        language = value.get('sourceLanguage')
        if language is not None:
            language = normalize_language(language, allow_auto=True, preserve_region=True)
        return cls(_string(value, "id", 100), _string(value, "sessionId", 100),
                   _string(value, "text", MAX_TRANSCRIPT_CHARACTERS),
                   context, model, EFFORT, language)

    def prompt(self):
        return json.dumps({"context": self.context, "transcript": self.text,
                           "source_language": self.source_language}, ensure_ascii=False)


_NEGATIONS = {
    'en': r"not|no|never|nobody|nothing|neither|nor|cannot|\w+n['’]t",
    'pl': r'nie|nigdy|nikt|nic|żad\w*|bez',
    'de': r'nicht|nie|niemals|niemand\w*|nichts|kein\w*|ohne',
    'fr': r"ne|n['’]|pas|jamais|rien|personne|aucun\w*|sans|ni",
    'es': r'no|nunca|jamás|nadie|nada|ning\w*|sin|ni',
    'it': r'non|mai|nessun\w*|niente|nulla|senza|né',
    'pt': r'não|nunca|jamais|ninguém|nada|nenhum\w*|sem|nem',
    'nl': r'niet|nooit|niemand|niets|geen|zonder',
    'cs': r'ne|nikdy|nikdo|nic|žádn\w*|bez|ne\w+',
    'uk': r'не|ні|ніколи|ніхто|ніщо|нічого|жод\w*|без',
    'ro': r'nu|nici|niciodată|nimeni|nimic|niciun\w*|fără',
}


def validate_correction(source, output, *, source_language=None):
    if not isinstance(output, str) or not output.strip():
        raise ValueError("Empty correction")
    output = output.strip()
    if output.startswith(("```", "{", "[")):
        raise ValueError("Correction must be plain transcript text")
    if not 0.70 <= len(output) / max(1, len(source.strip())) <= 1.35:
        raise ValueError("Correction changes too much text or is incomplete")
    numbers = lambda text: re.findall(r"\d+(?:[.,]\d+)*", text)
    if numbers(source) != numbers(output):
        raise ValueError("Correction changed numeric values")
    # A conservative lexical guard within a source language, not semantic proof
    # and never a cross-language count comparison.
    if source_language not in (None, 'auto'):
        language = normalize_language(source_language)
        pattern = r'(?<!\w)(?:' + _NEGATIONS[language] + r")(?:(?!\w)|(?<='))"
        negations = lambda text: Counter(re.findall(pattern, text.casefold().replace('’', "'")))
        if negations(source) != negations(output):
            raise ValueError('Correction changed source-language negation markers')
    return output
