# FielvioPhone

**Two-way spoken translation for outbound iPhone calls**

SwiftUI · Rust · WebRTC · OpenAI · Node.js · WebSockets · Telnyx

A Polish speaker calls a repair shop in Germany. The caller hears the shop’s replies in Polish, and the shop hears the caller in German on a regular phone. Each direction has its own translation session. The caller can adjust how much of the original speech remains audible alongside the translated voice.

## The path of a call

```mermaid
flowchart TD
    Mic["iPhone microphone"] --> Out["Outbound translation and mix"]
    Out -->|"24 kHz PCM"| Gateway["Calling gateway"]
    Gateway <-->|"8 kHz PCMU"| Telnyx["Telnyx and telephone network"]
    Gateway -->|"Remote audio"| In["Inbound translation and mix"]
    In --> Ear["iPhone playback"]
```

The iPhone starts both sessions before opening the call socket. It controls the audio mix and keeps OpenAI credentials on the device. The [gateway](services/calling/src/call-service.js) converts audio formats and manages a single active call per installation. The same call logic runs on Node.js with a file journal or in a Cloudflare Durable Object with SQLite.

## Engineering focus

A lost response during dialing leaves the caller unsure whether the other phone is already ringing. The gateway journals the request so it can reconcile call state without blindly repeating the dial. Tests use a simulated operator for WebSocket audio, authentication, call limits and recovery. Live carrier routing and speech quality require a separate device test.

## Run the gateway tests

Use Node.js 22+ and npm. These tests do not require a paid phone call.

```sh
cd services/calling
npm ci --ignore-scripts
npm run test:all
```

## Build the iPhone interface

From the repository root on macOS, use Xcode 27+, the iOS 27 SDK and Python 3.

```sh
python3 vendor/verify_mobile_core.py
python3 captionvoxmobile/scripts/build.py --destination simulator --allow-unavailable-native
```

## What you need for a live call

- **Gateway** — copy [the environment template](services/calling/.env.example) to `services/calling/.env`. Supply your Telnyx API key, connection ID, caller number, webhook public key, public HTTPS origin, random client token and permitted destinations. Configure HTTPS and WebSocket forwarding. Follow the [gateway guide](services/calling/README.md) for startup and optional OAuth settings.
- **Device** — build the pinned [Rust](captionvoxmobile/runtime/README.md) and [WebRTC](captionvoxmobile/native/README.md) libraries and use your own Apple signing team for a [physical iPhone build](captionvoxmobile/README.md). Sign in to your OpenAI account. Configure the gateway URL and installation access code on the phone.
- **Credentials** — keep the Telnyx API key exclusively on the gateway. Never commit `.env`, account tokens or signing keys. Live calls incur provider charges.

[Audio transport](captionvoxmobile/Sources/Platform/CallGatewayTransport.swift) · [Audio conversion](services/calling/src/audio.js) · [Polish overview](README.pl.md)

## License

Original app code is [MIT licensed](LICENSE). The runtime retains [Apache 2.0](captionvoxmobile/runtime/LICENSE-APACHE) and its [NOTICE](captionvoxmobile/runtime/NOTICE). [WebRTC and dependency notices](vendor/mobile-core/runtime/native/) apply separately.
