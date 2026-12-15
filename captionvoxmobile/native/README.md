# iOS media engine

FielvioPhone builds the pinned WebRTC revision from `vendor/mobile-core/native/webrtc-lock.json`. It reuses the canonical `captionvox_media` C ABI, `PeerConnection`, DataChannel, NetEq and `ApplicationADM` source files. The desktop macOS `.dylib` is not an iOS input.

For screen capture, `output_only_adm.mm` replaces the default platform ADM with a RemoteIO output renderer. Physical input bus 1 is explicitly disabled; no microphone callback is installed. It does not configure or activate AVAudioSession. The screen-capture owner activates `.playback` with `.mixWithOthers`; that path must not substitute `.playAndRecord` or `.voiceChat`.

Calls use the additive `cv_media_create_headless` constructor. Its two WebRTC peers create no RemoteIO unit and do not touch AVAudioSession. Each peer pulls decoded PCM16 mono 24 kHz every 10 ms on its own worker and invokes a synchronous borrowed-buffer callback. A scheduling stall resets the deadline without a catch-up burst. Callback consumers must return promptly and must not destroy their own peer. `cv_media_destroy` joins the worker before returning. Callback PCM does not enter the JSON event queue. Desktop builds retain ABI version 1 and return null for this iOS-only constructor.

`CallAudioDevice` is the separate, single physical input/output owner for calls. Its AVAudioEngine uses voice processing with `.playAndRecord`/`.voiceChat`, captures microphone Float32 mono 24 kHz, and renders the incoming translation from a bounded PCM buffer. Native call peers remain headless. The call coordinator fences both input paths and both translated output paths synchronously before awaiting cleanup. This does not change ScreenCaptureService or its permission flow.

## Build

Use an existing complete checkout at the exact pinned revisions. The script does not download or reset dependencies:

```sh
python3 captionvoxmobile/scripts/build_media.py --checkout /absolute/path/to/webrtc/src --verify-only
python3 captionvoxmobile/scripts/build_media.py --checkout /absolute/path/to/webrtc/src --jobs 4
```

The default result is `captionvoxmobile/Artifacts/CaptionVoxMedia.xcframework`, containing arm64 device and arm64 Simulator static slices. GN's thin archive is converted to a self-contained regular archive before packaging, so the result does not depend on the build checkout's object paths. Headers use `include/CaptionVoxMedia` to coexist with the runtime XCFramework in Xcode's Products directory. An existing XCFramework is retained; choose another `--output` for a separate build. `--generate-only` creates only the GN graph; `--platform device` or `--platform simulator` builds only that slice for investigation.

Preparation copies shared sources into the checkout's `captionvox_mobile_media` build folder, checks the adaptation anchors and changes the factory to the output-only backend. The generated copy also implements the two additional iOS AudioDeviceModule parameter methods. The source files under vendor/mobile-core are left untouched. GN starts from the mobile target with an explicit root pattern, preserving unrelated desktop targets. Its internal hardware audio device is disabled with `rtc_include_internal_audio_device=false`; only the application-owned renderer is built. GN outputs have separate `CaptionVoxMobile-device` and `CaptionVoxMobile-simulator` directories. No signing identity is required for static libraries; the final app owns signing.

Transitive frameworks reported by the pinned device GN graph: AudioToolbox, AVFoundation, Security and Foundation. The app must link C++/Objective-C runtime support. The GN graph also lists its pinned `libclang_rt.ios.a`; a final Xcode link is part of acceptance, not implied by an archive build. Upstream's license generator creates the accompanying third-party notices using the same mobile GN root.

## Swift call audio and media contract

`CallAudioDevice` owns the local iOS microphone and speaker graph with voice processing. `CallTranslationBridge` holds two headless media instances. Each receives Float32 mono PCM at 24 kHz, returns translated PCM and reports its lifecycle independently. The call model admits audio after readiness and carrier connection. Muting and termination close admission before teardown.

The C ABI remains version 1. JSON commands are `answer` (SDP), `start`, `gain` and `stats`. Input enters `cv_media_append`; it returns 1 only when accepted. Use `cv_media_snapshot` for counters and `cv_media_mute` to close the output gate permanently for that media instance. Gain defaults to zero; do not call the permanent mute during startup. Stop must close the Swift PCM admission gate before muting or destroying media.

Poll events include `offer` with SDP, `connection` with detail, `channel` with detail, `data` with the raw DataChannel event JSON, errors and lifecycle markers. `cv_media_free` owns freeing returned strings. `cv_media_destroy` closes and destroys the instance; it is not a JSON command, and the destroyed handle must never be polled.

## Checks

The native link check verifies that the media library links with its required C++ and Rust runtime dependencies, including the additive headless constructor. The standalone headless-pump test verifies independent directions, PCM contents, bounded frame length, cadence after a stalled pull, and joined callback termination:

```sh
clang++ -std=c++20 -pthread -I vendor/mobile-core/native captionvoxmobile/native/tests/headless_pcm_pump_test.cc -o /tmp/cvx-headless-pump-test
/tmp/cvx-headless-pump-test
```

`CallAudioRoutingTests` and `CallTranslationBridgeIntegrationTests` cover PCM endianness, bounded playback, answer/mute/stop admission, reverse prompt selection, isolated translation directions, cancellation, and explicit unconfirmed-closure results using controlled endpoints. They do not establish a successful real account session or telephone call.

A wrapper-only incremental build must preserve its own receipt separately from `media-receipt.json`: verify the base archive hash, replace only named wrapper members, compare all untouched member payloads, link-check both architectures, and record the exact compiler, headers and commands. Such a receipt does not establish a fresh complete pinned WebRTC checkout build.

SDK typechecking and static library builds do not verify physical capture, audio routing, source coexistence, background delivery, latency or absence of feedback. These remain explicit device acceptance scenarios. Do not declare them PASS from the Simulator.
