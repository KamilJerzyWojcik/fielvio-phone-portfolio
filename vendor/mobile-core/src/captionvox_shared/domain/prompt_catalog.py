"""Editable product instructions. Prompt data is substituted once, after validation."""
from functools import cache
import re
from types import MappingProxyType

MAX_PROMPT_LENGTH = 24000
_TOKEN = re.compile(r'\{\{([A-Za-z][A-Za-z0-9_]*)\}\}')


class PromptError(ValueError):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


@cache
def templates():
    from .live_prompt_templates import LIVE_TEMPLATES
    from .text_prompt_templates import TEXT_TEMPLATES
    if LIVE_TEMPLATES.keys() & TEXT_TEMPLATES.keys():
        raise RuntimeError('Duplicate prompt identifier')
    return MappingProxyType({**LIVE_TEMPLATES, **TEXT_TEMPLATES})


def default_prompt(identifier):
    if not isinstance(identifier, str) or identifier not in templates():
        raise PromptError('PROMPT_UNKNOWN', 'Unknown prompt')
    return templates()[identifier]


def token_names(text):
    rest = _TOKEN.sub('', text)
    if '{{' in rest or '}}' in rest:
        raise PromptError('PROMPT_TOKENS', 'Invalid placeholder syntax')
    return list(dict.fromkeys(_TOKEN.findall(text)))


def validate_prompt(identifier, text):
    default = default_prompt(identifier)
    if not isinstance(text, str) or not text.strip():
        raise PromptError('PROMPT_EMPTY', 'Enter prompt text')
    if len(text) > MAX_PROMPT_LENGTH:
        raise PromptError('PROMPT_TOO_LONG', 'Prompt exceeds character limit')
    if set(token_names(text)) != set(token_names(default)):
        raise PromptError('PROMPT_TOKENS', 'Keep all required placeholders')
    try:
        text.encode('utf-8')
    except UnicodeEncodeError:
        raise PromptError('PROMPT_STORAGE', 'Invalid Unicode in prompt') from None
    return text


def render_prompt(identifier, values=None, *, overrides=None):
    default = default_prompt(identifier)
    text = default if not overrides or identifier not in overrides else validate_prompt(identifier, overrides[identifier])
    values = {} if values is None else values
    if set(values) != set(token_names(default)) or any(not isinstance(v, str) for v in values.values()):
        raise ValueError(f'Incorrect template data for {identifier}')
    return _TOKEN.sub(lambda match: values[match.group(1)], text)


def prompt_catalog(overrides):
    return [{'id': key, 'defaultText': default, 'text': overrides.get(key, default),
             'customized': key in overrides and overrides[key] != default, 'tokens': token_names(default)}
            for key, default in templates().items()]
