//! One owner for session identity, cancellation and terminal close evidence.
use crate::{
    Fault, State,
    live::Command,
    wire::{Receipt, required},
};
use serde_json::{Value, json};
use std::{collections::VecDeque, sync::Arc};
use tokio::sync::{mpsc, watch};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Identity {
    pub session: String,
    pub epoch: String,
}
impl Identity {
    pub fn read(params: &Value) -> Result<Self, Fault> {
        Ok(Self {
            session: required(params, "session_id").map_err(Fault)?.into(),
            epoch: required(params, "epoch_id").map_err(Fault)?.into(),
        })
    }
}

struct Session {
    identity: Identity,
    stop: watch::Sender<bool>,
    result: watch::Sender<Option<Value>>,
    commands: Option<mpsc::Sender<Command>>,
}

#[derive(Default)]
pub(crate) struct Registry {
    current: Option<Session>,
    // Bounded idempotency history. Old identities never target a newer session.
    finished: VecDeque<(Identity, Value)>,
}

pub(crate) enum StopResult {
    Finished(Value),
    Pending(watch::Receiver<Option<Value>>),
}
impl Registry {
    pub fn stop(&self, identity: &Identity) -> Result<StopResult, Fault> {
        if let Some((_, receipt)) = self.finished.iter().find(|(id, _)| id == identity) {
            return Ok(StopResult::Finished(receipt.clone()));
        }
        let session = self.current.as_ref().ok_or(Fault("NO_ACTIVE_SESSION"))?;
        if &session.identity != identity {
            return Err(Fault("SESSION_MISMATCH"));
        }
        let result = session.result.subscribe();
        session.stop.send_replace(true);
        Ok(StopResult::Pending(result))
    }
    pub fn commands(&self) -> Result<mpsc::Sender<Command>, Fault> {
        let session = self.current.as_ref().ok_or(Fault("NO_ACTIVE_SESSION"))?;
        if *session.stop.borrow() {
            return Err(Fault("SESSION_STOPPING"));
        }
        session.commands.clone().ok_or(Fault("NO_ACTIVE_SESSION"))
    }
}

/// Ownership travels from cancellable preparation to the independent socket task.
/// Dropping either owner always releases the slot with explicit incomplete evidence.
pub(crate) struct Lease {
    state: Arc<State>,
    pub identity: Identity,
    pub stop: watch::Receiver<bool>,
    finished: bool,
}
impl Lease {
    pub fn begin(state: Arc<State>, identity: Identity) -> Result<Self, Fault> {
        let (stop, stop_rx) = watch::channel(false);
        let (result, _) = watch::channel(None);
        {
            let mut registry = state.sessions.lock().unwrap_or_else(|e| e.into_inner());
            if registry.current.is_some() {
                return Err(Fault("SESSION_ALREADY_ACTIVE"));
            }
            if registry.finished.iter().any(|(id, _)| id == &identity) {
                return Err(Fault("SESSION_ALREADY_CLOSED"));
            }
            registry.current = Some(Session {
                identity: identity.clone(),
                stop,
                result,
                commands: None,
            });
        }
        Ok(Self {
            state,
            identity,
            stop: stop_rx,
            finished: false,
        })
    }
    pub fn activate(&self, commands: mpsc::Sender<Command>) -> Result<(), Fault> {
        let mut registry = self
            .state
            .sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let session = registry.current.as_mut().ok_or(Fault("CANCELLED"))?;
        if session.identity != self.identity || *session.stop.borrow() {
            return Err(Fault("CANCELLED"));
        }
        session.commands = Some(commands);
        Ok(())
    }
    pub fn finish(&mut self, receipt: Value) {
        if self.finished {
            return;
        }
        self.finished = true;
        let (result, receipt) = {
            let mut registry = self
                .state
                .sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if !registry
                .current
                .as_ref()
                .is_some_and(|session| session.identity == self.identity)
            {
                return;
            }
            // Final queue admission can itself discover lost events. Cache and
            // RPC must receive exactly the same evidence as the terminal event.
            let event = self.state.push_terminal(|delivery_lost| {
                let mut final_receipt = receipt.clone();
                if delivery_lost {
                    final_receipt["wireIncomplete"] = Value::Bool(true);
                    final_receipt["captureComplete"] = Value::Bool(false);
                    final_receipt["reason"] = Value::String("queue_overflow".into());
                }
                json!({"event":"live_closed", "session_id":self.identity.session,
                    "epoch_id":self.identity.epoch, "receipt":final_receipt})
            });
            let receipt = event["receipt"].clone();
            let session = registry.current.take().expect("matching current session");
            registry
                .finished
                .push_back((self.identity.clone(), receipt.clone()));
            while registry.finished.len() > 16 {
                registry.finished.pop_front();
            }
            (session.result, receipt)
        };
        // Consumers reacting to the event can now acquire the released slot.
        result.send_replace(Some(receipt));
    }
}
impl Drop for Lease {
    fn drop(&mut self) {
        if !self.finished {
            let receipt = Receipt {
                incomplete: true,
                ..Receipt::default()
            };
            self.finish(receipt.close(false, "owner_cancelled_or_failed"));
        }
    }
}
