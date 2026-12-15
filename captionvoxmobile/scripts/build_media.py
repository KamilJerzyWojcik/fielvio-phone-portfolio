#!/usr/bin/env python3
"""Build the pinned WebRTC media ABI as an iOS device/simulator XCFramework.

Requires an existing, complete WebRTC checkout. Never downloads a replacement or
uses the macOS dylib. All preparation and GN outputs live in that build checkout.
"""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from project_paths import MOBILE_ROOT as ROOT, SHARED_ROOT


def run(*args, cwd=None, capture=False):
    result = subprocess.run([str(value) for value in args], cwd=cwd, check=True,
                            text=True, capture_output=capture)
    return result.stdout.strip() if capture else None


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def verify_checkout(src, lock):
    for folder, expected in [(src, lock['revision']), (src / 'build', lock['build_revision'])]:
        if run('git', 'rev-parse', 'HEAD', cwd=folder, capture=True) != expected:
            raise ValueError('Pinned WebRTC checkout mismatch: ' + str(folder))
    if digest(src / 'DEPS') != lock['deps_sha256']:
        raise ValueError('Pinned WebRTC DEPS hash mismatch')
    for name in ['buildtools/mac/gn', 'third_party/ninja/ninja', 'api/audio/audio_device.h',
                 'third_party/llvm-build/Release+Asserts/bin/clang']:
        if not (src / name).is_file():
            raise ValueError('Complete WebRTC checkout required; missing ' + name)


def stage_sources(src):
    stage = src / 'captionvox_mobile_media'
    marker = stage / '.captionvox-mobile-owner'
    if stage.exists() and (not marker.is_file() or marker.read_text() != str(ROOT)):
        raise ValueError('Refusing to replace an unrelated checkout directory: ' + str(stage))
    stage.mkdir(exist_ok=True)
    marker.write_text(str(ROOT))
    for name in ['captionvox_media.h', 'captionvox_media.mm', 'application_adm.cc', 'application_adm.h', 'headless_pcm_pump.h']:
        shutil.copyfile(SHARED_ROOT / 'native' / name, stage / name)
    # This is a derived build copy, not a fork of the shared media source.
    peer = (stage / 'captionvox_media.mm').read_text()
    old = 'auto native=webrtc::CreateAudioDeviceModule(env,webrtc::AudioDeviceModule::kPlatformDefaultAudio);'
    if peer.count(old) != 1:
        raise ValueError('Shared ADM construction changed; review the iOS adaptation')
    peer = peer.replace('#include "captionvox_media.h"', '#include "captionvox_media.h"\n#include "output_only_adm.h"')
    peer = peer.replace(old, 'auto native=callback ? cv::CreateHeadlessIOSADM(callback,context) : cv::CreateOutputOnlyIOSADM();')
    peer = peer.replace('#include \"api/audio/create_audio_device_module.h\"\n', '')
    (stage / 'captionvox_media.mm').write_text(peer)
    header = (stage / 'application_adm.h').read_text()
    anchor = '  std::optional<Stats> GetStats() const override'
    if header.count(anchor) != 1:
        raise ValueError('Shared ADM interface changed; review the iOS adaptation')
    methods = '''  int GetPlayoutAudioParameters(webrtc::AudioParameters* value) const override { return output_->GetPlayoutAudioParameters(value); }
  int GetRecordAudioParameters(webrtc::AudioParameters* value) const override { value->reset(24000, 1, size_t(240)); return 0; }
'''
    (stage / 'application_adm.h').write_text(header.replace(anchor, methods + anchor))
    for name in ['output_only_adm.mm', 'output_only_adm.h', 'BUILD.gn']:
        shutil.copyfile(ROOT / 'native' / name, stage / name)
    shutil.copyfile(ROOT / 'native/tests/media_link_check.cc', stage / 'media_link_check.cc')
    return stage


def support_archives(src, output):
    # GN's complete_static_lib deliberately leaves Rust rlibs and the implicit
    # Chromium C++ runtime on the final executable link line. Keep that pinned
    # link graph as the dependency owner instead of maintaining a crate list.
    graph = output / 'obj/captionvox_mobile_media/captionvox_media_link_check.ninja'
    lines = graph.read_text().splitlines()
    def variable(name):
        matches = [line.split(' = ', 1)[1].split() for line in lines
                   if line.startswith('  ' + name + ' = ')]
        if len(matches) != 1:
            raise ValueError('Pinned GN link graph changed: ' + name)
        return matches[0]
    archives = [output / path for path in variable('rlibs')]
    for label in ['//buildtools/third_party/libc++', '//buildtools/third_party/libc++abi']:
        paths = run(src / 'buildtools/mac/gn', 'desc', output, label, 'outputs',
                    '--root-target=//captionvox_mobile_media',
                    '--root-pattern=//captionvox_mobile_media:*', cwd=src, capture=True).splitlines()
        if len(paths) != 1 or not paths[0].startswith('//'):
            raise ValueError('Expected one pinned C++ runtime archive: ' + label)
        archives.append(src / paths[0][2:])
    builtins = [output / path for path in variable('libs') if path.endswith('.a')]
    expected_runtime = 'libclang_rt.iossim.a' if output.name.endswith('simulator') else 'libclang_rt.ios.a'
    if len(builtins) != 1 or builtins[0].name != expected_runtime:
        raise ValueError('Expected the pinned iOS compiler runtime')
    runtime = output / 'compiler-rt-arm64.a'
    run('/usr/bin/xcrun', 'lipo', '-thin', 'arm64', builtins[0], '-output', runtime)
    archives.append(runtime)
    if not all(path.is_file() for path in archives):
        raise ValueError('A native runtime dependency was not built')
    return archives


def materialize_archive(src, thin, destination, support):
    # GN uses thin archives referencing its object directories. XCFrameworks
    # must contain regular archives that still link after moving the bundle.
    llvm_ar = src / 'third_party/llvm-build/Release+Asserts/bin/llvm-ar'
    unstripped = destination.with_suffix('.unstripped.a')
    script = 'CREATE "' + str(unstripped) + '"\n'
    script += ''.join('ADDLIB "' + str(path) + '"\n' for path in [thin, *support])
    script += 'SAVE\nEND\n'
    subprocess.run([str(llvm_ar), '-M'], input=script, text=True, cwd=thin.parent, check=True)
    # Rust's prebuilt stdlib carries >100 MB of debugging information per slice.
    # Retain link symbols and code, remove debug sections only.
    run('/usr/bin/xcrun', 'strip', '-S', '-o', destination, unstripped, capture=True)
    with destination.open('rb') as stream:
        if stream.read(8) != b'!<arch>\n':
            raise ValueError('Expected a relocatable, regular static archive')
    return destination


def check_archive_link(src, stage, library, environment):
    sdk = 'iphoneos' if environment == 'device' else 'iphonesimulator'
    target = 'arm64-apple-ios27.0' + ('-simulator' if environment == 'simulator' else '')
    sdk_path = run('/usr/bin/xcrun', '--sdk', sdk, '--show-sdk-path', capture=True)
    run('/usr/bin/xcrun', '--sdk', sdk, 'clang++', '-target', target,
        '-isysroot', sdk_path, '-I', stage, stage / 'media_link_check.cc', library,
        '-framework', 'AudioToolbox', '-framework', 'AVFoundation',
        '-framework', 'Security', '-framework', 'Foundation',
        '-o', library.parent / 'captionvox-media-archive-link-check')


def generate_notices(src, destination):
    # Reuse upstream's license ownership/mapping. Only adapt its GN invocation
    # to the same explicit mobile root used to build the library.
    tool = src / 'tools_webrtc/libs/generate_licenses.py'
    specification = importlib.util.spec_from_file_location('captionvox_webrtc_licenses', tool)
    module = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(module)
    def mobile_gn(buildfile_dir, target):
        return run(src / 'buildtools/mac/gn', 'desc', '--all', '--format=json',
                   buildfile_dir, target, '--root-target=//captionvox_mobile_media',
                   '--root-pattern=//captionvox_mobile_media:*', cwd=src, capture=True)
    module.LicenseBuilder._run_gn = staticmethod(mobile_gn)
    builder = module.LicenseBuilder([str(src / 'out/CaptionVoxMobile-device'),
                                     str(src / 'out/CaptionVoxMobile-simulator')],
                                    ['//captionvox_mobile_media:captionvox_media_link_check'])
    builder.generate_license_text(str(destination))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--checkout', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'Artifacts/CaptionVoxMedia.xcframework')
    parser.add_argument('--jobs', type=int, default=6)
    parser.add_argument('--verify-only', action='store_true')
    parser.add_argument('--generate-only', action='store_true')
    parser.add_argument('--platform', choices=['device', 'simulator', 'all'], default='all')
    args = parser.parse_args()
    if args.jobs < 1 or args.jobs > 32:
        parser.error('--jobs must be between 1 and 32')
    lock = json.loads((SHARED_ROOT / 'native/webrtc-lock.json').read_text())
    src = args.checkout.resolve()
    verify_checkout(src, lock)
    if args.verify_only:
        print('PASS: existing checkout matches pinned WebRTC and build revisions')
        return
    if args.output.exists():
        parser.error('Existing XCFramework retained; choose a new --output')
    stage = stage_sources(src)
    # Xcode flattens static XCFramework HeadersPath directories into Products.
    # Namespace the actual files so our runtime framework can be processed too.
    header = stage / 'include'
    module_headers = header / 'CaptionVoxMedia'
    module_headers.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(SHARED_ROOT / 'native/captionvox_media.h', module_headers / 'captionvox_media.h')
    (module_headers / 'module.modulemap').write_text('module CaptionVoxMedia { header "captionvox_media.h" export * }\n')
    platforms = ['device', 'simulator'] if args.platform == 'all' else [args.platform]
    libraries = []
    receipts = []
    for environment in platforms:
        output = src / 'out' / ('CaptionVoxMobile-' + environment)
        gn = ' '.join([
            'is_debug=false', 'target_os="ios"', 'target_cpu="arm64"',
            'target_environment="' + environment + '"', 'ios_deployment_target="27.0"',
            'rtc_include_tests=false', 'rtc_build_examples=false', 'rtc_use_h264=false',
            'rtc_include_internal_audio_device=false',
            'rtc_enable_objc_symbol_export=false', 'ios_enable_code_signing=false', 'use_remoteexec=false', 'use_siso=false',
            'symbol_level=0', 'enable_dsyms=false', 'enable_stripping=false',
        ])
        run(src / 'buildtools/mac/gn', 'gen', output, '--root-target=//captionvox_mobile_media', '--root-pattern=//captionvox_mobile_media:*', '--args=' + gn, cwd=src)
        if args.generate_only:
            print('PASS: generated iOS ' + environment + ' GN graph')
            continue
        run(src / 'third_party/ninja/ninja', '-C', output, '-j', args.jobs,
            'captionvox_mobile_media:captionvox_media',
            'captionvox_mobile_media:captionvox_media_link_check', cwd=src)
        library = output / 'obj/captionvox_mobile_media/libCaptionVoxMedia.a'
        if not library.is_file():
            raise ValueError('Expected complete static library missing: ' + str(library))
        regular = materialize_archive(src, library, output / 'libCaptionVoxMedia.a',
                                      support_archives(src, output))
        check_archive_link(src, stage, regular, environment)
        libraries.extend(['-library', str(regular), '-headers', str(header)])
        receipts.append({'environment': environment, 'gn_args': gn, 'sha256': digest(regular),
                         'archive_link_check': 'PASS'})
    if args.generate_only:
        return
    if args.platform != 'all':
        print('Built one platform for inspection. Run with --platform all to assemble the XCFramework.')
        return
    args.output.parent.mkdir(parents=True, exist_ok=True)
    license_folder = args.output.parent / 'CaptionVoxMedia-Licenses'
    license_folder.mkdir(exist_ok=True)
    shutil.copyfile(src / 'LICENSE', license_folder / 'WEBRTC-LICENSE.txt')
    shutil.copyfile(src / 'PATENTS', license_folder / 'WEBRTC-PATENTS.txt')
    generate_notices(src, license_folder)
    run('/usr/bin/xcodebuild', '-create-xcframework', *libraries, '-output', args.output)
    receipt = {**lock, 'platforms': receipts,
               'shared_sources': {name: digest(SHARED_ROOT / 'native' / name) for name in
                                  ['captionvox_media.mm', 'application_adm.cc', 'application_adm.h', 'captionvox_media.h', 'headless_pcm_pump.h']},
               'ios_sources': {str(p.relative_to(ROOT / 'native')): digest(p)
                               for p in sorted((ROOT / 'native').rglob('*')) if p.is_file()}}
    (args.output.parent / 'media-receipt.json').write_text(json.dumps(receipt, indent=2) + '\n')
    print('Built', args.output)


if __name__ == '__main__':
    main()
