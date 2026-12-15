#!/usr/bin/env python3
"""Build FielvioPhone for iOS. Native frameworks provide call translation."""
from pathlib import Path
import argparse
import subprocess
import sys
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parents[1]

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--configuration', choices=['Debug', 'Release'], default='Debug')
    parser.add_argument('--destination', choices=['simulator', 'device'], default='simulator')
    parser.add_argument('--team', help='Development team for signed device build; otherwise compile without signing')
    parser.add_argument('--calling-url', help='Override the HTTPS origin for Telnyx login, or pass an empty value for a self-hosted installation')
    parser.add_argument('--allow-unavailable-native', action='store_true', help='Diagnostic UI build only')
    parser.add_argument('--derived-data', type=Path, default=ROOT/'Build/DerivedData')
    args = parser.parse_args()
    if args.calling_url:
        url = urlparse(args.calling_url)
        if url.scheme != 'https' or not url.hostname or url.username or url.password or url.path not in ('', '/') or url.query or url.fragment:
            parser.error('--calling-url must be an HTTPS origin without credentials')
    missing = [name for name in ['CaptionVoxRuntime', 'CaptionVoxMedia'] if not (ROOT/f'Artifacts/{name}.xcframework').is_dir()]
    if missing and not args.allow_unavailable_native:
        parser.error('Missing native frameworks: ' + ', '.join(missing) + '. Build them first; no automatic engine fallback.')
    subprocess.run([sys.executable, ROOT/'scripts/generate_resources.py'], check=True)
    subprocess.run([sys.executable, ROOT/'scripts/generate_project.py'], check=True)
    subprocess.run([sys.executable, '-B', ROOT/'scripts/localization_contract.py'], check=True)
    command = ['/usr/bin/xcodebuild', '-project', str(ROOT/'FielvioPhone.xcodeproj'), '-scheme', 'FielvioPhone', '-configuration', args.configuration, '-destination', 'generic/platform=' + ('iOS Simulator' if args.destination == 'simulator' else 'iOS'), '-derivedDataPath', str(args.derived_data), 'build']
    if args.calling_url is not None:
        command += ['FIELVIO_PHONE_CALLING_URL=' + args.calling_url]
    if args.destination == 'simulator':
        # Xcode embeds simulated application-identifier entitlements when it signs.
        # Disabling signing compiles but breaks Keychain on launch.
        command += ['CODE_SIGNING_ALLOWED=YES', 'CODE_SIGN_IDENTITY=-', 'CODE_SIGN_STYLE=Manual']
    elif args.team:
        command += ['DEVELOPMENT_TEAM=' + args.team]
    else:
        command += ['CODE_SIGNING_ALLOWED=NO']
    subprocess.run(command, check=True)

if __name__ == '__main__':
    main()
