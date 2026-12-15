"""Localization must reject omissions, malformed arguments and source bypasses."""
import importlib.util
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class LocalizationContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        spec = importlib.util.spec_from_file_location('localization_contract', ROOT / 'scripts/localization_contract.py')
        cls.contract = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.contract)
        cls.catalog = json.loads((ROOT / 'Resources/Localizable.xcstrings').read_text())
        cls.codes = json.loads((ROOT / 'config/languages.json').read_text())['supportedCodes']

    def test_current_catalog_and_generated_keys_agree(self):
        self.contract.validate_catalog(self.catalog, self.codes)
        self.assertEqual((ROOT / 'Sources/Core/MobileStringKey.swift').read_text(),
                         self.contract.generated_keys(self.catalog, self.codes))





    def test_missing_or_stale_generated_api_is_rejected_before_source_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            paths = ['Resources/Localizable.xcstrings', 'config/languages.json', 'Sources/Core/MobileStringKey.swift', 'Resources/Info.plist']
            paths += [f'Resources/Privacy/{code}.lproj/InfoPlist.strings' for code in self.codes]
            for relative in paths:
                target = root / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes((ROOT / relative).read_bytes())
            self.contract.validate(root, check_sources=False)
            for contents in ('', '// older keys\n'):
                (root / 'Sources/Core/MobileStringKey.swift').write_text(contents)
                with self.assertRaisesRegex(ValueError, 'stale'):
                    self.contract.validate(root, check_sources=False)

    def test_privacy_copy_has_one_owner_and_stale_generated_descriptions_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            paths = ['Resources/Localizable.xcstrings', 'config/languages.json', 'Sources/Core/MobileStringKey.swift', 'Resources/Info.plist']
            paths += [f'Resources/Privacy/{code}.lproj/InfoPlist.strings' for code in self.codes]
            for relative in paths:
                target = root / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes((ROOT / relative).read_bytes())
            info_path = root / 'Resources/Info.plist'
            info = plistlib.loads(info_path.read_bytes())
            canonical = '$(CAPTIONVOX_MICROPHONE_DESCRIPTION)'
            self.assertEqual(info.get('NSMicrophoneUsageDescription'), canonical)
            self.contract.validate(root, check_sources=False)
            for invalid in [None, 'Duplicate', '$(WRONG_MICROPHONE_DESCRIPTION)']:
                if invalid is None:
                    info.pop('NSMicrophoneUsageDescription', None)
                else:
                    info['NSMicrophoneUsageDescription'] = invalid
                info_path.write_bytes(plistlib.dumps(info))
                with self.subTest(value=invalid), self.assertRaisesRegex(ValueError, 'CAPTIONVOX_MICROPHONE_DESCRIPTION'):
                    self.contract.validate(root, check_sources=False)
            info['NSMicrophoneUsageDescription'] = canonical
            info_path.write_bytes(plistlib.dumps(info))
            path = root / 'Resources/Privacy/pl.lproj/InfoPlist.strings'
            path.write_text('"NSMicrophoneUsageDescription" = "Stale";\n')
            with self.assertRaisesRegex(ValueError, 'stale privacy copy'):
                self.contract.validate(root, check_sources=False)

    def test_typo_in_typed_ui_key_is_rejected_by_the_swift_compiler(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / 'UnknownKey.swift'
            source.write_text(self.contract.generated_keys(self.catalog, self.codes)
                              + '\nlet invalid: MobileStringKey = .misspelledNewFeature\n')
            result = subprocess.run(['/usr/bin/xcrun', 'swiftc', '-typecheck', '-module-cache-path', str(root / 'cache'), str(source)],
                                    capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("has no member 'misspelledNewFeature'", result.stderr)


    def test_swift_syntax_gate_rejects_raw_copy_and_localization_bypasses(self):
        invalid = [
            'Text("A new untranslated feature")',
            'Text("Untranslated")',
            'Button("Try again") {}',
            'let title = "New feature"; Text(verbatim: title)',
            'let title = "Oops"; Text(verbatim: title)',
            'Text("mobile.typo")',
            'Text(LocalizedStringKey("mobile.ready"))',
            'let title = String(localized: "mobile.ready", locale: locale)',
            'view.navigationTitle("New feature")',
            'view.accessibilityLabel("New feature")',
            'Text(verbatim: value.formatted(.percent))',
        ]
        valid = [
            'Text(verbatim: model.original)',
            'MobileText(.helpChooseTitle)',
            'Button(action: action) { MobileText(.ready) }',
            'Image(systemName: "arrow.left.arrow.right").accessibilityIdentifier("swapLanguagesButton")',
            '// Text("Comment is not UI")\nText(verbatim: model.deviceCode ?? "")',
            'let name = "FielvioPhone"; Text(verbatim: name)',
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / 'Sources/UI'
            root.mkdir(parents=True)
            for index, source in enumerate(invalid + valid):
                (root / f'Case{index}.swift').write_text(source)
            diagnostics = self.contract.source_diagnostics(list(root.glob('*.swift')))
            rejected = {Path(item['path']).stem for item in diagnostics}
        for index in range(len(invalid)):
            self.assertIn(f'Case{index}', rejected, invalid[index])
        for index in range(len(invalid), len(invalid) + len(valid)):
            self.assertNotIn(f'Case{index}', rejected, valid[index - len(invalid)])

    def test_presentation_declarations_outside_ui_cannot_bypass_copy_rules(self):
        cases = {
            'NewView': 'import SwiftUI\nstruct NewView: View { var body: some View { Text("Untranslated") } }',
            'QualifiedView': 'import SwiftUI\nstruct QualifiedView: SwiftUI.View { var body: some SwiftUI.View { Button("New action") {} } }',
            'GenericView': 'import SwiftUI\nstruct GenericView<Model: ObservableObject & Identifiable>: SwiftUI.View where Model.ID == String { var body: some View { Text(verbatim: "New feature") } }',
            'App': 'import SwiftUI\nstruct NewApp: App { var body: some Scene { WindowGroup { Text("New feature") } } }',
            'Modifier': 'import SwiftUI\nstruct CopyModifier: ViewModifier { func body(content: Content) -> some View { content.accessibilityLabel("New feature") } }',
            'Extension': 'import SwiftUI\nextension NewView: SwiftUI.View { var body: some View { Text("New feature") } }',
            'ViewHelper': 'import SwiftUI\nfunc panel<Model>(_ model: Model) -> some SwiftUI.View { Text("New feature") }',
            'ComputedView': 'import SwiftUI\nextension Model { var panel: some SwiftUI.View { Text("New feature") } }',
            'TechnicalModel': 'import SwiftUI\nfinal class Model: ObservableObject { let model = "gpt-live-1-codex"; let diagnostic = "Native service is unavailable" }',
            'LocalizedView': 'import SwiftUI\nstruct LocalizedView<Model>: SwiftUI.View { var body: some View { MobileText(.ready) } }',
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / 'Sources/App'
            root.mkdir(parents=True)
            for name, source in cases.items():
                (root / f'{name}.swift').write_text(source)
            rejected = {Path(item['path']).stem for item in self.contract.source_diagnostics(list(root.glob('*.swift')))}
        self.assertEqual(rejected, set(cases) - {'TechnicalModel', 'LocalizedView'})


if __name__ == '__main__':
    unittest.main()
