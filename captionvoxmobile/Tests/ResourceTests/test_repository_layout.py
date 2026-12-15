"""Exercise generators and native source staging from an isolated checkout."""
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]


class RepositoryLayoutIntegrationTests(unittest.TestCase):
    def test_clean_relocated_checkout_generates_mobile_resources(self):
        with tempfile.TemporaryDirectory(prefix='captionvox layout ') as directory:
            root = Path(directory)
            shutil.copytree(REPO / 'vendor/mobile-core', root / 'vendor/mobile-core', ignore=shutil.ignore_patterns('__pycache__'))
            mobile = root / 'captionvoxmobile'
            for name in ('scripts', 'config'):
                shutil.copytree(REPO / 'captionvoxmobile' / name, mobile / name,
                                ignore=shutil.ignore_patterns('__pycache__'))
            (mobile / 'Resources').mkdir()
            shutil.copy2(REPO / 'captionvoxmobile/Resources/Localizable.xcstrings',
                         mobile / 'Resources/Localizable.xcstrings')
            script = mobile / 'scripts/generate_resources.py'
            for flags in ([], ['--check']):
                subprocess.run([sys.executable, str(script), *flags], cwd=directory,
                               check=True, capture_output=True, text=True)
            prompts = json.loads((mobile / 'Resources/Generated/prompts.json').read_text())
            languages = json.loads((mobile / 'Resources/Generated/languages.json').read_text())
            self.assertEqual({r['code'] for r in languages['languages']}, {'en','pl','de','fr','es','it'})
            self.assertEqual(len(prompts['specs']), 60)
            for relative in prompts['sources']:
                self.assertTrue((root / 'vendor/mobile-core' / relative).is_file(), relative)

    def test_native_staging_uses_shared_sources_without_mutating_them(self):
        native = REPO / 'vendor/mobile-core/native'
        files = ['captionvox_media.h', 'captionvox_media.mm', 'application_adm.cc', 'application_adm.h']
        original = {name: (native / name).read_bytes() for name in files}
        spec = importlib.util.spec_from_file_location('layout_media_builder', REPO / 'captionvoxmobile/scripts/build_media.py')
        builder = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(builder)
        with tempfile.TemporaryDirectory(prefix='captionvox native ') as directory:
            stage = builder.stage_sources(Path(directory))
            self.assertIn('CreateOutputOnlyIOSADM()', (stage / 'captionvox_media.mm').read_text())
            self.assertIn('GetPlayoutAudioParameters', (stage / 'application_adm.h').read_text())
            self.assertEqual((stage / 'captionvox_media.h').read_bytes(), original['captionvox_media.h'])
            self.assertTrue((stage / 'media_link_check.cc').is_file())
        self.assertEqual(original, {name: (native / name).read_bytes() for name in files})
