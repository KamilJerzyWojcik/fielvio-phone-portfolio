"""The mobile capability projection must close UI, prompts and packaged resources together."""
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SUPPORTED = ['en', 'pl', 'de', 'fr', 'es', 'it']
REMOVED = {'pt', 'nl', 'cs', 'uk', 'ro'}


def module(name, filename):
    spec = importlib.util.spec_from_file_location(name, ROOT / 'scripts' / filename)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


generator = module('mobile_language_resources', 'generate_resources.py')
project = module('mobile_language_project', 'generate_project.py')


class MobileLanguageProjectionTests(unittest.TestCase):
    def test_export_projects_six_languages_without_changing_its_vendored_source_catalog(self):
        path = ROOT.parent / 'vendor/mobile-core/resources/languages.json'
        before = path.read_bytes()
        source_catalog = json.loads(before)
        exported = json.loads(generator.resources()['languages.json'])
        self.assertEqual([entry['code'] for entry in exported['languages']], SUPPORTED)
        self.assertEqual(exported['translationAnchor'], source_catalog['translationAnchor'])
        self.assertEqual(exported['languages'], [
            {key: row[key] for key in ('code', 'nativeName')}
            for row in source_catalog['languages'] if row['code'] in SUPPORTED
        ])
        self.assertTrue(REMOVED.issubset({entry['code'] for entry in source_catalog['languages']}))
        self.assertEqual(path.read_bytes(), before)

    def test_generated_prompts_cover_exactly_thirty_directions_in_two_styles(self):
        exported = json.loads(generator.resources()['prompts.json'])
        specs = exported['specs']
        self.assertEqual(len(specs), 60)
        self.assertEqual({row["mode"] for row in specs}, {"lector"})
        expected_pairs = {(source, target) for source in SUPPORTED for target in SUPPORTED if source != target}
        for style in ('calm', 'neutral'):
            choices = [row for row in specs if row['mode'] == 'lector' and row['voiceStyle'] == style]
            self.assertEqual({(row['sourceLanguage'], row['targetLanguage']) for row in choices}, expected_pairs)
            self.assertEqual(len(choices), len(expected_pairs))
        path = ROOT / 'config/languages.json'
        self.assertEqual(exported['mobileSources']['config/languages.json'], hashlib.sha256(path.read_bytes()).hexdigest())

    def test_every_published_ui_key_has_only_the_mobile_localizations(self):
        catalog = json.loads((ROOT / 'Resources/Localizable.xcstrings').read_text())
        self.assertEqual(catalog['sourceLanguage'], 'en')
        self.assertTrue(catalog['strings'])
        for key, entry in catalog['strings'].items():
            self.assertEqual(set(entry['localizations']), set(SUPPORTED), key)
            self.assertTrue(all(value['stringUnit']['value'].strip() for value in entry['localizations'].values()), key)



    def test_privacy_generation_removes_old_languages_without_removing_other_files(self):
        catalog = json.loads((ROOT / 'Resources/Localizable.xcstrings').read_text())
        languages = [{'code': code} for code in SUPPORTED]
        with tempfile.TemporaryDirectory() as directory:
            privacy = Path(directory)
            for code in REMOVED:
                folder = privacy / f'{code}.lproj'
                folder.mkdir()
                (folder / 'InfoPlist.strings').write_text('old generated description')
            (privacy / 'notes.txt').write_text('preserve unrelated file')
            paths = project.write_privacy_localizations(catalog, languages, privacy)
            self.assertEqual({path.parent.name for _, path in paths}, {f'{code}.lproj' for code in SUPPORTED})
            self.assertEqual({path.name for path in privacy.glob('*.lproj')}, {f'{code}.lproj' for code in SUPPORTED})
            self.assertEqual((privacy / 'notes.txt').read_text(), 'preserve unrelated file')
            for code, path in paths:
                with self.subTest(language=code):
                    expected = catalog['strings']['mobile.callsMicrophoneExplanation']['localizations'][code]['stringUnit']['value']
                    result = subprocess.run(['/usr/bin/plutil', '-convert', 'json', '-o', '-', str(path)],
                                            capture_output=True, text=True, check=True)
                    self.assertEqual(json.loads(result.stdout), {'NSMicrophoneUsageDescription': expected})


if __name__ == '__main__':
    unittest.main()
