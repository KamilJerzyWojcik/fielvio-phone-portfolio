#!/usr/bin/env python3
"""Generate a small, dependency-free Xcode project. Shared Swift code also builds via SPM."""
from pathlib import Path
import hashlib
import json
import plistlib
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from localization_contract import privacy_strings, MICROPHONE_DESCRIPTION_BUILD_SETTING, microphone_description

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "FielvioPhone.xcodeproj"

def ident(name):
    return hashlib.sha256(name.encode()).hexdigest()[:24].upper()

def quote(value):
    return json.dumps(str(value))

def write_privacy_localizations(catalog, languages, directory):
    """Replace generated privacy locales so removed languages do not linger."""
    codes = {language['code'] for language in languages}
    for path in directory.glob('*.lproj'):
        if path.is_dir() and path.stem not in codes:
            shutil.rmtree(path)
    paths = []
    for language in languages:
        code = language['code']
        path = directory / f'{code}.lproj/InfoPlist.strings'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(privacy_strings(catalog, code), encoding='utf-8')
        paths.append((code, path))
    return paths

def generate():
    objects = []
    def obj(key, value):
        objects.append(f"{ident(key)} = {{ {value} }};")
        return ident(key)
    def localization_phase(key):
        script = ('/usr/bin/env python3 -B "$SRCROOT/scripts/prune_bundle_localizations.py" '
                  '--build-directory "$TARGET_BUILD_DIR" --wrapper-name "$WRAPPER_NAME" '
                  '--bundle-identifier "$PRODUCT_BUNDLE_IDENTIFIER"\n')
        inputs = ['$(SRCROOT)/scripts/prune_bundle_localizations.py',
                  '$(TARGET_BUILD_DIR)/$(WRAPPER_NAME)/Generated/languages.json',
                  '$(TARGET_BUILD_DIR)/$(WRAPPER_NAME)/Info.plist']
        return obj(key, 'isa = PBXShellScriptBuildPhase; buildActionMask = 2147483647; '
                   'name = "Prune inactive app localizations"; alwaysOutOfDate = 1; files = (); '
                   f'inputPaths = ({",".join(quote(path) for path in inputs)}); outputPaths = (); '
                   f'shellPath = /bin/sh; shellScript = {quote(script)}; '
                   'showEnvVarsInLog = 0; runOnlyForDeploymentPostprocessing = 0;')
    def localization_contract_phase(key):
        script = '/usr/bin/env python3 -B "$SRCROOT/scripts/localization_contract.py"\n'
        return obj(key, 'isa = PBXShellScriptBuildPhase; buildActionMask = 2147483647; '
                   'name = "Validate localization contract"; alwaysOutOfDate = 1; files = (); '
                   'inputPaths = (); outputPaths = (); shellPath = /bin/sh; '
                   f'shellScript = {quote(script)}; showEnvVarsInLog = 0; runOnlyForDeploymentPostprocessing = 0;')
    refs, sources, resources, frameworks, ui_sources, host_sources, app_test_sources = [], [], [], [], [], [], []
    def file(path, kind, phase):
        reference = obj("ref:" + path, f'isa = PBXFileReference; lastKnownFileType = {quote(kind)}; path = {quote(path)}; sourceTree = SOURCE_ROOT;')
        refs.append(reference)
        build = obj("build:" + path, f"isa = PBXBuildFile; fileRef = {reference};")
        phase.append(build)
        return reference
    for path in sorted((ROOT / "Sources").rglob("*.swift")):
        file(str(path.relative_to(ROOT)), "sourcecode.swift", sources)
        relative = str(path.relative_to(ROOT))
        if relative.startswith(("Sources/UI/", "Sources/Core/")) or relative in ("Sources/App/MobileScreenModel.swift", "Sources/App/MobileResources.swift", "Sources/App/CallContactStore.swift", "Sources/App/CallContextStore.swift"):
            host_sources.append(sources[-1])
    for path in sorted((ROOT / "Tests/UIHost").rglob("*.swift")):
        file(str(path.relative_to(ROOT)), "sourcecode.swift", host_sources)
    for path in sorted((ROOT / "Tests/AppTests").rglob("*.swift")):
        file(str(path.relative_to(ROOT)), "sourcecode.swift", app_test_sources)
    for path in sorted((ROOT / "Tests/UITests").rglob("*.swift")):
        file(str(path.relative_to(ROOT)), "sourcecode.swift", ui_sources)
    file("Resources/Localizable.xcstrings", "text.json.xcstrings", resources)
    file("Resources/Generated", "folder", resources)
    file("Resources/PrivacyInfo.xcprivacy", "text.xml", resources)
    assets = ROOT / "Resources/Assets.xcassets"
    icon = assets / "BrandIcon.imageset"; icon.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(ROOT / "Resources/AppIcon.png", icon / "BrandIcon.png")
    (assets / "Contents.json").write_text(json.dumps({"info": {"author": "xcode", "version": 1}}))
    (icon / "Contents.json").write_text(json.dumps({"images": [{"idiom": "universal", "filename": "BrandIcon.png"}], "info": {"author": "xcode", "version": 1}}))
    appicon = assets / "AppIcon.appiconset"; appicon.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(ROOT / "Resources/AppIcon.png", appicon / "AppIcon.png")
    subprocess.run(['/usr/bin/sips', '--resampleHeightWidth', '1024', '1024', str(appicon / 'AppIcon.png')], check=True, stdout=subprocess.DEVNULL)
    (appicon / "Contents.json").write_text(json.dumps({"images": [{"idiom": "universal", "platform": "ios", "size": "1024x1024", "filename": "AppIcon.png"}], "info": {"author": "xcode", "version": 1}}))
    file("Resources/Assets.xcassets", "folder.assetcatalog", resources)
    catalog = json.loads((ROOT / "Resources/Localizable.xcstrings").read_text())
    languages = json.loads((ROOT / "Resources/Generated/languages.json").read_text())["languages"]
    variants = []
    for code, path in write_privacy_localizations(catalog, languages, ROOT / 'Resources/Privacy'):
        variants.append(obj("privacy:" + code, f'isa = PBXFileReference; lastKnownFileType = text.plist.strings; name = {quote(code)}; path = {quote(str(path.relative_to(ROOT)))}; sourceTree = SOURCE_ROOT;'))
    variant = obj("privacy", 'isa = PBXVariantGroup; name = InfoPlist.strings; sourceTree = "<group>"; children = (' + ','.join(variants) + ');')
    refs.append(variant); resources.append(obj("privacybuild", f"isa = PBXBuildFile; fileRef = {variant};"))
    for name in ["CaptionVoxRuntime", "CaptionVoxMedia"]:
        if (ROOT / f"Artifacts/{name}.xcframework").is_dir():
            file(f"Artifacts/{name}.xcframework", "wrapper.xcframework", frameworks)
    for name in ["AVFoundation", "AudioToolbox", "CoreAudio", "CoreMedia", "Foundation", "UIKit", "Security", "SwiftUI"]:
        key = "sdk:" + name
        reference = obj(key, f'isa = PBXFileReference; lastKnownFileType = wrapper.framework; path = System/Library/Frameworks/{name}.framework; sourceTree = SDKROOT;')
        refs.append(reference); frameworks.append(obj("build:" + key, f"isa = PBXBuildFile; fileRef = {reference};"))
    product = obj("product", 'isa = PBXFileReference; explicitFileType = wrapper.application; path = FielvioPhone.app; sourceTree = BUILT_PRODUCTS_DIR;')
    test_product = obj("uitestproduct", 'isa = PBXFileReference; explicitFileType = wrapper.cfbundle; path = FielvioPhoneUITests.xctest; sourceTree = BUILT_PRODUCTS_DIR;')
    host_product = obj("hostproduct", 'isa = PBXFileReference; explicitFileType = wrapper.application; path = FielvioPhoneUITestHost.app; sourceTree = BUILT_PRODUCTS_DIR;')
    app_tests_product = obj("apptestsproduct", 'isa = PBXFileReference; explicitFileType = wrapper.cfbundle; path = FielvioPhoneAppTests.xctest; sourceTree = BUILT_PRODUCTS_DIR;')
    products = obj("products", f'isa = PBXGroup; name = Products; children = ({product},{test_product},{host_product},{app_tests_product}); sourceTree = "<group>";')
    group = obj("group", 'isa = PBXGroup; children = (' + ','.join(refs + [products]) + '); sourceTree = "<group>";')
    phases = [localization_contract_phase('phase:localization-contract')]
    for name, kind, builds in [("sources", "PBXSourcesBuildPhase", sources), ("resources", "PBXResourcesBuildPhase", resources), ("frameworks", "PBXFrameworksBuildPhase", frameworks)]:
        phases.append(obj("phase:" + name, f'isa = {kind}; buildActionMask = 2147483647; files = ({",".join(builds)}); runOnlyForDeploymentPostprocessing = 0;'))
    phases.append(localization_phase('phase:localizations'))
    ui_phase = obj("phase:uitests", f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(ui_sources)}); runOnlyForDeploymentPostprocessing = 0;')
    target_configs, project_configs, ui_configs = [], [], []
    for name in ["Debug", "Release"]:
        settings = {
            "PRODUCT_NAME": "FielvioPhone", "PRODUCT_BUNDLE_IDENTIFIER": "pl.fielvio.phone",
            "FIELVIO_PHONE_CALLING_URL": "",
            "IPHONEOS_DEPLOYMENT_TARGET": "27.0", "SDKROOT": "iphoneos", "SWIFT_VERSION": "5.0",
            "ARCHS": "arm64",
            "TARGETED_DEVICE_FAMILY": "1", "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
            "GENERATE_INFOPLIST_FILE": "YES", "INFOPLIST_KEY_CFBundleDisplayName": "FielvioPhone",
            "INFOPLIST_FILE": "Resources/Info.plist", "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
            "INFOPLIST_KEY_UIApplicationSceneManifest_Generation": "YES", "INFOPLIST_KEY_UILaunchScreen_Generation": "YES",
            "MARKETING_VERSION": "1.0", "CURRENT_PROJECT_VERSION": "2", "CODE_SIGN_STYLE": "Automatic",
            "CODE_SIGN_IDENTITY[sdk=iphonesimulator*]": "-", "CODE_SIGN_STYLE[sdk=iphonesimulator*]": "Manual",
            "CLANG_CXX_LANGUAGE_STANDARD": "c++20", "ENABLE_BITCODE": "NO", "SWIFT_EMIT_LOC_STRINGS": "NO",
            "SWIFT_INCLUDE_PATHS": "$(inherited) $(BUILT_PRODUCTS_DIR)/include/CaptionVoxRuntime $(BUILT_PRODUCTS_DIR)/include/CaptionVoxMedia",
            "HEADER_SEARCH_PATHS": "$(inherited) $(BUILT_PRODUCTS_DIR)/include/CaptionVoxRuntime $(BUILT_PRODUCTS_DIR)/include/CaptionVoxMedia",
            "SWIFT_OPTIMIZATION_LEVEL": "-Onone" if name == "Debug" else "-O",
            "ENABLE_TESTABILITY": "YES" if name == "Debug" else "NO",
            "INFOPLIST_KEY_UISupportedInterfaceOrientations": "UIInterfaceOrientationPortrait UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight",
            MICROPHONE_DESCRIPTION_BUILD_SETTING: microphone_description(catalog, 'en'),
        }
        values = ''.join(f'{quote(key)} = {quote(value)};' for key, value in settings.items())
        values += 'OTHER_LDFLAGS = ("-lc++", "-ObjC");'
        target_configs.append(obj("targetconfig:" + name, f'isa = XCBuildConfiguration; name = {name}; buildSettings = {{ {values} }};'))
        project_configs.append(obj("projectconfig:" + name, f'isa = XCBuildConfiguration; name = {name}; buildSettings = {{ CLANG_ENABLE_MODULES = YES; }};'))
        ui_settings = {"PRODUCT_NAME": "FielvioPhoneUITests", "PRODUCT_BUNDLE_IDENTIFIER": "pl.fielvio.phone.uitests", "IPHONEOS_DEPLOYMENT_TARGET": "27.0", "SDKROOT": "iphoneos", "SWIFT_VERSION": "5.0", "ARCHS": "arm64", "TARGETED_DEVICE_FAMILY": "1", "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator", "GENERATE_INFOPLIST_FILE": "YES", "CODE_SIGN_STYLE": "Automatic", "TEST_TARGET_NAME": "FielvioPhoneUITestHost", "SWIFT_OPTIMIZATION_LEVEL": "-Onone"}
        ui_settings.update({"CODE_SIGN_IDENTITY[sdk=iphonesimulator*]": "-", "CODE_SIGN_STYLE[sdk=iphonesimulator*]": "Manual"})
        ui_values = ''.join(f'{quote(key)} = {quote(value)};' for key, value in ui_settings.items())
        ui_configs.append(obj("uitestconfig:" + name, f'isa = XCBuildConfiguration; name = {name}; buildSettings = {{ {ui_values} }};'))
    for key, configs in [("targetconfigs", target_configs), ("projectconfigs", project_configs), ("uitestconfigs", ui_configs)]:
        obj(key, f'isa = XCConfigurationList; buildConfigurations = ({",".join(configs)}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
    target = obj("target", f'isa = PBXNativeTarget; name = FielvioPhone; productName = FielvioPhone; productReference = {product}; productType = "com.apple.product-type.application"; buildConfigurationList = {ident("targetconfigs")}; buildPhases = ({",".join(phases)}); buildRules = (); dependencies = ();')
    def dependency_for(key, target_id, target_name):
        proxy = obj(key + "proxy", f'isa = PBXContainerItemProxy; containerPortal = {ident("project")}; proxyType = 1; remoteGlobalIDString = {target_id}; remoteInfo = {target_name};')
        return obj(key + "dependency", f'isa = PBXTargetDependency; target = {target_id}; targetProxy = {proxy};')
    def auxiliary_target(key, name, bundle, product_id, source_builds, is_app, dependencies=()):
        phase = obj(key + "sources", f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(source_builds)}); runOnlyForDeploymentPostprocessing = 0;')
        phase_ids = [localization_contract_phase(key + 'localization-contract'), phase] if is_app else [phase]
        if is_app:
            phase_ids.append(obj(key + "resources", f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(resources)}); runOnlyForDeploymentPostprocessing = 0;'))
            phase_ids.append(localization_phase(key + 'localizations'))
        configs = []
        for configuration in ("Debug", "Release"):
            values = {"PRODUCT_NAME": name, "PRODUCT_BUNDLE_IDENTIFIER": bundle, "IPHONEOS_DEPLOYMENT_TARGET": "27.0", "SDKROOT": "iphoneos", "SWIFT_VERSION": "5.0", "ARCHS": "arm64", "TARGETED_DEVICE_FAMILY": "1", "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator", "GENERATE_INFOPLIST_FILE": "YES", "CODE_SIGN_STYLE": "Automatic", "CODE_SIGN_IDENTITY[sdk=iphonesimulator*]": "-", "CODE_SIGN_STYLE[sdk=iphonesimulator*]": "Manual", "SWIFT_OPTIMIZATION_LEVEL": "-Onone", "ENABLE_TESTABILITY": "YES", "SWIFT_EMIT_LOC_STRINGS": "NO"}
            if is_app:
                values.update({"INFOPLIST_KEY_CFBundleDisplayName": "FielvioPhone UI", "INFOPLIST_KEY_UIApplicationSceneManifest_Generation": "YES", "INFOPLIST_KEY_UILaunchScreen_Generation": "YES", "INFOPLIST_KEY_UISupportedInterfaceOrientations": "UIInterfaceOrientationPortrait UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight", "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon"})
            else:
                values.update({"TEST_HOST": "$(BUILT_PRODUCTS_DIR)/FielvioPhone.app/FielvioPhone", "BUNDLE_LOADER": "$(TEST_HOST)"})
            encoded = ''.join(f'{quote(k)} = {quote(v)};' for k, v in values.items())
            configs.append(obj(key + configuration, f'isa = XCBuildConfiguration; name = {configuration}; buildSettings = {{ {encoded} }};'))
        config = obj(key + "configs", f'isa = XCConfigurationList; buildConfigurations = ({",".join(configs)}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
        kind = "application" if is_app else "bundle.unit-test"
        return obj(key, f'isa = PBXNativeTarget; name = {name}; productName = {name}; productReference = {product_id}; productType = "com.apple.product-type.{kind}"; buildConfigurationList = {config}; buildPhases = ({",".join(phase_ids)}); buildRules = (); dependencies = ({",".join(dependencies)});')
    host_target = auxiliary_target("hosttarget", "FielvioPhoneUITestHost", "pl.fielvio.phone.uihost", host_product, host_sources, True)
    app_test_dependency = dependency_for("apptests", target, "FielvioPhone")
    app_tests_target = auxiliary_target("appteststarget", "FielvioPhoneAppTests", "pl.fielvio.phone.apptests", app_tests_product, app_test_sources, False, (app_test_dependency,))
    host_dependency = dependency_for("hostuitests", host_target, "FielvioPhoneUITestHost")
    ui_target = obj("uitesttarget", f'isa = PBXNativeTarget; name = FielvioPhoneUITests; productName = FielvioPhoneUITests; productReference = {test_product}; productType = "com.apple.product-type.bundle.ui-testing"; buildConfigurationList = {ident("uitestconfigs")}; buildPhases = ({ui_phase}); buildRules = (); dependencies = ({host_dependency});')
    obj("project", f'isa = PBXProject; attributes = {{ LastUpgradeCheck = 2700; TargetAttributes = {{ {ui_target} = {{ TestTargetID = {host_target}; }}; {app_tests_target} = {{ TestTargetID = {target}; }}; }}; }}; buildConfigurationList = {ident("projectconfigs")}; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; knownRegions = ({",".join(quote(x["code"]) for x in languages)}); mainGroup = {group}; productRefGroup = {products}; projectDirPath = ""; projectRoot = ""; targets = ({target},{ui_target},{host_target},{app_tests_target});')
    PROJECT.mkdir(exist_ok=True)
    (PROJECT / "project.pbxproj").write_text('// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n' + '\n'.join(objects) + f'\n}}; rootObject = {ident("project")}; }}\n')
    schemes = PROJECT / "xcshareddata/xcschemes"; schemes.mkdir(parents=True, exist_ok=True)
    reference = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="FielvioPhone.app" BlueprintName="FielvioPhone" ReferencedContainer="container:FielvioPhone.xcodeproj"/>'
    ui_reference = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{ui_target}" BuildableName="FielvioPhoneUITests.xctest" BlueprintName="FielvioPhoneUITests" ReferencedContainer="container:FielvioPhone.xcodeproj"/>'
    app_tests_reference = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{app_tests_target}" BuildableName="FielvioPhoneAppTests.xctest" BlueprintName="FielvioPhoneAppTests" ReferencedContainer="container:FielvioPhone.xcodeproj"/>'
    test_action = f'<TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB"><Testables><TestableReference skipped="NO" parallelizable="NO">{app_tests_reference}</TestableReference><TestableReference skipped="NO" parallelizable="NO">{ui_reference}</TestableReference></Testables></TestAction>'
    (schemes / "FielvioPhone.xcscheme").write_text(f'<?xml version="1.0" encoding="UTF-8"?><Scheme LastUpgradeVersion="2700" version="1.3"><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{reference}</BuildActionEntry></BuildActionEntries></BuildAction>{test_action}<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{reference}</BuildableProductRunnable></LaunchAction><ProfileAction buildConfiguration="Release"><BuildableProductRunnable>{reference}</BuildableProductRunnable></ProfileAction><AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/></Scheme>')
    print(PROJECT)

if __name__ == "__main__":
    generate()
