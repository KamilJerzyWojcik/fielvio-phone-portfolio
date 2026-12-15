# FielvioPhone calling gateway

Private, single-installation Telnyx Call Control gateway for FielvioPhone. The iPhone runs both translation sessions and starts the socket only when they are ready. It sends a mix of translated local speech and its configured original level, and receives remote-party audio. OpenAI credentials stay on the iPhone.

```text
Local mic -> iPhone translator and original mix -> PCM24k -> gateway -> PCMU8k -> PSTN
Local ear <- iPhone translator and original mix <- PCM24k <- gateway <- PCMU8k <- PSTN
```

The iPhone chooses the mix. The gateway forwards the admitted stream and does not infer which PCM samples came from original speech or translation.

## Deploy on Node

Requirements: Node 22 or newer, a persistent writable directory, one gateway process, HTTPS/WSS public origin, and a Telnyx Call Control application with an outbound voice profile and an authorized caller number. Configure the same application ID and number in the server environment. Keep the Telnyx API key on the server.

1. Copy `.env.example` to a private `.env` and fill every required value. `CALLS_CLIENT_TOKEN` is a random secret of at least 32 characters, for example the output of `openssl rand -hex 32`. The only gateway credential entered on the phone is this installation token. Use the phone Keychain. Do not use the Telnyx key as this token.
2. Choose a destination policy. The default `CALLS_DESTINATION_POLICY=numbers` requires each permitted recipient in `CALLS_ALLOWED_NUMBERS` as a comma-separated E.164 list. `CALLS_DESTINATION_POLICY=eu` accepts valid numbers in the numbering plans of all 27 EU member states and Åland. Configure the same destination countries in the Telnyx outbound profile and set suitable call duration and spending limits there.
3. Set `CALLS_PUBLIC_URL` to the exact HTTPS origin, for example `https://calls.example.com`. The TLS reverse proxy must forward WebSocket Upgrade, Authorization, `telnyx-signature-ed25519` and `telnyx-timestamp`, with the path and query string unchanged. Avoid request body, authorization-header and media-URL query logging at the proxy.
4. Run one instance with persistent state. For Node: `npm ci --ignore-scripts` then `node --env-file=.env src/index.js`. For Docker, from this directory:

   ```sh
   docker build -t captionvox-calling .
   docker volume create captionvox-calling-state
   docker run --name captionvox-calling --restart unless-stopped \
     --env-file .env -e CALLS_STATE_DIR=/data/calls \
     -v captionvox-calling-state:/data/calls \
     -p 127.0.0.1:8080:8080 --stop-timeout 30 captionvox-calling
   ```

5. Route the HTTPS origin to local port 8080. The service issues the exact webhook URL and unique WSS stream URL in each dial command. The provider webhook route is `/v1/telnyx/webhooks`; the stream route is `/v1/telnyx/media`. Those two routes use Telnyx Ed25519 authentication, not the phone bearer token.
6. Check authenticated `GET /v1/calls/config` from the phone. A healthy configured service returns `{"configured":true,"fromNumber":"+..."}` with `"destinationPolicy":"eu"` when that policy is active. Missing or invalid configuration, unavailable durable storage or shutdown makes it return `{"configured":false}` to an authenticated client. Unauthenticated requests return 401. WebSocket upgrades fail closed with 503 while unconfigured.

The API service listens on HTTP behind the TLS proxy. The public endpoint and the phone connection must use HTTPS/WSS. Use a persistent volume and a single replica; the file journal is not a distributed lock or shared multi-process database. Do not delete the state volume to retry an uncertain call. This repository does not deploy a public endpoint or authorize a real paid call automatically.

## Deploy on Cloudflare

The isolated `captionvox-calling` Worker uses one SQLite-backed Durable Object named `installation`. It has its own binding and migration, with no Stella database, Durable Object, route, key or configuration dependency. `cloudflare/worker.js` owns only Worker HTTP/WebSocket adaptation. Both runtimes use `src/call-service.js` for authentication, session ownership, call state, termination confirmation, limits, audio conversion and provider requests. Only the journal I/O differs: atomic files on Node, private SQLite in the Durable Object.

1. Install development tools with `npm ci --ignore-scripts`. Run `npm run test:all`, `npm run check` and `npm run build:cloudflare`. The last command builds locally without publishing.
2. After deployment authorization, run `npx wrangler deploy` from this directory. The checked-in configuration contains no provider credentials and can be deployed unconfigured: phone upgrades return 503 and no call can start. Observability is disabled to avoid platform request/query logs. Do not enable request, body, header or query logging on this service.
3. Set the Worker secrets `TELNYX_API_KEY`, `TELNYX_CONNECTION_ID`, `TELNYX_FROM_NUMBER`, `TELNYX_PUBLIC_KEY`, `CALLS_PUBLIC_URL` and `CALLS_CLIENT_TOKEN`. Set `CALLS_ALLOWED_NUMBERS` for the `numbers` policy. The deployed CaptionVox installation uses `eu` via `wrangler.jsonc`. Use `npx wrangler secret put NAME` interactively or a protected JSON file with `npx wrangler secret bulk /absolute/private/path.json`. Do not put secrets or personal recipient numbers in the repository, shell arguments, build vars or deployment logs. For local development only, an ignored `.dev.vars` can contain these values. `CALLS_PUBLIC_URL` must be the actual HTTPS origin of this Worker.
4. Configure a dedicated Telnyx Voice API application with an outbound profile, and use its connection ID. An owned caller number can remain assigned to the existing inbound application: do not reassign inbound routing just to select the `from` number for outbound calls. Verify the account's caller-ID permission, destination limits and recording settings separately. The application webhook endpoint is `https://<worker-origin>/v1/telnyx/webhooks`; the unique media URL is supplied by each dial command.
5. Read back authenticated `GET /v1/calls/config` and verify the expected caller number. Enter only the Worker HTTPS origin and installation token on the phone. A successful health response is not evidence that a PSTN call or translation has been tested.

## Telnyx account linking

The private gateway can issue time-limited phone access after Telnyx consent. It serves its preconfigured outbound number and application under the configured destination policy. The mobile app opens `https://api.telnyx.com/v2/oauth/authorize` in the system browser, verifies OAuth state on return and proves possession of the PKCE verifier. The gateway exchanges the code at `https://api.telnyx.com/v2/oauth/token` using confidential client authentication and S256 PKCE. [Telnyx OAuth discovery](https://api.telnyx.com/.well-known/oauth-authorization-server), [authorization endpoint](https://developers.telnyx.com/api-reference/oauth-protocol/oauth-authorization-endpoint), [token endpoint](https://developers.telnyx.com/api-reference/oauth-protocol/oauth-token-endpoint).

1. Register a dedicated confidential client at `POST https://api.telnyx.com/v2/oauth/register` with `grant_types: ["authorization_code", "refresh_token"]`, `response_types: ["code"]`, `scope: "numbers.read voice.read"`, `token_endpoint_auth_method: "client_secret_basic"`, and exact redirect URI `https://<gateway-origin>/v1/calls/telnyx/callback`. The gateway always requests `code_challenge_method=S256` and includes the verifier in the exchange. [Telnyx dynamic registration](https://developers.telnyx.com/api-reference/oauth-protocol/dynamic-client-registration).
2. Provide `TELNYX_OAUTH_CLIENT_ID`, `TELNYX_OAUTH_CLIENT_SECRET`, `TELNYX_OAUTH_NUMBER_ID` (the preconfigured phone number's Telnyx resource ID), and `CALLS_OAUTH_SIGNING_KEY` (32 random bytes as 64 hexadecimal characters) only on the gateway. For renewable FielvioPhone access, set a separate `CALLS_OAUTH_REFRESH_KEY` secret with 32 random bytes encoded as 64 hex characters and use the SQLite-backed Worker. Authentication alone does not enable renewable access on the standalone Node adapter. Incomplete configuration returns 503 for the affected linking routes. Existing installation tokens and v1 grants remain valid under their existing rules.
3. Verify sign-in and number discovery with the authorized Telnyx account. The gateway checks the exact number ID, E.164 number and active status, and separately verifies the dedicated Call Control application's ID, active status and outbound profile using the delegated token. Inbound number routing may remain on its existing connection. The gateway uses its existing server API key for dialing and hangup. [Number configuration](https://developers.telnyx.com/api-reference/phone-number-configurations/retrieve-a-phone-number), [Call Control application](https://developers.telnyx.com/api-reference/call-control-applications/retrieve-a-call-control-application).

The linking protocol is:

- `GET /v1/calls/telnyx/authorize?state=<state>&code_challenge=<S256-base64url>` redirects to Telnyx. FielvioPhone prefixes its 43-character base64url random state with `fp_`. The registered HTTPS callback returns that state and the code or error to `fielvio-phone-telnyx://oauth/callback`. Existing CaptionVox clients use their untagged state and `captionvox-telnyx://oauth/callback`. Both app callback destinations are fixed. FielvioPhone OAuth requires a gateway revision that supports its callback.
- `POST /v1/calls/telnyx/exchange` takes `{"code":"…","codeVerifier":"…","version":2}`. When renewable access is configured, it returns a list of eligible numbers, an opaque `connectionToken` and `selectionExpiresAt` in Unix seconds. Without renewable storage or its encryption key, the same exchange returns the signed, time-limited v1 response described below. Each exchange consumes the authorization code at most once. The gateway returns `{"numbers":[]}` when this account cannot use the assigned number. Pending v2 selection expires after at most five minutes.
- `POST /v1/calls/telnyx/confirm` with the connection token as bearer and body `{"number":"+…"}` enables the number and returns `{fromNumber,expiresAt}` with Unix seconds. Repeating the same selection is safe while the connection is valid. Use the same connection token as bearer for `GET /v1/calls/config` and the WebSocket at `GET /v1/calls/socket`. Both require confirmation and a valid grant. The first WebSocket `start` rechecks validity and disconnection.
- `POST /v1/calls/telnyx/renew` uses the connection token without a JSON body. It returns `{fromNumber,expiresAt}` and refreshes via Telnyx when the current grant has at most five minutes left, if a refresh token was supplied. Before extending access, it checks that the sender and call application are still eligible. A provider grant that has expired without a refresh token, has been rejected, or has lost access returns `409 TELNYX_REAUTH_REQUIRED`. A transient provider failure returns `502 OAUTH_PROVIDER_UNAVAILABLE` and preserves the current access expiry.
- `DELETE /v1/calls/telnyx/connection` revokes pending or confirmed gateway access. Repeating disconnection returns 204. Started calls retain their normal duration and cleanup rules. The user can manage their consent separately in Telnyx.
- Older clients omit `version` on exchange and receive `{"numbers":[{"number":"+…","accessCode":"…","expiresAt":1790000000}]}`. That access code is signed for this gateway and caller and expires at the earlier of one hour or the Telnyx token expiry. A legacy client renews by linking again. Rotating `CALLS_OAUTH_SIGNING_KEY` invalidates all outstanding v1 grants.

The Worker stores a keyed digest of the connection token and encrypts any Telnyx refresh token with AES-256-GCM before writing SQLite. It holds the Telnyx access token in memory for the two resource reads. After confirmation or successful renewal, the Worker retains the connection for 30 days and purges it via a Durable Object alarm. Rotating `CALLS_OAUTH_REFRESH_KEY` invalidates existing v2 connections and requires new consent. Treat the Worker secret and SQLite backups as sensitive. Keep provider credentials, authorization codes, verifiers and phone tokens out of logs, including HTTP headers and query logging on proxies.

To verify a staged deployment, read back the OAuth client's allowed grant types and check that Telnyx returns a refresh token during a real authorized exchange. Confirm the assigned number, verify config and renew near expiry, then disconnect and check denial on config and WebSocket. These steps require zero calls. Use a separately routed test Worker and register its callback with Telnyx. Uploading an inactive version archives the candidate and its bindings, but does not provide a test URL for a Worker that implements a Durable Object. Simulated provider fixtures verify the gateway logic independently of Telnyx's actual issuance policy. [Cloudflare Version URL limitations](https://developers.cloudflare.com/workers/versions-and-deployments/version-urls/#limitations).

Each request UUID and correlation value is committed to SQLite, and `storage.sync()` completes, before the provider dial request begins. A storage failure closes admission and never dials. Cloudflare output gates protect subsequent SQL writes before external responses. The journal and durable alarms survive restarts. Each reservation stores immutable `dialNotAfter` and `expiresAt`: the latter covers the latest permitted dial start, original provider ring timeout, original connected-duration cap and HTTP request uncertainty. Lowering configuration later cannot shorten that bound. Legacy records use the maximum previously supported limits (3,848 seconds from reservation). A delayed durable commit cannot dial past its original `dialNotAfter`.

An object restart never resumes audio. It fences new phone sockets while an unconfirmed restored reservation remains within its original lifetime, but configuration reads and signed provider webhooks stay responsive. Recovery runs outside the constructor input gate, with at most one eligible hangup request per invocation; an alarm continues remaining work. Failed hangup attempts retain a 30-second cooldown. Expired historical IDs stay in the replay ledger and do not create a startup API queue. A signed remote hangup can reconcile during a slow recovery request. An unknown dial result is never redialed. Rotating the client token or deploying a new Worker version must preserve the `CALLS` namespace and `CallingInstallation` migration history. Do not rename the object or delete its SQLite state to clear an uncertain call.

The adapter uses standard WebSockets, not hibernation: FIR state, reordering and 20 ms audio pacing remain in memory while a call is active. Active objects incur runtime duration charges. Cloudflare automatically answers control pings but exposes neither the Node server ping API nor a documented send-buffer byte counter. The common frame, message-rate, media-queue, socket-count and duration limits still apply; the Node-only 128 kB send-buffer check, 64 TCP connection cap and active ping heartbeat cannot be promised on this platform. Incoming frames are rejected above 16 kB after runtime delivery. A transport that stalls without a close notification is bounded by setup/call timers and the independent Telnyx duration cap. A platform restart can interrupt the phone socket before carrier cleanup is confirmed, so the phone must show unconfirmed closure until it receives confirmation.

Cloudflare references verified 2026-11-11: [standard WebSocket lifecycle](https://developers.cloudflare.com/durable-objects/best-practices/websockets/), [WebSocket runtime API](https://developers.cloudflare.com/workers/runtime-apis/websockets/), [SQLite storage and sync](https://developers.cloudflare.com/durable-objects/api/sqlite-storage-api/), [durable alarms](https://developers.cloudflare.com/durable-objects/api/alarms/), [Node crypto support](https://developers.cloudflare.com/workers/runtime-apis/nodejs/crypto/).

## Frozen phone protocol

Open `wss://<origin>/v1/calls/socket` with `Authorization: Bearer <installationTokenOrAccessCode>`. Tokens in query strings are rejected. Messages are JSON text. Phone audio is raw signed PCM16 little-endian, mono, 24,000 Hz, base64, with no WAV header. A message contains at most 9,600 bytes of PCM (200 ms). Audio is sent only after `connected`.

```json
{"type":"start","requestID":"837d4b24-62b0-4acf-b7b0-8da8b73f15c3","to":"+48111222444","sourceLanguage":"pl","targetLanguage":"en"}
{"type":"audio","payload":"<base64 PCM16LE mono 24000>"}
{"type":"stop"}
```

Server messages:

```json
{"type":"state","state":"preparing"}
{"type":"state","state":"ringing","callID":"<opaque provider ID>"}
{"type":"state","state":"connected","callID":"<opaque provider ID>"}
{"type":"audio","payload":"<base64 PCM16LE mono 24000>"}
{"type":"error","code":"CALL_SETUP_TIMEOUT"}
{"type":"state","state":"ended","callID":"<opaque provider ID>","terminationConfirmed":true}
```

`callID` is optional until known. `connected` requires both the signed answer event and a validated provider stream start. Late `call.initiated` events cannot regress `connected`. For clients using this original wire format, a phone disconnect, provider disconnect, stop, malformed audio, backpressure, setup expiry, duration limit or shutdown closes media and requests hangup. If the provider media socket stops or closes, the gateway clears playback and waits up to 750 ms for a signed hangup before sending its own hangup command.

For a normal stop, the phone mutes all local audio immediately, sends `{"type":"stop"}`, and keeps the socket open for the terminal response. The gateway immediately fences both audio directions, clears queued playback and requests hangup. The original wire format treats a successful hangup API acknowledgement, a signed hangup event or a known failed dial as confirmed. The gateway sends `HANGUP_UNCONFIRMED` when it has none of these within nine seconds. The server keeps reconciling the original request across process restarts.

### Recoverable calls

The client may include `recoveryTokenHash` in `start` to negotiate recovery independently of the OAuth version. The value is a lowercase SHA-256 hex digest of a client-generated `fpc_` bearer with 32 random bytes encoded as unpadded base64url. The journal persists only the digest. `recoverable:true` acknowledges the negotiation. The client sends `{"type":"heartbeat"}` every ten seconds after acknowledgement, so a half-open phone socket can be detected after 25 seconds without valid traffic. An answered call stays open for 60 seconds after the gateway detects a detached phone. The gateway clears both directions and resumes only the same reserved call. A lost Telnyx media socket leaves the leg open and can reattach on the same signed stream URL, subject to the provider lifetime bound. If the stream fails to reconnect, the gateway can issue `streaming_start` for the existing leg.

Use the call-scoped bearer in `Authorization` with `GET /v1/calls/sessions/{requestID}` for status, `POST /v1/calls/sessions/{requestID}/end` for an explicit end request, or `WSS /v1/calls/sessions/{requestID}/socket` to resume. The socket emits the current state when attached. All three use the same `state` envelope. In an enhanced envelope, `answered` is separate from `mediaAvailable`, and `ending:true` keeps closure pending for up to nine seconds. The gateway confirms closure using a signed matching `call.hangup`, a verified provider status with `is_alive:false` and a valid `end_time`, or evidence that the dial never reached the carrier. Command acknowledgements and network timeouts leave confirmation pending. An unresolved closure reaches `ended` with `terminationConfirmed:false`. A later receipt updates the stored state. `canRelease:true` marks an unconfirmed call whose conservative provider lifetime bound has passed. The `endReason` identifies a local end, remote end, phone disconnection, carrier limit, setup failure or provider ending with an unspecified source.

Use a fresh UUID for an intentionally new call; never automatically retry a failed start. UUIDs are canonicalized to lower case. A duplicate start on the same live socket returns its existing state. A request ID already reserved by another or earlier socket returns `REQUEST_ALREADY_USED`, including across process restarts. The durable journal retains seven days of IDs when loaded; a running instance retains its IDs until restart and rejects new starts at 10,000 records. No ID is evicted just to make room for another dial.

Stable client errors include `INVALID_START`, `DESTINATION_NOT_ALLOWED`, `CALL_BUSY`, `REQUEST_ALREADY_USED`, `NOT_CONFIGURED`, `STORAGE_UNAVAILABLE`, `DIAL_REJECTED`, `DIAL_UNCERTAIN`, `CALL_SETUP_TIMEOUT`, `CALL_DURATION_LIMIT`, `STREAM_START_TIMEOUT`, `CALL_CORRELATION_FAILED`, `INVALID_PROVIDER_MEDIA`, `INVALID_MESSAGE`, `INVALID_STATE`, `INVALID_AUDIO`, `AUDIO_NOT_READY`, `AUDIO_BACKPRESSURE`, `START_TIMEOUT`, `RATE_LIMIT`, `PHONE_DISCONNECTED`, `MEDIA_DISCONNECTED`, `SOCKET_ERROR` and `HANGUP_UNCONFIRMED`. HTTP upgrade failures may occur before any JSON error can be delivered.

## Provider boundary and limits

Dial uses the server-owned caller number and application ID, the client UUID as provider `command_id`, an independent random `client_state`, and a unique random stream URL. It explicitly requests `inbound_track`, `PCMU`, 8,000 Hz, bidirectional `rtp`, target leg `self`, and silence when idle. A single PSTN leg is dialed; `self` sends the phone's playback mix of translated and quiet original speech to that leg. Raw mu-law bytes, without RTP headers, are paced in 160-byte/20 ms frames. Conversion uses a stateful 63-tap low-pass filter for 24k/8k conversion; it rejects above-Nyquist content when downsampling. Input stream metadata must match PCMU/8k/mono.

The terminal message returns aggregate media counters to the authenticated app. The counts cover audio from the phone, audio handed to the Telnyx media socket, audio forwarded from Telnyx, and frames above a signal threshold on the outgoing path. The gateway keeps the counters in memory and excludes them from its request journal. A frame handed to the media socket does not establish that the recipient heard it.

Every provider webhook verifies Ed25519 over timestamp, separator and exact raw body. Every provider WebSocket upgrade verifies Ed25519 over timestamp, separator and the exact issued `stream_url`. The clock window is 300 seconds. No forwarded host or query normalization is used to reconstruct the signed URL. A stream attaches only when there is no existing stream and its start matches the owned call ID and random client state. Original clients can attach during setup. Recoverable calls can also attach during the lifetime of an answered leg. Duplicate delivery cannot issue another dial or reset duration limits.

Defaults: one active installation call; eight accepted sockets; 16,000-byte WebSocket frames; 200 ms per audio message; 120 messages/s per socket; 2 seconds outbound audio queue; 40 ms/10 packet inbound reorder window; 10 seconds to send start; 45 seconds setup; 10 seconds stream start; 10 minutes connected time; 8 seconds per provider API request. Node additionally limits 64 HTTP connections and a 128 kB WebSocket send buffer, with a 15-second heartbeat. Missing inbound packets outside the small reorder window are dropped; the gateway is not a general jitter-buffer/media server. Idle partial output frames wait briefly for completion, then are padded with silence.

The inbound queue drains after 40 ms. If a valid packet arrives with ten already queued, the gateway forwards the lowest chunk number among the queued packets and the new arrival. The other packets keep the existing timer, so there is room to reorder them without growing the queue. Packets older than the last forwarded chunk are discarded. Frame, rate, stream ownership and payload checks still apply.

The authenticated phone socket can receive an optional `diagnostic` object with `INVALID_PROVIDER_MEDIA`. It contains a fixed reason and numeric frame size, rate-window count, queue depth and queue age. The terminal state may include `mediaDiagnostics` with the queue high-water mark, count of early releases and longest observed queue delay. These fields do not contain audio, provider IDs, URLs or secrets, and are not persisted.

The gateway administrator can update permitted destinations and set a duration from 30 to 3,600 seconds for clients using the original wire format. Recoverable calls use Telnyx's 14,400-second provider cap with no shorter gateway duration timer. The Telnyx profile applies its own country, concurrency, rate and spending limits.

`retry_on_timeout:false` prevents provider routing retries after the ring timeout. The provider's `time_limit_secs` caps call duration even if the gateway disappears. A missing dial response stays uncertain and is never retried. A signed late webhook can attach the call ID and enable reconciliation. Another UUID is refused with `CALL_BUSY` while the original request is active or unconfirmed within its immutable provider lifetime bound. On restart, an answered recoverable call may resume within its persisted deadline. Original and unanswered calls are reconciled through cleanup. `HANGUP_UNCONFIRMED` is logged without provider payloads or secrets.

## Privacy and verification

Audio exists only in bounded application memory queues and is discarded at end. The gateway never writes audio or transcripts. Logs contain fixed event codes, opaque request IDs and, for provider failures, an HTTP status plus at most four numeric provider error codes (3 to 10 digits each). Provider error text, titles, details, headers and response bodies are never logged; error-code extraction reads at most 8 kB of provider response data. The journal stores request IDs, call IDs, timestamps, immutable lifetime bounds, cleanup retry times, random correlation values and lifecycle flags; no recipient numbers, API keys, installation tokens or audio. Node journal files have mode 0600; Cloudflare storage is private to the Durable Object. Telnyx still handles PSTN media and call metadata. This transport is not end-to-end encrypted across the telephone network.

```sh
npm ci --ignore-scripts
npm run test:all
npm run check
npm run build:cloudflare
```

Tests generate disposable Ed25519 keys and bind only to `127.0.0.1`. The fake provider is test code only; production uses `https://api.telnyx.com/v2` and exposes no environment setting for changing that host. Unit tests cover known G.711 vectors, sign/saturation, silence, chunk invariance, sample counts and anti-alias suppression. Integration tests run real HTTP/WebSocket requests, signing, allowlisting, stream ownership, audio direction, ordering, replay refusal, disconnect races, uncertain dial cleanup, restart, capacity limits and shutdown.

Cloudflare tests run the bundled production adapter in local workerd through pinned Miniflare. Only the provider HTTP boundary is intercepted. They use actual WebSockets and a persistent SQLite directory, read the reserved row from disk before the fake provider acknowledges dial, dispose/restart workerd, and verify hangup recovery and replay refusal. Additional cases cover unconfigured deployment, authentication, exact stream signatures, both audio directions, malformed hangup acknowledgements, frame/rate limits and the real setup timer. Shared-domain tests inject a failed or delayed durable commit to verify no dial escapes that barrier. Test artifacts contain only disposable fixture data and are removed after each test.

Local tests establish gateway behavior against a controlled provider fixture. They do not establish Telnyx account entitlement, caller-ID delivery, deployed TLS reachability, physical-device routing, translation quality or real call latency. Those require a separate authorized end-to-end call after deployment.

Provider references include [media streaming and WS signatures](https://developers.telnyx.com/docs/voice/programmable-voice/media-streaming), the [Dial API](https://developers.telnyx.com/api-reference/call-commands/dial), [call status](https://developers.telnyx.com/api-reference/call-information/retrieve-a-call-status), and the [webhook verification contract](https://developers.telnyx.com/docs/development/api-fundamentals/webhooks/receiving-webhooks).
