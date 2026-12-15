use crate::{
    Fault, State,
    lifecycle::{Identity, Lease, StopResult},
    wire::{self, Receipt, required},
};
use futures_util::{Sink, SinkExt, Stream, StreamExt};
use reqwest::Client;
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    borrow::Cow,
    sync::{Arc, atomic::Ordering},
    time::Duration,
};
use tokio::{
    net::TcpStream,
    sync::{mpsc, oneshot},
    time::{Instant, timeout, timeout_at},
};
use tokio_tungstenite::tungstenite::{
    Message, client::IntoClientRequest, http::HeaderValue, protocol::WebSocketConfig,
};
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream};

pub enum Command {
    Context(Value, oneshot::Sender<Result<Value, Fault>>),
}

// Preserve the pinned transport's existing bounds independently of the much
// smaller control/FFI/SDP budget. Fragmentation does not bypass the message cap.
const SIDEBAND_MAX_MESSAGE_BYTES: usize = 64 * 1024 * 1024;
const SIDEBAND_MAX_FRAME_BYTES: usize = 16 * 1024 * 1024;
const SIDEBAND_MAX_JSON_DEPTH: usize = 128;
fn sideband_socket_config() -> WebSocketConfig {
    WebSocketConfig::default()
        .max_message_size(Some(SIDEBAND_MAX_MESSAGE_BYTES))
        .max_frame_size(Some(SIDEBAND_MAX_FRAME_BYTES))
}

#[derive(Deserialize)]
struct SidebandHeader<'a> {
    #[serde(rename = "type", borrow)]
    kind: Cow<'a, str>,
}
#[derive(Clone, Copy)]
struct SidebandFault {
    reason: &'static str,
    category: &'static str,
    bytes: usize,
}

fn sideband_depth_is_bounded(text: &str) -> bool {
    let (mut depth, mut quoted, mut escaped) = (0usize, false, false);
    for byte in text.bytes() {
        if quoted {
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            } else if byte == b'"' {
                quoted = false;
            }
        } else {
            match byte {
                b'"' => quoted = true,
                b'{' | b'[' => {
                    depth += 1;
                    if depth > SIDEBAND_MAX_JSON_DEPTH {
                        return false;
                    }
                }
                b'}' | b']' => {
                    let Some(next) = depth.checked_sub(1) else {
                        return false;
                    };
                    depth = next;
                }
                _ => {}
            }
        }
    }
    depth == 0 && !quoted
}

fn sideband_event(text: &str) -> Result<Option<Value>, SidebandFault> {
    let invalid = SidebandFault {
        reason: "invalid_event",
        category: "invalid",
        bytes: text.len(),
    };
    // Serde structs also accept sequences; the wire requires an object. Bound
    // nesting before IgnoredAny can grow its internal scratch stack.
    if !text.trim_start().starts_with('{') || !sideband_depth_is_bounded(text) {
        return Err(invalid);
    }
    // Deserialize validates JSON framing and rejects duplicate/missing type.
    // Unknown body fields use IgnoredAny: base64 is never copied into a Value.
    // Unused audio content is neither decoded nor semantically validated here.
    // Cow borrows normal event names and permits legitimate JSON escapes.
    let header: SidebandHeader<'_> = serde_json::from_str(text).map_err(|_| invalid)?;
    if header.kind.is_empty() || header.kind.len() > 128 {
        return Err(invalid);
    }
    if is_audio_payload(&header.kind) {
        return Ok(None);
    }
    if text.len() > wire::MAX_BYTES {
        return Err(SidebandFault {
            reason: "event_too_large",
            category: "non_audio",
            bytes: text.len(),
        });
    }
    serde_json::from_str(text).map(Some).map_err(|_| invalid)
}

#[derive(Default)]
struct SidebandDiagnostics {
    audio_events: u64,
    audio_bytes: u64,
    audio_max_bytes: usize,
    audio_over_control_limit_events: u64,
    fault: Option<SidebandFault>,
}
impl SidebandDiagnostics {
    fn discarded_audio(&mut self, bytes: usize) {
        self.audio_events = self.audio_events.saturating_add(1);
        self.audio_bytes = self.audio_bytes.saturating_add(bytes as u64);
        self.audio_max_bytes = self.audio_max_bytes.max(bytes);
        if bytes > wire::MAX_BYTES {
            self.audio_over_control_limit_events =
                self.audio_over_control_limit_events.saturating_add(1);
        }
    }
    fn attach(&self, receipt: &mut Value, close_reason: &str) {
        receipt["sidebandAudioEvents"] = json!(self.audio_events);
        receipt["sidebandAudioBytes"] = json!(self.audio_bytes);
        receipt["sidebandAudioMaxBytes"] = json!(self.audio_max_bytes);
        receipt["sidebandAudioOverControlLimitEvents"] =
            json!(self.audio_over_control_limit_events);
        if let Some(fault) = self.fault {
            receipt["sidebandFaultReason"] = json!(fault.reason);
            receipt["sidebandFaultBytes"] = json!(fault.bytes);
            receipt["sidebandFaultCategory"] = json!(fault.category);
            receipt["sidebandCloseReason"] = json!(close_reason);
        }
    }
}

#[derive(Clone, Copy)]
pub(crate) struct ClosePolicy {
    pub drain: Duration,
    pub write: Duration,
    pub transport: Duration,
    pub health: Duration,
}
impl Default for ClosePolicy {
    fn default() -> Self {
        Self {
            drain: Duration::from_secs(12),
            write: Duration::from_secs(2),
            transport: Duration::from_secs(2),
            health: Duration::from_millis(250),
        }
    }
}

pub async fn start(state: Arc<State>, client: Client, p: Value) -> Result<Value, Fault> {
    let payload = wire::session_payload(&p).map_err(Fault)?;
    let sdp = required(&p, "sdp").map_err(Fault)?;
    if sdp.len() > wire::MAX_BYTES || !sdp.starts_with("v=0") {
        return Err(Fault("SDP_INVALID"));
    }
    let token = required(&p, "access_token").map_err(Fault)?;
    let account = required(&p, "account_id").map_err(|_| Fault("AUTH_ACCOUNT_REQUIRED"))?;
    let identity = Identity::read(&p)?;
    for value in [token, account, &identity.session] {
        HeaderValue::from_str(value).map_err(|_| Fault("INVALID_PARAMS"))?;
    }
    let lease = Lease::begin(state.clone(), identity)?;
    let mut cancelled = lease.stop.clone();
    let (result, socket) = tokio::select! {
        biased;
        _ = cancelled.wait_for(|stopped| *stopped) => return Err(Fault("CANCELLED")),
        prepared = prepare(&client, sdp, &payload, token, account, &lease.identity) => prepared?,
    };
    let (tx, rx) = mpsc::channel(16);
    lease.activate(tx)?;
    tokio::spawn(run_session(
        state,
        lease,
        socket,
        rx,
        ClosePolicy::default(),
    ));
    Ok(result)
}

async fn prepare(
    client: &Client,
    sdp: &str,
    payload: &Value,
    token: &str,
    account: &str,
    identity: &Identity,
) -> Result<(Value, WebSocketStream<MaybeTlsStream<TcpStream>>), Fault> {
    let session = identity.session.as_str();
    // Preserve the pinned ChatGPT provider's backend-api/codex route and v3
    // intent; never silently fall back to an API-key/public API endpoint.
    let response=client.post("https://chatgpt.com/backend-api/codex/realtime/calls?intent=quicksilver&architecture=avas")
        .bearer_auth(token).header("ChatGPT-Account-ID",account).header("x-session-id",session).header("openai-alpha","quicksilver=v2").header("originator","captionvox_mobile")
        .json(&json!({"sdp":sdp,"session":payload})).send().await.map_err(|_|Fault("LIVE_CREATE_UNCERTAIN"))?;
    if response.status() == reqwest::StatusCode::UNAUTHORIZED {
        return Err(Fault("AUTH_REQUIRED"));
    }
    if response.status() == reqwest::StatusCode::FORBIDDEN {
        return Err(Fault("LIVE_ACCESS_DENIED"));
    }
    if !response.status().is_success() {
        return Err(Fault("LIVE_CREATE_REJECTED"));
    }
    let call = wire::call_id(
        response
            .headers()
            .get("Location")
            .and_then(|x| x.to_str().ok())
            .unwrap_or(""),
    )
    .map_err(Fault)?;
    let answer = String::from_utf8(crate::auth::bounded_body(response).await?)
        .map_err(|_| Fault("SDP_INVALID"))?;
    if answer.len() > wire::MAX_BYTES || !answer.starts_with("v=0") {
        return Err(Fault("SDP_INVALID"));
    }
    let mut request = format!("wss://api.openai.com/v1/live/{call}")
        .into_client_request()
        .map_err(|_| Fault("CALL_ID_INVALID"))?;
    request.headers_mut().insert(
        "Authorization",
        HeaderValue::from_str(&format!("Bearer {token}")).map_err(|_| Fault("INVALID_PARAMS"))?,
    );
    request.headers_mut().insert(
        "ChatGPT-Account-ID",
        HeaderValue::from_str(account).map_err(|_| Fault("INVALID_PARAMS"))?,
    );
    request.headers_mut().insert(
        "x-session-id",
        HeaderValue::from_str(session).map_err(|_| Fault("INVALID_PARAMS"))?,
    );
    request
        .headers_mut()
        .insert("openai-alpha", HeaderValue::from_static("quicksilver=v2"));
    request
        .headers_mut()
        .insert("originator", HeaderValue::from_static("captionvox_mobile"));
    let (socket, _) = tokio::time::timeout(
        Duration::from_secs(20),
        tokio_tungstenite::connect_async_with_config(
            request,
            Some(sideband_socket_config()),
            false,
        ),
    )
    .await
    .map_err(|_| Fault("SIDEBAND_TIMEOUT"))?
    .map_err(|_| Fault("SIDEBAND_CONNECT_FAILED"))?;
    let result = json!({"sdp":answer,"call_id":call,"sideband_connected":true,"session_id":session,"epoch_id":identity.epoch});
    Ok((result, socket))
}

pub(crate) async fn run_session<S, E>(
    state: Arc<State>,
    mut lease: Lease,
    mut socket: S,
    mut rx: mpsc::Receiver<Command>,
    policy: ClosePolicy,
) where
    S: Stream<Item = Result<Message, E>> + Sink<Message, Error = E> + Unpin + Send,
    E: Send,
{
    let session = lease.identity.session.clone();
    let epoch = lease.identity.epoch.clone();
    let mut receipt = Receipt::default();
    let mut sideband = SidebandDiagnostics::default();
    let mut deadline: Option<Instant> = None;
    let mut close_sent = false;
    let mut reason = "transport_closed";
    let mut health = tokio::time::interval(policy.health);
    health.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        if deadline.is_none() && (*lease.stop.borrow() || sideband.fault.is_some()) {
            deadline = Some(Instant::now() + policy.drain);
            let end = deadline.unwrap().min(Instant::now() + policy.write);
            close_sent = matches!(
                timeout_at(
                    end,
                    socket.send(Message::Text(
                        json!({"type":"session.close"}).to_string().into()
                    ))
                )
                .await,
                Ok(Ok(()))
            );
            if !close_sent {
                receipt.incomplete = true;
                reason = "close_write_failed";
                break;
            }
        }
        tokio::select! {
            biased;
            _ = async { match deadline {
                Some(end) => tokio::time::sleep_until(end).await,
                None => std::future::pending::<()>().await,
            }} => { receipt.incomplete = true; reason = "close_timeout"; break; },
            _ = health.tick() => {
                if state.overflow.load(Ordering::SeqCst) {
                    receipt.incomplete = true; reason = "queue_overflow"; break;
                }
            },
            _ = lease.stop.changed(), if deadline.is_none() => {},
            command=rx.recv(),if deadline.is_none()=>{
                match command {
                    Some(Command::Context(payload,reply))=>{
                        let sent = match timeout(policy.write, socket.send(Message::Text(payload.to_string().into()))).await {
                            Ok(Ok(())) => Ok(json!({"sent":true})),
                            _ => Err(Fault("SIDEBAND_WRITE_FAILED")),
                        };
                        let failed=sent.is_err();let _=reply.send(sent);if failed{receipt.incomplete=true;reason="write_failed";break;}
                    },
                    None=>{reason="owner_closed";break;}
                }
            },
            incoming=socket.next()=>{
                match incoming {
                    Some(Ok(Message::Text(text)))=>{
                        let payload = match sideband_event(&text) {
                            Ok(None) => { sideband.discarded_audio(text.len()); continue; },
                            Ok(Some(payload)) => payload,
                            Err(fault) => {
                                receipt.incomplete = true;
                                if sideband.fault.is_none() {
                                    sideband.fault = Some(fault);
                                    let code = if fault.reason == "event_too_large" { "LIVE_EVENT_TOO_LARGE" } else { "LIVE_EVENT_INVALID" };
                                    state.push(json!({"event":"live_error","session_id":session,"epoch_id":epoch,"error":{"code":code,"message":code}}));
                                }
                                // The transport is still usable. Notify the caller
                                // immediately, then use the existing bounded close
                                // protocol instead of abandoning provider evidence.
                                continue;
                            },
                        };
                        let kind=payload.get("type").and_then(Value::as_str).unwrap_or("");
                        receipt.observe(&payload);
                        if kind=="error" {
                            receipt.incomplete=true;
                            state.push(json!({"event":"live_error","session_id":session,"epoch_id":epoch,"error":{"code":"LIVE_PROVIDER_ERROR","message":"LIVE_PROVIDER_ERROR"}}));
                            reason="provider_error";break;
                        }
                        if is_delegation(kind) {
                            receipt.incomplete=true;
                            state.push(json!({"event":"live_error","session_id":session,"epoch_id":epoch,"error":{"code":"DELEGATION_UNSUPPORTED","message":"DELEGATION_UNSUPPORTED"}}));
                            reason="delegation_unsupported";break;
                        }
                        state.push(json!({"event":"live_event","session_id":session,"epoch_id":epoch,"seq":receipt.seq,"payload":payload}));
                        if receipt.provider_closed{reason="provider_closed";break;}
                    },
                    Some(Ok(Message::Ping(data)))=>{
                        let end = deadline.unwrap_or_else(|| Instant::now() + policy.write)
                            .min(Instant::now() + policy.write);
                        if !matches!(timeout_at(end, socket.send(Message::Pong(data))).await, Ok(Ok(()))) {
                            receipt.incomplete=true;reason="write_failed";break;
                        }
                    },
                    Some(Ok(Message::Pong(_)))=>{},
                    Some(Ok(Message::Close(_)))|None=>{if !receipt.provider_closed {receipt.incomplete=true;} break;},
                    _=>{receipt.incomplete=true;reason="read_failed";break;},
                }
            }
        }
    }
    if !matches!(timeout(policy.transport, socket.close()).await, Ok(Ok(()))) {
        receipt.incomplete = true;
        if reason == "provider_closed" {
            reason = "transport_close_failed";
        }
    }
    let primary_reason = sideband.fault.map(|fault| fault.reason).unwrap_or(reason);
    let mut closed = receipt.close(close_sent, primary_reason);
    sideband.attach(&mut closed, reason);
    lease.finish(closed);
}
pub fn is_audio_payload(kind: &str) -> bool {
    matches!(
        kind,
        "output_audio.delta"
            | "session.output_audio.delta"
            | "conversation.output_audio.delta"
            | "response.output_audio.delta"
            | "response.audio.delta"
            | "input_audio.append"
            | "session.input_audio.append"
            | "input_audio_buffer.append"
    )
}
pub fn is_delegation(kind: &str) -> bool {
    kind.contains("delegation")
        || kind.contains("handoff")
        || kind.contains("function_call")
        || kind == "response.tool_call"
}

pub async fn stop(state: &State, params: &Value) -> Result<Value, Fault> {
    let identity = Identity::read(params)?;
    let result = state
        .sessions
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .stop(&identity)?;
    match result {
        StopResult::Finished(receipt) => Ok(receipt),
        StopResult::Pending(mut result) => {
            let receipt = timeout(Duration::from_secs(20), result.wait_for(Option::is_some))
                .await
                .map_err(|_| Fault("CLOSE_TIMEOUT"))?
                .map_err(|_| Fault("SESSION_CLOSED"))?;
            receipt.clone().ok_or(Fault("SESSION_CLOSED"))
        }
    }
}
pub async fn context(state: &State, p: &Value) -> Result<Value, Fault> {
    let payload = p.get("payload").ok_or(Fault("INVALID_PARAMS"))?;
    if payload.get("type").and_then(Value::as_str) != Some("session.context.append")
        || payload.to_string().len() > 1024
    {
        return Err(Fault("COMMAND_UNSUPPORTED"));
    }
    let tx = state
        .sessions
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .commands()?;
    let (reply, result) = oneshot::channel();
    tx.send(Command::Context(payload.clone(), reply))
        .await
        .map_err(|_| Fault("SESSION_CLOSED"))?;
    result.await.map_err(|_| Fault("SESSION_CLOSED"))?
}

#[cfg(test)]
mod sideband_parser_tests {
    use super::*;

    #[test]
    fn sideband_transport_bounds_preserve_control_and_pinned_transport_limits() {
        let configuration = sideband_socket_config();
        assert_eq!(wire::MAX_BYTES, 262_144);
        assert_eq!(configuration.max_message_size, Some(64 * 1024 * 1024));
        assert_eq!(configuration.max_frame_size, Some(16 * 1024 * 1024));
        assert_eq!(
            configuration.max_message_size,
            WebSocketConfig::default().max_message_size
        );
        assert_eq!(
            configuration.max_frame_size,
            WebSocketConfig::default().max_frame_size
        );
    }

    #[test]
    fn sideband_control_boundary_header_order_and_quoted_depth_are_preserved() {
        let prefix = "{\"type\":\"session.updated\",\"padding\":\"";
        for bytes in [wire::MAX_BYTES - 1, wire::MAX_BYTES, wire::MAX_BYTES + 1] {
            let raw = format!("{prefix}{}\"}}", "A".repeat(bytes - prefix.len() - 2));
            let result = sideband_event(&raw);
            if bytes <= wire::MAX_BYTES {
                assert!(matches!(result, Ok(Some(_))));
            } else {
                assert!(matches!(
                    result,
                    Err(SidebandFault {
                        reason: "event_too_large",
                        ..
                    })
                ));
            }
        }
        // A quoted bracket is content, and escaped event names remain valid JSON.
        let raw = r#"{"delta":"[[[{{{\"","type":"session.output_audio.\u0064elta"}"#;
        assert!(matches!(sideband_event(raw), Ok(None)));
        for depth in [127, 128] {
            let raw = format!(
                "{{\"type\":\"session.output_audio.delta\",\"unused\":{}0{}}}",
                "[".repeat(depth),
                "]".repeat(depth)
            );
            if depth == 127 {
                assert!(matches!(sideband_event(&raw), Ok(None)));
            } else {
                assert!(matches!(
                    sideband_event(&raw),
                    Err(SidebandFault {
                        reason: "invalid_event",
                        ..
                    })
                ));
            }
        }
    }
}
