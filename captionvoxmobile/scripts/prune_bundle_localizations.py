#!/usr/bin/env python3
"""Remove obsolete top-level locales from an incremental iOS app build."""
import argparse
import json
from pathlib import Path
import plistlib
import re
import shutil


def prune(build_directory, wrapper_name, bundle_identifier):
    if Path(wrapper_name).name != wrapper_name or Path(wrapper_name).suffix != '.app':
        raise ValueError('Expected one .app wrapper name inside the build directory')
    directory = Path(build_directory).resolve(strict=True)
    bundle = directory / wrapper_name
    if bundle.is_symlink() or not bundle.is_dir() or bundle.resolve().parent != directory:
        raise ValueError('Expected a real app bundle directly inside the build directory')
    info_path = bundle / 'Info.plist'
    if info_path.is_symlink() or not info_path.is_file():
        raise ValueError('The app Info.plist is missing or is a symlink')
    info = plistlib.loads(info_path.read_bytes())
    if (not isinstance(info, dict) or info.get('CFBundlePackageType') != 'APPL'
            or not bundle_identifier or info.get('CFBundleIdentifier') != bundle_identifier):
        raise ValueError('The app identity does not match the build target')
    generated = bundle / 'Generated'
    registry_path = generated / 'languages.json'
    if generated.is_symlink() or registry_path.is_symlink() or not registry_path.is_file():
        raise ValueError('The built language registry is missing or is a symlink')
    registry = json.loads(registry_path.read_text())
    if not isinstance(registry, dict) or registry.get('schemaVersion') != 1 or not isinstance(registry.get('languages'), list):
        raise ValueError('Invalid built language registry')
    rows = registry['languages']
    codes = [row.get('code') if isinstance(row, dict) else None for row in rows]
    if (len(codes) < 2 or any(not isinstance(code, str) or not re.fullmatch('[a-z]{2}', code) for code in codes)
            or len(set(codes)) != len(codes) or registry.get('translationAnchor') not in codes):
        raise ValueError('Invalid language codes or translation anchor in the built registry')
    localizations = list(bundle.glob('*.lproj'))
    if any(path.is_symlink() or not path.is_dir() for path in localizations):
        raise ValueError('App localization paths must be real directories')
    if not set(codes).issubset({path.stem for path in localizations}):
        raise ValueError('Supported app localizations have not all been packaged')
    obsolete = [path for path in localizations if path.stem not in {*codes, 'Base'}]
    # Validate the complete plan before deleting anything. Nested frameworks and
    # test bundles are deliberately outside this app-resource boundary.
    for path in obsolete:
        shutil.rmtree(path)
    return sorted(path.stem for path in obsolete)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--build-directory', required=True)
    parser.add_argument('--wrapper-name', required=True)
    parser.add_argument('--bundle-identifier', required=True)
    args = parser.parse_args()
    try:
        removed = prune(args.build_directory, args.wrapper_name, args.bundle_identifier)
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        raise SystemExit(f'Cannot prune bundle localizations: {error}') from error
    print('Pruned inactive app localizations: ' + (', '.join(removed) if removed else 'none'))


if __name__ == '__main__':
    main()
