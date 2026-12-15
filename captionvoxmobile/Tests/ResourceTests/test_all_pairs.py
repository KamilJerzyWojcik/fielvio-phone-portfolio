"""Every mobile source can reach every different mobile target, with scoped examples."""
import importlib.util
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT.parent / 'vendor/mobile-core/src'))
from captionvox_shared.domain.live_translation_examples import translation_examples

spec = importlib.util.spec_from_file_location('all_pairs_export', ROOT/'scripts/generate_resources.py')
generator = importlib.util.module_from_spec(spec); spec.loader.exec_module(generator)


class AllPairTranslationTests(unittest.TestCase):
    def test_all_thirty_pairs_have_examples_and_exported_prompts_in_both_styles(self):
        codes = {'en', 'pl', 'de', 'fr', 'es', 'it'}
        expected = {(s, t) for s in codes for t in codes if s != t}
        exported = json.loads(generator.resources()['prompts.json'])
        for mode in ('lector',):
            for style in ('calm', 'neutral'):
                rows = [r for r in exported['specs'] if r['mode'] == mode and r['voiceStyle'] == style]
                self.assertEqual({(r['sourceLanguage'], r['targetLanguage']) for r in rows}, expected)
                for row in rows:
                    examples = translation_examples(row['sourceLanguage'], row['targetLanguage'])
                    self.assertGreaterEqual(len(examples), 4)
                    for source, target in examples:
                        self.assertIn(source, row['prompt']); self.assertIn(target, row['prompt'])
                        self.assertNotIn(source, row['initialItems'][0]['text'])




if __name__ == '__main__': unittest.main()
