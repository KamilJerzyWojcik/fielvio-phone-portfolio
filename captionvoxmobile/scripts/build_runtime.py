#!/usr/bin/env python3
"""Build the pinned, in-process Rust Live adapter as an iOS XCFramework."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from project_paths import MOBILE_ROOT as ROOT, SHARED_ROOT
TARGETS = {'aarch64-apple-ios': 'iphoneos', 'aarch64-apple-ios-sim': 'iphonesimulator'}


def run(command, **kwargs):
    return subprocess.run([str(x) for x in command], check=True, **kwargs)


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cargo', default=shutil.which('cargo'), help='Cargo 1.95.0 executable')
    parser.add_argument('--rustup', default=shutil.which('rustup'))
    parser.add_argument('--install-targets', action='store_true', help='Install missing iOS standard libraries with rustup')
    parser.add_argument('--target-dir', type=Path, default=Path(tempfile.gettempdir()) / 'captionvox-mobile-rust-target')
    parser.add_argument('--output', type=Path, default=ROOT / 'Artifacts/CaptionVoxRuntime.xcframework')
    parser.add_argument('--offline', action='store_true', help='Use already verified Cargo cache without downloads')
    args = parser.parse_args()
    if not args.cargo:
        parser.error('Cargo 1.95.0 is required; install Rust or pass --cargo /absolute/path/cargo')
    version = run([args.cargo, '--version'], text=True, capture_output=True).stdout.strip()
    if not version.startswith('cargo 1.95.0 '):
        parser.error('Use the pinned Cargo/Rust 1.95.0 toolchain, found: ' + version)
    output = args.output.resolve()
    if output.exists():
        parser.error('Existing XCFramework retained; move it aside or choose a new --output')
    provenance = json.loads((ROOT / 'runtime/PROVENANCE.json').read_text())
    parent_manifest = SHARED_ROOT / 'runtime/source-manifest.json'
    if parent_manifest.is_file():
        pin = json.loads(parent_manifest.read_text())
        if any(pin[key] != provenance[key] for key in ('upstreamSha', 'patchVersion')):
            parser.error('Shared Codex pin changed. Review and update the extracted mobile protocol before building.')
    if args.install_targets:
        if not args.rustup:
            parser.error('--install-targets requires rustup, or --rustup /absolute/path/rustup')
        run([args.rustup, 'target', 'add', '--toolchain', '1.95.0', *TARGETS])
    env = dict(os.environ)
    # A caller-specified Cargo may be the actual toolchain binary, not the rustup
    # shim. Let it find its matching rustc without changing global shell settings.
    env['PATH'] = str(Path(args.cargo).resolve().parent) + os.pathsep + env.get('PATH', '')
    env['IPHONEOS_DEPLOYMENT_TARGET'] = '27.0'
    args.target_dir.mkdir(parents=True, exist_ok=True)
    artifacts = []
    sdk_versions = {}
    for target, sdk in TARGETS.items():
        sdk_version = run(['/usr/bin/xcrun', '--sdk', sdk, '--show-sdk-version'], text=True, capture_output=True).stdout.strip()
        if int(sdk_version.split('.')[0]) < 27:
            parser.error('Xcode with iOS 27 SDK or newer is required')
        sdk_versions[sdk] = sdk_version
        env['SDKROOT'] = run(['/usr/bin/xcrun', '--sdk', sdk, '--show-sdk-path'], text=True, capture_output=True).stdout.strip()
        command = [args.cargo, 'build', '--manifest-path', ROOT / 'runtime/Cargo.toml', '--locked', '--release', '--target', target, '--target-dir', args.target_dir]
        if args.offline:
            command += ['--offline']
        run(command, env=env)
        artifacts.append(args.target_dir / target / 'release/libcaptionvox_mobile_runtime.a')
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='captionvox-runtime-headers-') as temporary:
        headers = Path(temporary)
        module_headers = headers / 'CaptionVoxRuntime'
        module_headers.mkdir()
        shutil.copy2(ROOT / 'runtime/include/captionvox_mobile_runtime.h', module_headers)
        (module_headers / 'module.modulemap').write_text('module CaptionVoxRuntime {\n  header "captionvox_mobile_runtime.h"\n  export *\n}\n')
        command = ['/usr/bin/xcodebuild', '-create-xcframework']
        for library in artifacts:
            command += ['-library', library, '-headers', headers]
        run([*command, '-output', output])
    receipt = {'builderSha256': digest(Path(__file__)), 'abiVersion': 1, 'experimental': True, 'upstreamSha': provenance['upstreamSha'], 'patchVersion': provenance['patchVersion'], 'toolchain': version, 'minimumIOS': '27.0', 'sdkVersions': sdk_versions, 'sourceHashes': {str(p.relative_to(ROOT / 'runtime')): digest(p) for p in sorted((ROOT / 'runtime').rglob('*')) if p.is_file() and p.suffix in ('.rs', '.toml', '.lock', '.h')}, 'libraries': {target: digest(library) for target, library in zip(TARGETS, artifacts)}}
    (output.parent / (output.name + '.receipt.json')).write_text(json.dumps(receipt, indent=2) + '\n')
    print('Built', output)
    print('This proves compilation, not account access, physical capture, background audio or App Review approval.')


if __name__ == '__main__':
    main()
