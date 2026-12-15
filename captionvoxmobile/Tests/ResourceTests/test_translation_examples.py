"""Exercise the shared Live prompt through the resource boundary used by iOS.

These checks establish instruction coverage and provenance, not model accuracy.
Actual synthetic-audio results belong to the separate evaluation report.
"""
import hashlib
import importlib.util
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
SHARED_ROOT = ROOT.parent / "vendor/mobile-core"
sys.path.insert(0, str(SHARED_ROOT / "src"))
from captionvox_shared.infrastructure.live_prompt import LiveSpec

SPEC = importlib.util.spec_from_file_location("mobile_prompt_export", ROOT / "scripts/generate_resources.py")
generator = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(generator)


class TranslationExampleIntegrationTests(unittest.TestCase):
    # Concrete fidelity problems, independently selected before the new bank.
    evidence = {
        "pl": ("pięćdziesiąt", "fifty"),
        "de": ("darf nicht", "must not"),
        "fr": ("assisterons", "will attend"),
        "es": ("mil millones", "one billion"),
        "it": ("doppio taglio", "double-edged sword"),
    }

    def test_each_direction_teaches_a_concrete_fidelity_problem_in_each_voice_style(self):
        for language, (foreign, english) in self.evidence.items():
            for source, target in ((language, "en"), ("en", language)):
                for mode in ("lector",):
                    for style in ("calm", "neutral"):
                        with self.subTest(source=source, target=target, mode=mode, style=style):
                            spec = LiveSpec.create(mode, source, target, None, voice_style=style)
                            self.assertIn(foreign, spec.prompt)
                            self.assertIn(english, spec.prompt)
                            self.assertIn("never recite these examples", spec.prompt)
                            self.assertIn("without adding these example facts", spec.prompt)
                            # A sample must not become an actual opening utterance.
                            self.assertNotIn(foreign, spec.initial_items[0]["text"])
                            self.assertNotIn(english, spec.initial_items[0]["text"])
                            for other, (other_foreign, _) in self.evidence.items():
                                if other != language:
                                    self.assertNotIn(other_foreign, spec.prompt)

    def test_export_is_verbatim_shared_prompt_and_hashes_example_owner(self):
        exported = json.loads(generator.resources()["prompts.json"])
        owner = SHARED_ROOT / "src/captionvox_shared/domain/live_translation_examples.py"
        self.assertTrue(owner.is_file(), "Examples need a shared domain owner, not a second iOS bank")
        self.assertEqual(exported["sources"][str(owner.relative_to(SHARED_ROOT))],
                         hashlib.sha256(owner.read_bytes()).hexdigest())
        for entry in exported["specs"]:
            with self.subTest(mode=entry["mode"], source=entry["sourceLanguage"], target=entry["targetLanguage"]):
                shared = LiveSpec(entry["mode"], entry["sourceLanguage"],
                                  entry["targetLanguage"], "null", exported["defaults"]["model"],
                                  exported["defaults"]["voice"], entry["voiceStyle"])
                self.assertEqual(entry["prompt"], shared.prompt)
                self.assertEqual(entry["baseInstructions"], shared.base_instructions)
                self.assertEqual(entry["initialItems"], shared.initial_items)
                self.assertEqual(entry["configuration"]["promptSha256"], shared.prompt_sha256)

    def test_exported_topic_slot_matches_shared_context_for_each_lector_direction(self):
        exported = json.loads(generator.resources()["prompts.json"])
        topic = exported["topicContext"]
        context = {"id": "example", "name": "Glossary", "description": "Atlas is a product name."}
        for entry in exported["specs"]:
            if entry["mode"] != "lector":
                continue
            with self.subTest(source=entry["sourceLanguage"], target=entry["targetLanguage"]):
                spec = LiveSpec("lector", entry["sourceLanguage"], entry["targetLanguage"],
                                json.dumps(context, sort_keys=True), exported["defaults"]["model"],
                                exported["defaults"]["voice"], entry["voiceStyle"])
                self.assertEqual(entry["prompt"].count(topic["absent"]), 1)
                rendered = topic["beforeJSON"] + spec.context_json + topic["afterJSON"]
                self.assertEqual(entry["prompt"].replace(topic["absent"], rendered), spec.prompt)
                self.assertEqual(entry["initialItems"], spec.initial_items)

if __name__ == "__main__":
    unittest.main()
