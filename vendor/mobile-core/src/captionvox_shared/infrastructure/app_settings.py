"""Atomic local preferences. Credentials are owned by the separate CLI home."""
import copy
import json
import math
import os
from pathlib import Path
import re

from captionvox_shared.domain.transcript import MODEL, EFFORT, TIER
from captionvox_shared.domain.languages import LANGUAGE_CODES, SOURCE_LANGUAGES, TRANSLATION_ANCHOR
from .configuration import ROOT, RuntimeSettings
from .settings_files import settings_lock, write_settings_json

SCHEMA_VERSION = 2
MAX_SETTINGS_BYTES = 65536

class UnsupportedSettingsVersion(ValueError):
    """A document written by an incompatible client must remain untouched."""


PREFERENCE_ENUMS = {
    'live.audio.source': ('chrome', 'quickTime'),
    'live.captions.mode': ('captions', 'translated_captions'),
    'live.translation.source': LANGUAGE_CODES,
    'live.translation.target': LANGUAGE_CODES,
    'live.original.language': SOURCE_LANGUAGES,
    'app.locale': LANGUAGE_CODES,
    'workspaceTheme': ('light', 'dark'),
}
LEGACY_ENUMS = {key: value for key, value in PREFERENCE_ENUMS.items()
                if key not in {'live.translation.source', 'live.translation.target', 'app.locale'}}
LEGACY_ENUMS.update({'live.translation.direction': ('englishToPolish', 'polishToEnglish'),
                     'live.original.language': ('auto', 'pl', 'en')})
PREFERENCE_RANGES = {
    'live.original.volume': (0, 1), 'live.lector.volume': (0, 1),
    'captionFont': (18, 44), 'captionOpacity': (0.2, 1),
    'captionWidth': (1, 32768), 'captionPositionX': (0, 1), 'captionPositionY': (0, 1),
}


def validate_preferences(values, *, legacy=False):
    enums = LEGACY_ENUMS if legacy else PREFERENCE_ENUMS
    if not isinstance(values, dict) or set(values) - (enums.keys() | PREFERENCE_RANGES.keys() | {'live.context'}):
        raise ValueError('Nieobsługiwane ustawienie wyglądu lub sesji.')
    for key, value in values.items():
        if key in enums and (not isinstance(value, str) or value not in enums[key]):
            raise ValueError('Nieprawidłowa wartość preferencji: ' + key)
        if key in PREFERENCE_RANGES:
            low, high = PREFERENCE_RANGES[key]
            if type(value) not in (int, float) or not math.isfinite(value) or not low <= value <= high:
                raise ValueError('Preferencja poza zakresem: ' + key)
        if key == 'live.context' and (not isinstance(value, str) or len(value) > 256
                or value.startswith('pending:') or any(ord(character) < 32 for character in value)):
            raise ValueError('Nieprawidłowy identyfikator kontekstu.')
    return copy.deepcopy(values)


def _identifier(value, label):
    if not isinstance(value, str) or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._:-]{0,127}', value):
        raise ValueError('Nieprawidłowe ustawienie: ' + label + '.')
    return value


def default_settings():
    runtime = RuntimeSettings().values
    return {'schemaVersion': SCHEMA_VERSION, 'savePolicy': 'ask',
            'liveModel': runtime['live_model'], 'liveVoice': runtime['live_voice'],
            'textModel': MODEL, 'voiceStyle': 'calm', 'preferences': {}}


def validate_settings(values, *, legacy=False):
    if not isinstance(values, dict) or set(values) != set(default_settings()):
        raise ValueError('Nieprawidłowy format ustawień aplikacji.')
    if type(values['schemaVersion']) is not int or values['schemaVersion'] != (1 if legacy else SCHEMA_VERSION):
        raise ValueError('Nieobsługiwana wersja ustawień aplikacji.')
    if values['savePolicy'] not in ('ask', 'always', 'never'):
        raise ValueError('Nieprawidłowa zasada zapisu transkrypcji.')
    if values['liveModel'] != RuntimeSettings().values['live_model']:
        raise ValueError('Wybrany model nie obsługuje przypiętego połączenia Live.')
    _identifier(values['liveVoice'], 'głos')
    _identifier(values['textModel'], 'model tekstowy')
    if values['voiceStyle'] not in ('calm', 'neutral'):
        raise ValueError('Nieobsługiwany styl lektora.')
    values = copy.deepcopy(values)
    prefs = validate_preferences(values['preferences'], legacy=legacy)
    # Migrate the pair together and never infer its missing half from local machine state.
    source_key, target_key = 'live.translation.source', 'live.translation.target'
    if not legacy and (source_key in prefs or target_key in prefs):
        source, target = prefs.get(source_key), prefs.get(target_key)
        english = TRANSLATION_ANCHOR
        if source and source != english:
            pair = source, english
        elif target and target != english:
            pair = english, target
        elif target == english and source != english:
            pair = 'pl', english
        else:
            pair = english, 'pl'
        prefs[source_key], prefs[target_key] = pair
    values['preferences'] = prefs
    try: encoded = json.dumps(values, ensure_ascii=False, allow_nan=False).encode()
    except (ValueError, TypeError, UnicodeError):
        raise ValueError('Nieprawidłowe dane ustawień.') from None
    if len(encoded) > MAX_SETTINGS_BYTES: raise ValueError('Ustawienia przekraczają limit rozmiaru.')
    return values


def migrate_settings(values):
    """Upgrade a stored profile. New preference edits use the strict validator."""
    if isinstance(values, dict) and type(values.get('schemaVersion')) is int and values['schemaVersion'] not in (1, SCHEMA_VERSION):
        raise UnsupportedSettingsVersion('Unsupported settings document version')
    if not isinstance(values, dict) or values.get('schemaVersion') != 1:
        if isinstance(values, dict) and values.get('schemaVersion') == SCHEMA_VERSION and isinstance(values.get('preferences'), dict):
            values = {**values, 'preferences': _restore_retired_language(values['preferences'])}
        return validate_settings(values)
    result = validate_settings(values, legacy=True)
    preferences = result['preferences']
    customized = bool(preferences) or any(result[k] != v for k, v in default_settings().items()
                                          if k not in ('preferences', 'schemaVersion'))
    direction = preferences.pop('live.translation.direction', 'englishToPolish')
    source, target = ('pl', 'en') if direction == 'polishToEnglish' else ('en', 'pl')
    preferences.update({'live.translation.source': source, 'live.translation.target': target})
    if customized:
        preferences['app.locale'] = 'pl'
    result['schemaVersion'] = SCHEMA_VERSION
    return validate_settings(result)


def _restore_retired_language(preferences):
    # Only this previously supported code is migratable; malformed/unknown
    # records still fail validation instead of silently replacing user choices.
    prefs = dict(preferences)
    if prefs.get('app.locale') == 'sv':
        prefs['app.locale'] = 'en'
    if prefs.get('live.original.language') == 'sv':
        prefs['live.original.language'] = 'auto'
    source, target = 'live.translation.source', 'live.translation.target'
    if 'sv' in (prefs.get(source), prefs.get(target)):
        for key in (source, target):
            if prefs.get(key) == 'sv':
                del prefs[key]
        # Keep the surviving half. The normal pair restoration supplies its
        # partner; if neither half survived, use the standard initial direction.
        if source not in prefs and target not in prefs:
            prefs[source] = TRANSLATION_ANCHOR
    return prefs


class AppSettingsStore:
    def __init__(self, root=ROOT):
        self.root = Path(root).resolve()
        self.path = self.root / 'config/settings.json'

    def _read(self):
        if self.path.is_symlink() or self.path.parent.is_symlink():
            raise ValueError('Ustawienia nie mogą wskazywać na dowiązanie.')
        if not self.path.exists(): return default_settings()
        try:
            if self.path.stat().st_size > MAX_SETTINGS_BYTES: raise ValueError()
            return migrate_settings(json.loads(self.path.read_text()))
        except UnsupportedSettingsVersion:
            raise
        except (OSError, ValueError, UnicodeError):
            raise ValueError('Nie można odczytać ustawień. Zachowano istniejący plik.') from None

    def read(self):
        if not self.path.exists():
            return self._read()
        with settings_lock(self.path):
            values = self._read()
            if json.loads(self.path.read_bytes()) != values:
                self._write(values)
            return values

    def _write(self, values):
        validated = validate_settings(values)
        if self.path.is_symlink(): raise ValueError('Ustawienia są dowiązaniem.')
        if self.path.exists() and json.loads(self.path.read_bytes()).get('schemaVersion') == 1:
            backup = self.path.with_name('settings.v1.backup.json')
            # Preserve a verified rollback artifact once, without touching the original on failure.
            if not backup.exists():
                with backup.open('xb') as output:
                    os.chmod(backup, 0o600)
                    output.write(self.path.read_bytes()); output.flush(); os.fsync(output.fileno())
        write_settings_json(self.path, validated)
        return validated

    def update(self, patch):
        if not isinstance(patch, dict) or set(patch) - set(default_settings()):
            raise ValueError('Nieobsługiwane pole ustawień.')
        with settings_lock(self.path):
            values = self._read()
            values.update(copy.deepcopy(patch))
            return self._write(values)


def selected_text_configuration(store=None):
    values = (store or AppSettingsStore()).read()
    return {'model': values['textModel'], 'effort': EFFORT, 'tier': TIER}
