import hashlib
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / 'scripts/release/generate-update-manifest.py'


class UpdateManifestTests(unittest.TestCase):
    def test_manifest_describes_exact_final_dmg_and_signed_bundle_version(self):
        for version, channel in [('0.1.0', 'stable'), ('0.1.0-beta.10', 'beta')]:
            with self.subTest(version=version), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                app = root / 'Patter.app'
                (app / 'Contents').mkdir(parents=True)
                with (app / 'Contents/Info.plist').open('wb') as file:
                    plistlib.dump({
                        'PatterReleaseVersion': version,
                        'CFBundleVersion': '5.2',
                        'CFBundleIdentifier': 'app.patter.mac',
                        'LSMinimumSystemVersion': '14.2',
                    }, file)
                dmg = root / f'Patter-{version}-arm64.dmg'
                dmg.write_bytes(b'final image bytes after stapling')
                output = root / 'Patter-update.json'
                subprocess.run(
                    [sys.executable, str(SCRIPT), str(app), str(dmg), '--team', 'ABCDEFGHIJ', '--output', str(output)],
                    check=True, capture_output=True,
                )
                manifest = json.loads(output.read_text())
                self.assertEqual(manifest['schemaVersion'], 1)
                self.assertEqual(manifest['version'], version)
                self.assertEqual(manifest['channel'], channel)
                self.assertEqual(manifest['buildNumber'], '5.2')
                self.assertEqual(manifest['bundleIdentifier'], 'app.patter.mac')
                self.assertEqual(manifest['teamIdentifier'], 'ABCDEFGHIJ')
                self.assertEqual(manifest['architecture'], 'arm64')
                self.assertEqual(manifest['minimumSystemVersion'], '14.2')
                self.assertEqual(manifest['fileName'], dmg.name)
                self.assertEqual(manifest['size'], dmg.stat().st_size)
                self.assertEqual(manifest['sha256'], hashlib.sha256(dmg.read_bytes()).hexdigest())

                wrong = root / 'Patter-other-arm64.dmg'
                wrong.write_bytes(dmg.read_bytes())
                result = subprocess.run(
                    [sys.executable, str(SCRIPT), str(app), str(wrong), '--team', 'ABCDEFGHIJ', '--output', str(output)],
                    capture_output=True,
                )
                self.assertNotEqual(result.returncode, 0)


if __name__ == '__main__':
    unittest.main()
