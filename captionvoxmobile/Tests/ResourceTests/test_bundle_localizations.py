"""Incremental builds must prune obsolete app locales without touching nested bundles."""
import importlib.util
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'scripts/prune_bundle_localizations.py'
SUPPORTED = ['en', 'pl', 'de', 'fr', 'es', 'it']
REMOVED = ['pt', 'nl', 'cs', 'uk', 'ro']


class BundleLocalizationTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.products = Path(self.temporary.name) / 'Build Products'
        self.products.mkdir()
        self.bundle = self.products / 'FielvioPhone.app'
        self.bundle.mkdir()
        self.identifier = 'pl.fielvio.phone'
        (self.bundle / 'Info.plist').write_bytes(plistlib.dumps({
            'CFBundlePackageType': 'APPL', 'CFBundleIdentifier': self.identifier,
        }))
        (self.bundle / 'Generated').mkdir()
        self.registry = self.bundle / 'Generated/languages.json'
        self.write_registry(SUPPORTED)
        for code in [*SUPPORTED, *REMOVED, 'Base']:
            folder = self.bundle / f'{code}.lproj'
            folder.mkdir()
            (folder / 'Localizable.strings').write_text(code)
        self.preserved = [self.bundle / name for name in (
            'Assets.car', 'Generated/prompts.json',
            'Frameworks/Other.framework/ro.lproj/Localizable.strings',
            'PlugIns/Tests.xctest/pt.lproj/Localizable.strings',
        )]
        for path in self.preserved:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('preserved')

    def write_registry(self, codes):
        self.registry.write_text(json.dumps({'schemaVersion': 1, 'translationAnchor': 'en',
                                            'languages': [{'code': code, 'nativeName': code} for code in codes]}))

    def run_pruner(self, wrapper=None, identifier=None):
        return subprocess.run([sys.executable, '-B', str(SCRIPT), '--build-directory', str(self.products),
                               '--wrapper-name', wrapper if wrapper is not None else self.bundle.name,
                               '--bundle-identifier', identifier if identifier is not None else self.identifier],
                              capture_output=True, text=True)

    def assert_locales(self, codes):
        self.assertEqual({path.stem for path in self.bundle.glob('*.lproj')}, set(codes))

    def assert_rejected(self, result):
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('Cannot prune bundle localizations:', result.stderr)

    def test_incremental_build_prunes_only_top_level_removed_locales_and_is_idempotent(self):
        for _ in range(2):
            result = self.run_pruner()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assert_locales([*SUPPORTED, 'Base'])
            for path in self.preserved:
                self.assertEqual(path.read_text(), 'preserved')
            for code in [*SUPPORTED, 'Base']:
                self.assertEqual((self.bundle / f'{code}.lproj/Localizable.strings').read_text(), code)

    def test_another_projection_is_read_from_the_built_registry_without_a_hardcoded_list(self):
        self.write_registry(['en', 'fr'])
        result = self.run_pruner()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_locales(['en', 'fr', 'Base'])

    def test_invalid_registry_fails_before_any_directory_is_removed(self):
        for payload in ['{', '{}', '{"schemaVersion":1,"translationAnchor":"en","languages":[]}',
                        json.dumps({'schemaVersion': 1, 'translationAnchor': 'en', 'languages': [{'code': 'pl'}, {'code': 'de'}]}),
                        json.dumps({'schemaVersion': 1, 'translationAnchor': 'en', 'languages': [{'code': 'en'}, {'code': '../ro'}]})]:
            with self.subTest(payload=payload):
                self.registry.write_text(payload)
                result = self.run_pruner()
                self.assert_rejected(result)
                self.assert_locales([*SUPPORTED, *REMOVED, 'Base'])

    def test_wrong_bundle_path_or_identity_fails_without_touching_artifacts(self):
        for wrapper, identifier in [('../FielvioPhone.app', self.identifier),
                                    ('.', self.identifier), (self.bundle.name, 'unrelated.app')]:
            with self.subTest(wrapper=wrapper, identifier=identifier):
                self.assert_rejected(self.run_pruner(wrapper, identifier))
                self.assert_locales([*SUPPORTED, *REMOVED, 'Base'])
        (self.products / 'Linked.app').symlink_to(self.bundle, target_is_directory=True)
        self.assert_rejected(self.run_pruner('Linked.app'))
        (self.bundle / 'Info.plist').write_bytes(plistlib.dumps({
            'CFBundlePackageType': 'BNDL', 'CFBundleIdentifier': self.identifier,
        }))
        self.assert_rejected(self.run_pruner())
        self.assert_locales([*SUPPORTED, *REMOVED, 'Base'])

    def test_symlink_localization_is_rejected_before_other_stale_directories_are_removed(self):
        outside = Path(self.temporary.name) / 'outside'
        outside.mkdir(); (outside / 'value').write_text('outside')
        (self.bundle / 'zz.lproj').symlink_to(outside, target_is_directory=True)
        self.assert_rejected(self.run_pruner())
        self.assert_locales([*SUPPORTED, *REMOVED, 'Base', 'zz'])
        self.assertEqual((outside / 'value').read_text(), 'outside')

    def test_missing_supported_localization_fails_before_pruning(self):
        (self.bundle / 'it.lproj/Localizable.strings').unlink()
        (self.bundle / 'it.lproj').rmdir()
        self.assert_rejected(self.run_pruner())
        self.assert_locales([code for code in [*SUPPORTED, *REMOVED, 'Base'] if code != 'it'])


class BundleLocalizationProjectTests(unittest.TestCase):
    def test_both_app_targets_run_cleanup_after_resources_but_test_bundles_do_not(self):
        spec = importlib.util.spec_from_file_location('bundle_localization_project', ROOT / 'scripts/generate_project.py')
        generator = importlib.util.module_from_spec(spec); spec.loader.exec_module(generator)
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / 'captionvoxmobile'
            (root / 'Resources/Generated').mkdir(parents=True)
            for relative in ['Resources/Localizable.xcstrings', 'Resources/Generated/languages.json']:
                (root / relative).write_bytes((ROOT / relative).read_bytes())
            icon = root / 'Resources/AppIcon.png'
            icon.parent.mkdir(parents=True, exist_ok=True); icon.write_bytes(b'test-icon')
            project = root / 'FielvioPhone.xcodeproj'
            with patch.object(generator, 'ROOT', root), patch.object(generator, 'PROJECT', project), patch.object(generator.subprocess, 'run'):
                generator.generate()
            text = (project / 'project.pbxproj').read_text()
        objects = dict(re.findall(r'^([A-F0-9]+) = (.+);$', text, re.MULTILINE))
        catalog = json.loads((ROOT / 'Resources/Localizable.xcstrings').read_text())
        expected_description = catalog['strings']['mobile.callsMicrophoneExplanation']['localizations']['en']['stringUnit']['value']
        for configuration in ['Debug', 'Release']:
            self.assertIn(generator.quote('CAPTIONVOX_MICROPHONE_DESCRIPTION') + ' = ' + generator.quote(expected_description),
                          objects[generator.ident('targetconfig:' + configuration)])
            self.assertNotIn('INFOPLIST_KEY_NSScreenCaptureUsageDescription', objects[generator.ident('targetconfig:' + configuration)])
        for target in ['target', 'hosttarget']:
            phases = re.search(r'buildPhases = \(([^)]*)\)', objects[generator.ident(target)]).group(1).split(',')
            resources = next(index for index, identifier in enumerate(phases) if 'isa = PBXResourcesBuildPhase;' in objects[identifier])
            scripts = [(index, objects[identifier]) for index, identifier in enumerate(phases) if 'isa = PBXShellScriptBuildPhase;' in objects[identifier]]
            self.assertEqual(len(scripts), 2, target)
            index, script = next((index, script) for index, script in scripts if 'prune_bundle_localizations.py' in script)
            self.assertGreater(index, resources)
            self.assertIn('alwaysOutOfDate = 1;', script)
            self.assertIn('prune_bundle_localizations.py', script)
            self.assertIn('Generated/languages.json', script)
            self.assertIn('Info.plist', script)
            index, script = next((index, script) for index, script in scripts if 'localization_contract.py' in script)
            sources = next(index for index, identifier in enumerate(phases) if 'isa = PBXSourcesBuildPhase;' in objects[identifier])
            self.assertLess(index, sources)
            self.assertIn('alwaysOutOfDate = 1;', script)
        for target in ['appteststarget', 'uitesttarget']:
            phases = re.search(r'buildPhases = \(([^)]*)\)', objects[generator.ident(target)]).group(1).split(',')
            self.assertFalse(any('isa = PBXShellScriptBuildPhase;' in objects[identifier] for identifier in phases))


if __name__ == '__main__':
    unittest.main()
