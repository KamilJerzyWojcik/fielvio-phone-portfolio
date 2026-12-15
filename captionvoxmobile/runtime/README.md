# Experimental in-process Codex Live runtime

This is a thin native port of the device-code OAuth and FramelessBidi Live protocol leaves from the pinned CaptionVox Codex fork. It does not embed or launch the Codex CLI, `codex-core`, app-server, Python, V8, MCP, shell, an agent loop, or a Mac bridge. `PROVENANCE.json` records the upstream revision, patched source fingerprints and unported desktop features. Adapted OpenAI code is covered by `LICENSE-APACHE` and `NOTICE`.

## Build

Requires Rust/Cargo **1.95.0**, Xcode with the iOS 27 SDK, and Rust standard libraries for `aarch64-apple-ios` and `aarch64-apple-ios-sim`.

From the mobile project directory:

```sh
python3 scripts/build_runtime.py --install-targets
```

Use `--cargo /absolute/path/to/cargo` and optionally `--rustup /absolute/path/to/rustup` for an isolated toolchain. The compiler must be the pinned version. `CARGO_HOME` and `RUSTUP_HOME` can point to an existing developer cache. `--offline` refuses downloads. The builder writes a static `Artifacts/CaptionVoxRuntime.xcframework` with module `CaptionVoxRuntime` plus a source/library hash receipt. Intermediate files default to the system temporary directory. Existing XCFramework outputs are preserved; move them aside or choose `--output` after source changes.

Host checks:

```sh
cargo test --manifest-path runtime/Cargo.toml --locked
```

The checked-in Cargo lock pins the full small dependency graph and the OpenAI WebSocket fork. Building the library does not log in, connect to Live or touch a person's account. A successful XCFramework proves compilation, not service eligibility, media capture, background reliability or App Review acceptance.

## ABI v1

`include/captionvox_mobile_runtime.h` is the public owner of the C surface. A caller creates one opaque handle, submits JSON requests, polls allocated UTF-8 JSON strings, frees every returned string once, and finally destroys the handle without racing other calls. Submit returns `0` for accepted, `-1` for invalid handle/request and `-2` for duplicate/too many pending request IDs. Calls perform no synchronous network access. Request bodies are limited to 256 KiB; at most 32 requests may be pending. The event queue is bounded to 2048 records / 8 MiB; overflow is explicit and closes active media assurance rather than silently dropping an old transcript.

A request is `{ "id": "unique-id", "op": "operation", "params": {} }`. A response is `{ "id": "unique-id", "ok": true, "result": {} }` or `{ "id": "unique-id", "ok": false, "error": { "code": "SAFE_CODE", "message": "SAFE_CODE" } }`. Error messages never copy HTTP response bodies, URLs with credentials or OAuth secrets.

| Operation | Parameters and result |
| --- | --- |
| `capabilities`, `voices` | Returns ABI, pin, protocol v3, static v1 voice catalog, defaults and `experimental=true`. **Static catalog membership is not service access.** |
| `device_code_request` | Returns `verification_url`, `device_auth_id`, `user_code`, `interval`, `expires_in`. Only the caller-initiated login shows the code. |
| `device_code_complete` | Supply `device_auth_id`, `user_code`, `interval`; polls for up to 15 minutes, then performs one code exchange. Returns `access_token`, `refresh_token`, `id_token`, `account_id`, `expires_at`. |
| `auth_refresh` | Supply `refresh_token` and previous `id_token`/`account_id`; returns the same token shape. Missing rotation fields retain their previous value. |
| `live_start` | Supply `session_id`, `epoch_id`, `access_token`, `account_id`, `sdp`, `mode` (`captions`, `translated_captions`, `lector`), `model`, `voice`, `instructions`; optional `prompt` overrides instructions, and `initial_items` maps pinned `{role,text}` entries. Returns SDP answer, call ID and `sideband_connected=true`; this **does not assert provider/RTC readiness**. |
| `live_send` | Accepts only `payload.type=session.context.append`, bounded to 1024 bytes. Cannot change frozen model/voice or execute tools. |
| `live_stop` | Stops an in-flight generation or sends `session.close`, waits up to 12 seconds for provider close, then returns a conservative receipt. The Swift media owner mutes audio immediately before calling. |
| `cancel` | Supply `id` of a pending request. Aborts the task and resolves it with `CANCELLED`; no automatic auth retry. |

OAuth credentials are returned only in memory. The Swift caller owns Keychain persistence, refresh scheduling and logout. This runtime never reads a Mac auth profile, writes `auth.json`, stores tokens on disk, or falls back to a public API key. Code exchange and refresh timeouts are marked uncertain rather than retried silently.

## Live events and closure

The caller receives `{event:"live_event",session_id,epoch_id,seq,payload}` with the raw pinned event. Other events are `live_error`, `live_closed` (with `receipt`) and `runtime_error`. Filter every callback against the active session/epoch. Readiness requires real RTC connected, channel open and provider `session.started` / `session.updated`; the HTTP response or socket connection alone is not enough.

Frameless transcript events are `input_transcript.added` and `output_transcript.added`, whose `item.text` retains literal spaces and partial words. `turn.done` carries `turn.role` and `turn.transcript`. The native RTC ledger owns original chunk insertion; do not append a complete user turn from sideband as a second copy of those chunks. A translated assistant turn finalizes its existing turn rather than appending duplicate content.

Audio is carried by WebRTC and never emitted as base64 JSON through this runtime. A server tool/delegation request closes with `DELEGATION_UNSUPPORTED`; no executor registry exists. The close receipt marks complete only after provider acknowledgement, no open turns and no observed wire loss. Timeout, transport error and queue overflow remain incomplete.

## Status

The port implements actual HTTPS device-code OAuth/refresh and actual pinned HTTP SDP + WebSocket sideband request shapes. Personal account access, entitlement to GPT Live, optional attestation requirements, enterprise routing and the full physical-device session are separate acceptance gates. `401`, `403`, unsupported attestation or unavailable model are failures to report, not reasons to switch services.
