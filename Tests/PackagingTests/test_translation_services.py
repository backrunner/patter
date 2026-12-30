"""Check the Services and Open With declarations consumed by macOS."""
from pathlib import Path
import plistlib
import subprocess
import unittest


RESOURCES = Path(__file__).resolve().parents[2] / 'apps/macos/Resources'


class TranslationServicesTests(unittest.TestCase):
    def test_service_types_and_titles(self):
        info = plistlib.loads((RESOURCES / 'Info.plist').read_bytes())
        services = {s['NSMessage']: s for s in info['NSServices']}
        for message in ('translateSelection', 'replaceSelection'):
            self.assertTrue({'public.utf8-plain-text', 'public.rtf', 'com.apple.flat-rtfd'}
                            <= set(services[message]['NSSendTypes']))
        self.assertNotIn('NSReturnTypes', services['translateSelection'])
        self.assertIn('public.utf8-plain-text', services['replaceSelection']['NSReturnTypes'])
        self.assertIn('public.image', services['translateImage']['NSSendFileTypes'])
        self.assertTrue({'public.png', 'public.tiff'} <= set(services['translateImage']['NSSendTypes']))
        for locale in ('en', 'zh-Hans'):
            path = RESOURCES / f'{locale}.lproj/ServicesMenu.strings'
            labels = plistlib.loads(subprocess.check_output(['plutil', '-convert', 'xml1', '-o', '-', str(path)]))
            for service in services.values():
                self.assertEqual(service['NSPortName'], info['CFBundleName'])
                title = service['NSMenuItem']['default']
                self.assertTrue(labels[title])
                if locale == 'zh-Hans':
                    self.assertNotEqual(labels[title], title)

    def test_finder_offers_images_and_pdfs_without_claiming_default(self):
        info = plistlib.loads((RESOURCES / 'Info.plist').read_bytes())
        types = {uti for entry in info['CFBundleDocumentTypes'] if entry['LSHandlerRank'] == 'Alternate'
                 for uti in entry['LSItemContentTypes']}
        self.assertTrue({'public.image', 'com.adobe.pdf', 'public.audio'} <= types)
