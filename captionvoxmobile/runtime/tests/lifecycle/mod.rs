use super::*;
use futures_util::{Sink, Stream};
use lifecycle::{Identity, Lease};
use std::{
    pin::Pin,
    task::{Context, Poll},
};
use tokio::{
    sync::mpsc,
    time::{Duration, timeout},
};
use tokio_tungstenite::tungstenite::Message;

fn stop_request(session: &str, epoch: &str) -> Request {
    Request {
        id: "stop-test".into(),
        op: "live_stop".into(),
        params: json!({"session_id": session, "epoch_id": epoch}),
    }
}

fn identity(session: &str, epoch: &str) -> Identity {
    Identity {
        session: session.into(),
        epoch: epoch.into(),
    }
}

#[tokio::test]
async fn stop_requires_session_and_epoch() {
    let state = Arc::new(State::new());
    let req = Request {
        id: "missing-id".into(),
        op: "live_stop".into(),
        params: json!({}),
    };
    let result = dispatch(state, reqwest::Client::new(), &req).await;
    assert_eq!(result.unwrap_err().0, "INVALID_PARAMS");
}

#[tokio::test]
async fn stale_stop_cannot_close_another_epoch() {
    let (state, mut peer, owner) = running(SocketBehavior::default());
    let result = dispatch(
        state.clone(),
        reqwest::Client::new(),
        &stop_request("old", "old-epoch"),
    )
    .await;
    assert_eq!(result.unwrap_err().0, "SESSION_MISMATCH");
    assert!(peer.outgoing.try_recv().is_err());
    let receipt = finish_normally(state.clone(), &mut peer).await;
    assert_eq!(receipt["captureComplete"], true);
    owner.await.unwrap();
}

#[derive(Default)]
struct SocketBehavior {
    block_write: bool,
    block_close: bool,
    fail_close: bool,
}
struct ControlledSocket {
    incoming: mpsc::UnboundedReceiver<Result<Message, ()>>,
    outgoing: mpsc::UnboundedSender<Message>,
    behavior: SocketBehavior,
}
impl Stream for ControlledSocket {
    type Item = Result<Message, ()>;
    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        self.incoming.poll_recv(cx)
    }
}
impl Sink<Message> for ControlledSocket {
    type Error = ();
    fn poll_ready(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Result<(), ()>> {
        if self.behavior.block_write {
            Poll::Pending
        } else {
            Poll::Ready(Ok(()))
        }
    }
    fn start_send(self: Pin<&mut Self>, message: Message) -> Result<(), ()> {
        self.outgoing.send(message).map_err(|_| ())
    }
    fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Result<(), ()>> {
        Poll::Ready(Ok(()))
    }
    fn poll_close(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Result<(), ()>> {
        if self.behavior.block_close {
            Poll::Pending
        } else if self.behavior.fail_close {
            Poll::Ready(Err(()))
        } else {
            Poll::Ready(Ok(()))
        }
    }
}
struct Peer {
    incoming: mpsc::UnboundedSender<Result<Message, ()>>,
    outgoing: mpsc::UnboundedReceiver<Message>,
}
impl Peer {
    fn event(&self, event: Value) {
        self.incoming
            .send(Ok(Message::Text(event.to_string().into())))
            .unwrap();
    }
    async fn expect_close(&mut self) {
        let message = timeout(Duration::from_millis(500), self.outgoing.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(message.to_text().unwrap()).unwrap(),
            json!({"type":"session.close"})
        );
    }
}
fn running(behavior: SocketBehavior) -> (Arc<State>, Peer, tokio::task::JoinHandle<()>) {
    let state = Arc::new(State::new());
    let lease = Lease::begin(state.clone(), identity("current", "current-epoch")).unwrap();
    let (commands, requests) = mpsc::channel(16);
    lease.activate(commands).unwrap();
    let (incoming, input) = mpsc::unbounded_channel();
    let (output, outgoing) = mpsc::unbounded_channel();
    let socket = ControlledSocket {
        incoming: input,
        outgoing: output,
        behavior,
    };
    let policy = live::ClosePolicy {
        drain: Duration::from_millis(80),
        write: Duration::from_millis(20),
        transport: Duration::from_millis(20),
        health: Duration::from_millis(10),
    };
    let owner = tokio::spawn(live::run_session(
        state.clone(),
        lease,
        socket,
        requests,
        policy,
    ));
    (state, Peer { incoming, outgoing }, owner)
}
fn stopping(state: Arc<State>) -> tokio::task::JoinHandle<Result<Value, Fault>> {
    tokio::spawn(async move {
        dispatch(
            state,
            reqwest::Client::new(),
            &stop_request("current", "current-epoch"),
        )
        .await
    })
}
async fn finish_normally(state: Arc<State>, peer: &mut Peer) -> Value {
    let result = stopping(state);
    peer.expect_close().await;
    peer.event(json!({"type":"session.closed"}));
    timeout(Duration::from_millis(500), result)
        .await
        .unwrap()
        .unwrap()
        .unwrap()
}
fn assert_terminal(state: &Arc<State>, receipt: &Value) {
    let events: Vec<Value> = state
        .queue
        .lock()
        .unwrap()
        .values
        .iter()
        .map(|value| serde_json::from_str(value).unwrap())
        .filter(|event: &Value| event["event"] == "live_closed")
        .collect();
    assert_eq!(events.len(), 1);
    assert_eq!(&events[0]["receipt"], receipt);
    assert_eq!(events[0]["epoch_id"], "current-epoch");
    // A terminal event is sufficient to start the next epoch immediately.
    let next = Lease::begin(state.clone(), identity("next", "next-epoch")).unwrap();
    assert!(!*next.stop.borrow());
}

#[tokio::test]
async fn duplicate_stops_share_one_wire_close_and_stable_receipt() {
    let (state, mut peer, owner) = running(SocketBehavior::default());
    let first = stopping(state.clone());
    let second = stopping(state.clone());
    peer.expect_close().await;
    peer.event(json!({"type":"turn.created", "turn":{"id":"a"}}));
    peer.event(
        json!({"type":"turn.done", "turn":{"id":"a", "role":"assistant", "transcript":"done"}}),
    );
    peer.event(json!({"type":"session.closed"}));
    let one = first.await.unwrap().unwrap();
    let two = second.await.unwrap().unwrap();
    owner.await.unwrap();
    assert_eq!(one, two);
    assert_eq!(one["providerClosed"], true);
    assert_eq!(one["captureComplete"], true);
    assert_eq!(one["openTurnCount"], 0);
    assert_eq!(one["wireIncomplete"], false);
    assert!(peer.outgoing.try_recv().is_err());
    assert_terminal(&state, &one);
    let repeated = stopping(state.clone()).await.unwrap().unwrap();
    assert_eq!(one, repeated);
}

#[tokio::test]
async fn cancelling_a_stop_waiter_does_not_cancel_session_cleanup() {
    let (state, mut peer, owner) = running(SocketBehavior::default());
    let cancelled = stopping(state.clone());
    peer.expect_close().await;
    cancelled.abort();
    assert!(cancelled.await.unwrap_err().is_cancelled());
    let successor = stopping(state.clone());
    peer.event(json!({"type":"session.closed"}));
    let receipt = successor.await.unwrap().unwrap();
    assert_eq!(receipt["captureComplete"], true);
    owner.await.unwrap();
    assert!(peer.outgoing.try_recv().is_err());
    assert_terminal(&state, &receipt);
}

#[tokio::test]
async fn stale_stop_does_not_cancel_preparation_or_reuse_completed_identity() {
    let state = Arc::new(State::new());
    let lease = Lease::begin(state.clone(), identity("current", "current-epoch")).unwrap();
    let stale = dispatch(
        state.clone(),
        reqwest::Client::new(),
        &stop_request("old", "old-epoch"),
    )
    .await;
    assert_eq!(stale.unwrap_err().0, "SESSION_MISMATCH");
    assert!(!*lease.stop.borrow());
    let stop = stopping(state.clone());
    let mut signal = lease.stop.clone();
    timeout(Duration::from_millis(500), signal.wait_for(|value| *value))
        .await
        .unwrap()
        .unwrap();
    assert!(Lease::begin(state.clone(), identity("next", "next-epoch")).is_err());
    drop(lease);
    let receipt = stop.await.unwrap().unwrap();
    assert_eq!(receipt["captureComplete"], false);
    assert_eq!(receipt["providerClosed"], false);
    assert_eq!(receipt["wireIncomplete"], true);
    assert!(Lease::begin(state.clone(), identity("current", "current-epoch")).is_err());
    let next = Lease::begin(state.clone(), identity("next", "next-epoch")).unwrap();
    assert_eq!(stopping(state.clone()).await.unwrap().unwrap(), receipt);
    assert!(!*next.stop.borrow());
}

#[tokio::test]
async fn close_deadline_survives_continuous_incoming_events() {
    let (state, mut peer, owner) = running(SocketBehavior::default());
    let stop = stopping(state.clone());
    peer.expect_close().await;
    let incoming = peer.incoming.clone();
    let traffic = tokio::spawn(async move {
        loop {
            if incoming
                .send(Ok(Message::Text(
                    "{\"type\":\"output_audio.delta\"}".into(),
                )))
                .is_err()
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    });
    let receipt = timeout(Duration::from_millis(500), stop)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    owner.await.unwrap();
    traffic.await.unwrap();
    assert_eq!(receipt["reason"], "close_timeout");
    assert_eq!(receipt["providerClosed"], false);
    assert_eq!(receipt["captureComplete"], false);
    assert_eq!(receipt["wireIncomplete"], true);
    assert_terminal(&state, &receipt);
}

#[tokio::test]
async fn blocked_close_write_has_bounded_incomplete_result() {
    let (state, _peer, owner) = running(SocketBehavior {
        block_write: true,
        ..SocketBehavior::default()
    });
    let receipt = timeout(Duration::from_millis(500), stopping(state.clone()))
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    owner.await.unwrap();
    assert_eq!(receipt["reason"], "close_write_failed");
    assert_eq!(receipt["sessionCloseSent"], false);
    assert_eq!(receipt["captureComplete"], false);
    assert_terminal(&state, &receipt);
}

#[tokio::test]
async fn blocked_or_failed_transport_close_still_publishes_terminal_evidence() {
    for block_close in [true, false] {
        let (state, mut peer, owner) = running(SocketBehavior {
            block_close,
            fail_close: !block_close,
            ..SocketBehavior::default()
        });
        let receipt = finish_normally(state.clone(), &mut peer).await;
        owner.await.unwrap();
        assert_eq!(receipt["providerClosed"], true);
        assert_eq!(receipt["captureComplete"], false);
        assert_eq!(receipt["wireIncomplete"], true);
        assert_eq!(receipt["reason"], "transport_close_failed");
        assert_terminal(&state, &receipt);
    }
}

#[tokio::test]
async fn provider_or_transport_failure_never_becomes_success() {
    for provider_error in [true, false] {
        let (state, mut peer, owner) = running(SocketBehavior::default());
        let result = stopping(state.clone());
        peer.expect_close().await;
        if provider_error {
            peer.event(json!({"type":"error", "message":"private-body"}));
        } else {
            peer.incoming.send(Err(())).unwrap();
        }
        let receipt = result.await.unwrap().unwrap();
        owner.await.unwrap();
        assert_eq!(receipt["captureComplete"], false);
        assert_eq!(receipt["wireIncomplete"], true);
        assert!(!receipt.to_string().contains("private-body"));
        assert_terminal(&state, &receipt);
    }
}

#[tokio::test]
async fn provider_close_with_an_open_turn_keeps_incomplete_evidence() {
    let (state, mut peer, owner) = running(SocketBehavior::default());
    peer.event(json!({"type":"turn.created", "turn":{"id":"unfinished"}}));
    let receipt = finish_normally(state.clone(), &mut peer).await;
    owner.await.unwrap();
    assert_eq!(receipt["providerClosed"], true);
    assert_eq!(receipt["openTurnCount"], 1);
    assert_eq!(receipt["captureComplete"], false);
    assert_terminal(&state, &receipt);
}

#[tokio::test]
async fn spontaneous_close_receipt_is_reused_without_stopping_the_next_epoch() {
    let (state, peer, owner) = running(SocketBehavior::default());
    peer.event(json!({"type":"session.closed"}));
    owner.await.unwrap();
    let next = Lease::begin(state.clone(), identity("next", "next-epoch")).unwrap();
    let receipt = stopping(state.clone()).await.unwrap().unwrap();
    assert_eq!(receipt["providerClosed"], true);
    assert_eq!(receipt["captureComplete"], true);
    assert_eq!(receipt["sessionCloseSent"], false);
    assert!(!*next.stop.borrow());
}

#[tokio::test]
async fn terminal_queue_overflow_invalidates_rpc_cache_and_event_together() {
    let state = Arc::new(State::new());
    let mut lease = Lease::begin(state.clone(), identity("current", "current-epoch")).unwrap();
    for _ in 0..2048 {
        state.push(json!({"event":"queued_transcript"}));
    }
    let mut evidence = wire::Receipt::default();
    evidence.observe(&json!({"type":"session.closed"}));
    lease.finish(evidence.close(true, "provider_closed"));
    let receipt = stopping(state.clone()).await.unwrap().unwrap();
    assert_eq!(receipt["captureComplete"], false);
    assert_eq!(receipt["wireIncomplete"], true);
    assert_eq!(receipt["reason"], "queue_overflow");
    assert_eq!(stopping(state.clone()).await.unwrap().unwrap(), receipt);
    assert_terminal(&state, &receipt);
}

#[tokio::test]
async fn final_provider_event_overflow_cannot_produce_complete_close() {
    let (state, peer, owner) = running(SocketBehavior::default());
    for _ in 0..2048 {
        state.push(json!({"event":"queued_transcript"}));
    }
    peer.event(json!({"type":"session.closed"}));
    owner.await.unwrap();
    let receipt = stopping(state.clone()).await.unwrap().unwrap();
    assert_eq!(receipt["providerClosed"], true);
    assert_eq!(receipt["captureComplete"], false);
    assert_eq!(receipt["wireIncomplete"], true);
    assert_terminal(&state, &receipt);
}

fn sideband_text(kind: &str, bytes: usize) -> String {
    let field = if kind.contains("input") {
        "audio"
    } else {
        "delta"
    };
    let prefix = format!("{{\"type\":\"{kind}\",\"{field}\":\"");
    let suffix = "\"}";
    format!(
        "{prefix}{}{suffix}",
        "A".repeat(bytes - prefix.len() - suffix.len())
    )
}

async fn sideband_control_barrier(state: &Arc<State>) {
    for _ in 0..100 {
        let delivered = state.queue.lock().unwrap().values.iter().any(|raw| {
            let event: Value = serde_json::from_str(raw).unwrap();
            event["event"] == "live_event" && event["payload"]["type"] == "session.updated"
        });
        if delivered {
            return;
        }
        tokio::time::sleep(Duration::from_millis(2)).await;
    }
    panic!("reflected audio prevented delivery of the following control event");
}

#[tokio::test]
async fn sideband_reflected_audio_crosses_control_limit_without_entering_event_queue() {
    for kind in [
        "output_audio.delta",
        "session.output_audio.delta",
        "conversation.output_audio.delta",
        "response.output_audio.delta",
        "response.audio.delta",
        "input_audio.append",
        "session.input_audio.append",
        "input_audio_buffer.append",
    ] {
        for bytes in [
            wire::MAX_BYTES + 1,
            wire::MAX_BYTES - 1,
            wire::MAX_BYTES,
            wire::MAX_BYTES * 2,
        ] {
            let (state, mut peer, owner) = running(SocketBehavior::default());
            peer.incoming
                .send(Ok(Message::Text(sideband_text(kind, bytes).into())))
                .unwrap();
            peer.event(json!({"type":"session.updated"}));
            sideband_control_barrier(&state).await;
            let receipt = finish_normally(state.clone(), &mut peer).await;
            owner.await.unwrap();
            assert_eq!(receipt["captureComplete"], true);
            assert_eq!(receipt["sidebandAudioEvents"], 1);
            assert_eq!(receipt["sidebandAudioBytes"], bytes);
            assert_eq!(receipt["sidebandAudioMaxBytes"], bytes);
            assert_eq!(
                receipt["sidebandAudioOverControlLimitEvents"],
                usize::from(bytes > wire::MAX_BYTES)
            );
            assert!(
                state
                    .queue
                    .lock()
                    .unwrap()
                    .values
                    .iter()
                    .all(|value| !value.contains("AAAA"))
            );
        }
    }
}

#[tokio::test]
async fn sideband_large_control_and_unknown_events_close_protocol_but_remain_incomplete() {
    for kind in ["turn.delta", "session.updated", "unknown.future_event"] {
        let (state, mut peer, owner) = running(SocketBehavior::default());
        let bytes = wire::MAX_BYTES + 1;
        peer.incoming
            .send(Ok(Message::Text(sideband_text(kind, bytes).into())))
            .unwrap();
        // A healthy transport must attempt session.close even before a caller's Stop.
        peer.expect_close().await;
        peer.event(json!({"type":"session.closed"}));
        owner.await.unwrap();
        let receipt = stopping(state.clone()).await.unwrap().unwrap();
        assert_eq!(receipt["reason"], "event_too_large");
        assert_eq!(receipt["sidebandFaultReason"], "event_too_large");
        assert_eq!(receipt["sidebandFaultBytes"], bytes);
        assert_eq!(receipt["sidebandFaultCategory"], "non_audio");
        assert_eq!(receipt["sidebandCloseReason"], "provider_closed");
        assert_eq!(receipt["sessionCloseSent"], true);
        assert_eq!(receipt["providerClosed"], true);
        assert_eq!(receipt["captureComplete"], false);
        assert_eq!(receipt["wireIncomplete"], true);
        assert!(peer.outgoing.try_recv().is_err());
        assert_eq!(stopping(state.clone()).await.unwrap().unwrap(), receipt);
        assert!(
            state
                .queue
                .lock()
                .unwrap()
                .values
                .iter()
                .all(|value| !value.contains("AAAA"))
        );
        assert_terminal(&state, &receipt);
    }
}

#[tokio::test]
async fn sideband_malformed_or_ambiguous_audio_is_not_silently_discarded() {
    for raw in [
        "{\"type\":\"session.output_audio.delta\",\"delta\":\"PRIVATE_TEST_BODY",
        "{\"type\":\"session.output_audio.delta\",\"type\":\"error\",\"delta\":\"PRIVATE_TEST_BODY\"}",
        "{\"type\":42,\"delta\":\"PRIVATE_TEST_BODY\"}",
        "{\"delta\":\"PRIVATE_TEST_BODY\"}",
        "[\"session.output_audio.delta\"]",
    ] {
        let (state, mut peer, owner) = running(SocketBehavior::default());
        peer.incoming.send(Ok(Message::Text(raw.into()))).unwrap();
        peer.expect_close().await;
        peer.event(json!({"type":"session.closed"}));
        owner.await.unwrap();
        let receipt = stopping(state.clone()).await.unwrap().unwrap();
        assert_eq!(receipt["reason"], "invalid_event");
        assert_eq!(receipt["sidebandFaultBytes"], raw.len());
        assert_eq!(receipt["sidebandFaultCategory"], "invalid");
        assert_eq!(receipt["providerClosed"], true);
        assert_eq!(receipt["captureComplete"], false);
        assert!(!receipt.to_string().contains("PRIVATE_TEST_BODY"));
        assert!(
            state
                .queue
                .lock()
                .unwrap()
                .values
                .iter()
                .all(|value| !value.contains("PRIVATE_TEST_BODY"))
        );
    }
}

#[tokio::test]
async fn sideband_fault_close_deadline_and_write_failure_preserve_first_cause() {
    for blocked in [false, true] {
        let (state, mut peer, owner) = running(SocketBehavior {
            block_write: blocked,
            ..SocketBehavior::default()
        });
        peer.incoming
            .send(Ok(Message::Text(
                sideband_text("turn.delta", wire::MAX_BYTES + 1).into(),
            )))
            .unwrap();
        if !blocked {
            peer.expect_close().await;
        }
        timeout(Duration::from_millis(500), owner)
            .await
            .unwrap()
            .unwrap();
        let receipt = stopping(state.clone()).await.unwrap().unwrap();
        assert_eq!(receipt["reason"], "event_too_large");
        assert_eq!(
            receipt["sidebandCloseReason"],
            if blocked {
                "close_write_failed"
            } else {
                "close_timeout"
            }
        );
        assert_eq!(receipt["sessionCloseSent"], !blocked);
        assert_eq!(receipt["providerClosed"], false);
        assert_eq!(receipt["captureComplete"], false);
        assert_terminal(&state, &receipt);
    }
}

#[tokio::test]
async fn sideband_fault_during_user_stop_does_not_repeat_close_or_hide_loss() {
    let (state, mut peer, owner) = running(SocketBehavior::default());
    let close = stopping(state.clone());
    peer.expect_close().await;
    peer.incoming
        .send(Ok(Message::Text(
            sideband_text("unknown.event", wire::MAX_BYTES + 1).into(),
        )))
        .unwrap();
    peer.event(json!({"type":"session.closed"}));
    let receipt = close.await.unwrap().unwrap();
    owner.await.unwrap();
    assert_eq!(receipt["reason"], "event_too_large");
    assert_eq!(receipt["providerClosed"], true);
    assert_eq!(receipt["captureComplete"], false);
    assert_eq!(receipt["sessionCloseSent"], true);
    assert!(peer.outgoing.try_recv().is_err());
    assert_terminal(&state, &receipt);
}

#[tokio::test]
async fn sideband_deep_ignored_audio_is_bounded_before_deserialization() {
    let (state, mut peer, owner) = running(SocketBehavior::default());
    let raw = format!(
        "{{\"type\":\"session.output_audio.delta\",\"delta\":{}0{}}}",
        "[".repeat(1_000),
        "]".repeat(1_000)
    );
    peer.incoming
        .send(Ok(Message::Text(raw.clone().into())))
        .unwrap();
    peer.expect_close().await;
    peer.event(json!({"type":"session.closed"}));
    owner.await.unwrap();
    let receipt = stopping(state.clone()).await.unwrap().unwrap();
    assert_eq!(receipt["sidebandFaultReason"], "invalid_event");
    assert_eq!(receipt["sidebandFaultBytes"], raw.len());
    assert_eq!(receipt["sidebandAudioEvents"], 0);
    assert_eq!(receipt["providerClosed"], true);
    assert_eq!(receipt["captureComplete"], false);
}
