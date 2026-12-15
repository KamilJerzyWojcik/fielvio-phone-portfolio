"""Mobile FIFO policy regression. No ring-buffer algorithm is duplicated here.

The recorded device trace arrived with 4,560 samples pending and a 480-sample
callback. A 4,800-sample capacity rejected valid input; the resource consumed by
Swift must accommodate that observed delivery without adding prefill delay.
"""
import hashlib
import importlib.util
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('generate_mobile_resources', ROOT / 'scripts/generate_resources.py')
generator = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(generator)

class AudioInputResourceIntegrationTests(unittest.TestCase):
    def test_recorded_delivery_fits_exported_fifo_capacity(self):
        exported = json.loads((ROOT / 'Resources/Generated/prompts.json').read_text())
        observed_pending_samples = 4560
        observed_callback_samples = 480
        capacity = int(exported['input']['sampleRate'] * exported['input']['maximumInputSeconds'])
        self.assertLessEqual(observed_pending_samples + observed_callback_samples, capacity,
                             'The observed 190 ms pending + 20 ms callback must fit the mobile FIFO')

    def test_controlled_capacity_is_half_second_not_a_prefill_setting(self):
        exported = json.loads(generator.resources()['prompts.json'])
        self.assertEqual(exported['input']['maximumInputSeconds'], 0.5)
        self.assertEqual(int(exported['input']['sampleRate'] * exported['input']['maximumInputSeconds']), 12000)
        self.assertNotIn('prefillSeconds', exported['input'])

    def test_preserves_shared_parameters_and_separates_mobile_provenance(self):
        exported = json.loads(generator.resources()['prompts.json'])
        shared_path = ROOT.parent / 'vendor/mobile-core/config/runtime.json'
        shared = json.loads(shared_path.read_text())
        self.assertEqual(exported['input']['sampleRate'], shared['sample_rate'])
        self.assertEqual(exported['input']['frameMs'], shared['frame_ms'])
        self.assertEqual(exported['input']['maximumInputAgeSeconds'], shared['maximum_input_age_seconds'])
        self.assertEqual(exported['sources']['config/runtime.json'], hashlib.sha256(shared_path.read_bytes()).hexdigest())
        mobile_path = ROOT / 'config/audio-input.json'
        self.assertEqual(exported['mobileSources']['config/audio-input.json'], hashlib.sha256(mobile_path.read_bytes()).hexdigest())
        self.assertNotIn('config/audio-input.json', exported['sources'])

if __name__ == '__main__':
    unittest.main()
