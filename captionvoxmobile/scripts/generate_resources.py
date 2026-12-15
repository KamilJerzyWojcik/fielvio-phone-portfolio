#!/usr/bin/env python3
"""Export mobile resources from CaptionVox's shared product data.

Python runs only on the developer's Mac. The iOS app receives JSON resources and
has no Python interpreter or copied prompt policy implementation.
"""
import argparse
import hashlib
import json
import math
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from localization_contract import validate_catalog
from project_paths import MOBILE_ROOT as ROOT, SHARED_ROOT, SHARED_SOURCE_ROOT
sys.dont_write_bytecode = True


def encoded(value):
    return (json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2) + '\n').encode()


def load_mobile_audio_capacity(runtime, config_path):
    """Read the mobile FIFO capacity, not a playback/startup prefill delay."""
    policy = json.loads(config_path.read_text())
    if not isinstance(policy, dict) or set(policy) != {'maximum_input_seconds'}:
        raise ValueError('Mobile audio policy must contain only maximum_input_seconds')
    values = {'maximum_input_seconds': policy['maximum_input_seconds'],
              'frame_ms': runtime['frame_ms'],
              'maximum_input_age_seconds': runtime['maximum_input_age_seconds']}
    for name, value in values.items():
        try:
            valid = type(value) in (int, float) and math.isfinite(value) and value > 0
        except OverflowError:
            valid = False
        if not valid:
            raise ValueError(f'Audio input {name} must be a finite positive number')
    capacity = policy['maximum_input_seconds']
    if capacity < runtime['frame_ms'] / 1000 or capacity > runtime['maximum_input_age_seconds']:
        raise ValueError('Mobile audio capacity must hold at least one frame and not exceed maximum input age')
    return capacity


def load_mobile_languages(catalog, config_path):
    """Project mobile capabilities without owning a second metadata registry."""
    policy = json.loads(config_path.read_text())
    if not isinstance(policy, dict) or set(policy) != {'supportedCodes'}:
        raise ValueError('Mobile language policy must contain only supportedCodes')
    requested = policy['supportedCodes']
    if (not isinstance(requested, list) or len(requested) < 2
            or any(not isinstance(code, str) for code in requested)
            or len(set(requested)) != len(requested)):
        raise ValueError('Mobile supportedCodes must contain at least two unique language codes')
    codes = {entry['code'] for entry in catalog['languages']}
    if not set(requested).issubset(codes) or catalog['translationAnchor'] not in requested:
        raise ValueError('Mobile languages must exist in the shared registry and include its translation anchor')
    return {
        'schemaVersion': catalog['schemaVersion'],
        'translationAnchor': catalog['translationAnchor'],
        'languages': [{key: entry[key] for key in ('code', 'nativeName')}
                      for entry in catalog['languages'] if entry['code'] in requested],
    }


def resources():
    catalog_path = SHARED_ROOT / 'resources/languages.json'
    catalog = json.loads(catalog_path.read_text())
    codes = [entry['code'] for entry in catalog['languages']]
    if len(codes) != len(set(codes)) or catalog['translationAnchor'] not in codes:
        raise ValueError('Invalid authoritative language catalog')
    mobile_languages_path = ROOT / 'config/languages.json'
    mobile_catalog = load_mobile_languages(catalog, mobile_languages_path)
    codes = [entry['code'] for entry in mobile_catalog['languages']]
    source = json.loads((ROOT / 'Resources/Localizable.xcstrings').read_text())
    validate_catalog(source, codes)
    sys.path.insert(0, str(SHARED_SOURCE_ROOT))
    from captionvox_shared.domain.languages import BY_CODE, validate_language_pair
    from captionvox_shared.domain.prompt_policy import PROMPT_POLICY_REVISION
    from captionvox_shared.infrastructure.live_prompt import LiveSpec, render_topic_context
    # Refuse stale generated shared language data instead of silently diverging.
    if {key: value['name'] for key, value in BY_CODE.items()} != {
            entry['code']: entry['name'] for entry in catalog['languages']}:
        raise ValueError('Regenerate the shared language data before the mobile export')
    runtime = json.loads((SHARED_ROOT / 'config/runtime.json').read_text())
    mobile_audio_path = ROOT / 'config/audio-input.json'
    mobile_capacity = load_mobile_audio_capacity(runtime, mobile_audio_path)
    pairs = [(source, target) for source in codes for target in codes if source != target]
    specs = []
    for style in ('calm', 'neutral'):
        for source, target in pairs:
            mode = 'lector'
            validate_language_pair(source, target)
            spec = LiveSpec(mode, source, target, 'null', runtime['live_model'],
                            runtime['live_voice'], style)
            specs.append({
                'mode': mode, 'sourceLanguage': source, 'targetLanguage': target,
                'voiceStyle': style, 'prompt': spec.prompt,
                'baseInstructions': spec.base_instructions,
                'initialItems': spec.initial_items,
                'configuration': spec.configuration,
            })
    inputs = [catalog_path, SHARED_ROOT / 'config/runtime.json',
              SHARED_ROOT / 'src/captionvox_shared/domain/languages.py',
              SHARED_ROOT / 'src/captionvox_shared/infrastructure/live_prompt.py',
              SHARED_ROOT / 'src/captionvox_shared/domain/live_prompt_templates.py',
              SHARED_ROOT / 'src/captionvox_shared/domain/live_translation_examples.py',
              SHARED_ROOT / 'src/captionvox_shared/domain/prompt_policy.py',
              SHARED_ROOT / 'src/captionvox_shared/domain/prompt_catalog.py']
    provenance = {str(path.relative_to(SHARED_ROOT)): hashlib.sha256(path.read_bytes()).hexdigest()
                  for path in inputs}
    context_token = "__CAPTIONVOX_TOPIC_JSON__"
    before_json, after_json = render_topic_context(context_token).split(context_token)
    prompts = {
        'schemaVersion': 1, 'policyRevision': PROMPT_POLICY_REVISION,
        'topicContext': {'absent': render_topic_context('null'),
                         'beforeJSON': before_json, 'afterJSON': after_json},
        'defaults': {'model': runtime['live_model'], 'voice': runtime['live_voice'], 'voiceStyle': 'calm'},
        'input': {'sampleRate': runtime['sample_rate'], 'frameMs': runtime['frame_ms'],
                  'maximumInputSeconds': mobile_capacity,
                  'maximumInputAgeSeconds': runtime['maximum_input_age_seconds']},
        'sources': provenance,
        'mobileSources': {str(path.relative_to(ROOT)): hashlib.sha256(path.read_bytes()).hexdigest()
                          for path in (mobile_audio_path, mobile_languages_path)},
        'specs': specs,
    }
    return {'languages.json': encoded(mobile_catalog), 'prompts.json': encoded(prompts)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='Refuse missing or stale generated resources')
    parser.add_argument('--output', type=Path, default=ROOT / 'Resources/Generated')
    args = parser.parse_args()
    expected = resources()
    if args.check:
        stale = [name for name, data in expected.items()
                 if not (args.output / name).is_file() or (args.output / name).read_bytes() != data]
        if stale:
            raise SystemExit('Missing or stale mobile resources: ' + ', '.join(stale))
        print(f"PASS: mobile language projection, all UI translations and {len(json.loads(expected['prompts.json'])['specs'])} prompt variants match")
        return
    args.output.mkdir(parents=True, exist_ok=True)
    for name, data in expected.items():
        (args.output / name).write_bytes(data)
    print(f'Generated {len(expected)} mobile resource files from the authoritative CaptionVox data')


if __name__ == '__main__':
    main()
