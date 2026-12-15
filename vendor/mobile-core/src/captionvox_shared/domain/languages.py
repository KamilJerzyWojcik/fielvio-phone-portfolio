"""Language selection and metadata; historical tags are read without validation."""
import re
from ._language_catalog import LANGUAGES, TRANSLATION_ANCHOR

BY_CODE = {row['code']: row for row in LANGUAGES}
LANGUAGE_CODES = frozenset(BY_CODE)
SOURCE_LANGUAGES = LANGUAGE_CODES | {'auto'}


def language_tag(value):
    if not isinstance(value, str) or len(value) > 35 or not re.fullmatch(r'[A-Za-z]{2,3}(?:[-_][A-Za-z0-9]{2,8})*', value):
        raise ValueError('Invalid language tag')
    return value.replace('_', '-').lower()


def normalize_language(value, *, allow_auto=False, preserve_region=False):
    if allow_auto and value == 'auto':
        return value
    tag = language_tag(value)
    base = tag.split('-')[0]
    if base not in LANGUAGE_CODES:
        raise ValueError('Unsupported language: ' + value)
    return tag if preserve_region else base


def language_name(value):
    return BY_CODE[normalize_language(value)]['name']


class UnsupportedTranslationPair(ValueError):
    def __init__(self):
        super().__init__('Choose a language to translate from English or into English.')


def validate_language_pair(source, target, *, preserve_region=False):
    """Validate distinct supported languages independently of product routing."""
    source = normalize_language(source, preserve_region=preserve_region)
    target = normalize_language(target)
    if source.split('-')[0] == target:
        raise UnsupportedTranslationPair()
    return source, target


def validate_translation_pair(source, target, *, preserve_region=False):
    source, target = validate_language_pair(source, target, preserve_region=preserve_region)
    if (source.split('-')[0] == TRANSLATION_ANCHOR) == (target == TRANSLATION_ANCHOR):
        raise UnsupportedTranslationPair()
    return source, target


def numeric_convention(value):
    tag = normalize_language(value, preserve_region=True)
    row = BY_CODE[tag.split('-')[0]]
    # Explicit regional evidence overrides the language's conventional notation.
    if tag in ('de-ch', 'fr-ch', 'it-ch'):
        return '.', "'"
    if tag in ('es-mx', 'es-us'):
        return '.', ','
    return row['decimal'], row['grouping']


def preview_text(language):
    return BY_CODE[normalize_language(language)]['preview']
