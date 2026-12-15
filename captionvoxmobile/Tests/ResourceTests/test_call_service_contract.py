"""Exercise the production Swift endpoint and audio wire parser on each resource run."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class CallServiceContractIntegrationTests(unittest.TestCase):
    def test_https_origin_validation_and_bounded_audio_protocol(self):
        with tempfile.TemporaryDirectory(prefix='cvx-call-contract-') as directory:
            temporary = Path(directory)
            executable = temporary / 'checks'
            subprocess.run([
                '/usr/bin/xcrun', 'swiftc', '-parse-as-library',
                '-module-cache-path', str(temporary / 'module-cache'),
                str(ROOT / 'Sources/Core/CallServiceContract.swift'),
                str(ROOT / 'Tests/Integration/CallServiceContractChecks.swift'),
                '-o', str(executable),
            ], check=True, capture_output=True, text=True)
            result = subprocess.run([str(executable)], check=True, capture_output=True, text=True)
            self.assertIn('PASS: call endpoint and bounded audio wire contract', result.stdout)
