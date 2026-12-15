# Local Cloudflare adapter evidence, 2026-11-11

Scope: `services/calling` only. Production app files, Stella deployment, account credentials and real PSTN calls are outside this run. All provider values and phone numbers used by tests are disposable fixtures.

## Red and corrections

- The initial Worker integration suite failed because the adapter entry point did not exist. After implementation, actual workerd authentication passed but dial never reached the fake provider. A diagnostic in the ephemeral test bundle showed Cloudflare rejects Fetch `redirect: 'error'`. The shared Telnyx client now uses `manual`, with every non-2xx response rejected and no redirect followed. A test records every outbound request and checks exactly one original API URL.
- The initial restart test failed because the Miniflare 5 compatibility converter no longer maps the old per-resource persistence option. The fixture now uses its current `resourcePersistencePath` and a stable worker name. This was a test-environment correction, not a production persistence fallback.
- A durable-commit failure test initially reported `DIAL_UNCERTAIN`, despite no provider request starting. The shared domain now disables admission, reports `STORAGE_UNAVAILABLE`, and confirms no call was created. A separate delayed-commit case proves Stop prevents a later dial.
- Independent review found constructor recovery could spend four sequential provider timeouts inside Cloudflare's input gate. Both four-record workerd regressions failed with `config blocked by recovery`. Recovery now runs outside that gate, attempts one eligible hangup per invocation, persists a 30-second cooldown and schedules continuation through alarms. Expired historical records are excluded. The active-window family proves config stays responsive with a provider request pending; a separate actual alarm case advances to the next owned leg. Signed hangup reconciliation also remains available during cleanup.
- A changed-configuration restart test initially failed because no immutable lifetime existed. Reservations now persist `dialNotAfter` and a conservative `expiresAt` based on the original provider limits, including late possible dial start and request uncertainty. The 3,600-to-30-second restart regression remains fenced; legacy records use the maximum supported 3,848-second bound. A delayed-clock test proves no dial starts after its fixed deadline even if the JavaScript setup timer has not run yet.
- The carrier-diagnostic regression initially failed because HTTP 422 had no safe diagnostic fields. The shared client now keeps only numeric status and up to four numeric error codes. The malicious provider-body case confirms arbitrary code text, titles, details and credentials never enter logs or phone messages.

- The final Node-only shutdown regression reproduced an extra hangup for an expired restored historical row (`2 != 1`). Shutdown now skips only restored, ended records whose immutable lifetime elapsed. Targeted tests retain active shutdown, uncertain late dial cleanup and signed late-event reconciliation. This does not change the Worker adapter, which never calls service shutdown.

## Acceptance commands

```sh
npm run test:all
npm run check
WRANGLER_SEND_METRICS=false npm run build:cloudflare
git diff --check
```

Pinned tooling: Wrangler 4.131.0, Miniflare 5.20260910.0-alpha and esbuild 0.28.1. Local test runtime: Node 26.7.0 on macOS. Production Node engine remains 22 or newer; the Worker uses compatibility date 2026-09-11 with `nodejs_compat`.

Final frozen results: Node 54/54, including all 48 prior regressions (3.63 seconds); workerd 18/18 (20.96 seconds); JavaScript syntax, dry-run deployment bundle and whitespace checks passed. The bundle is 38.89 KiB before compression. The workerd setup-expiry case waits for the actual ten-second timer, without a follow-up request to trigger cleanup. Earlier adapter baseline, before independent review corrections, was Node 50/50 and workerd 13/13; that baseline did not cover the two later-discovered lifecycle defects.

The 25-file source/test/config freeze is recorded in `validation-20261111.sha256`, whose SHA-256 is `03c4504e3ebf6fd366fcfbd571a1710551d01b50cc4e6bf15301b0f81c868fb0`. The dry-run `dist/cloudflare/worker.js` SHA-256 is `cb21693e67d5b0a8c6ffac164724cd3a575623bfa0d068c90cf65b7a8334ee2d`. This evidence document and the manifest itself are excluded from the manifest. No production or test source changed during that final regression.

The workerd suite exercises the bundled production adapter over real WebSockets and persistent SQLite, with only outbound provider HTTP intercepted. It verifies auth, unconfigured deployment, exact signed stream URL, owned call ID, inbound-only PCMU and both conversions, Stop confirmation, bad HTTP 2xx hangup acknowledgement, destination allowlist, frame and message-rate limits, disconnect, timer expiry, replay refusal, process restart, and no redial. SQLite is independently opened read-only from Node while the fake dial response is withheld: the reservation is already on disk with no call ID and no recipient number. Abrupt workerd disposal preserves the active record; the next startup hangs up the owned call ID before a duplicate request is refused.

Limitations: these are controlled provider fixtures, not Telnyx entitlement or real network/audio acceptance. No live call, deployment, physical-device audio, caller-ID delivery or translation-quality measurement was performed by this adapter task. Cloudflare does not expose Node's server ping or documented send-buffer byte count; those Node-specific checks are not claimed for Worker deployment. The common media queues, message/frame limits, call timers, durable alarm and independent provider duration cap remain enforced.

## Follow-up call checks, 2026-11-12

The previous live call was answered, delivered the Polish translation, and returned English audio. The recipient then hung up. The gateway reported `MEDIA_DISCONNECTED` while both GPT Live sessions and Telnyx confirmed closure. Node and workerd fixtures now exercise a valid media `stop` or close, `streaming.stopped`, and the matching signed `call.hangup`. A separate fixture omits the signed hangup and checks that genuine media loss still requests exactly one hangup.

For the next authorized simulator call, stage two synthetic mono PCM16 WAV files at 24 kHz. The single-use manifest names the opening as `fixture` and the farewell as `closingFixture`. Use a 40-second answered-call window. The opening thanks the recipient for answering and asks for a short reply in Polish. The recipient waits for the farewell and lets CaptionVox end the call. The evaluator requires a confirmed answer, both input clips submitted, decoded translation in both directions, an app-initiated stop and confirmed closure. It measures model audio before the quiet original is mixed in. A human check confirms whether the recipient heard the English original under the Polish voice, as well as the translated farewell. Confirm the final call record and the absence of active calls independently in Telnyx.
