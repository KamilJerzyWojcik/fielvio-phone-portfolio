//! Thin mobile adaptation of the pinned Codex FramelessBidi request and receipt
//! formats. See PROVENANCE.json and LICENSE-APACHE for the upstream source.
use serde_json::{Value, json};
use std::collections::HashSet;

pub const VOICES: [&str; 9] = [
    "juniper", "maple", "spruce", "ember", "vale", "breeze", "arbor", "sol", "cove",
];
pub const MAX_BYTES: usize = 256 * 1024;

pub fn required<'a>(p: &'a Value, name: &str) -> Result<&'a str, &'static str> {
    p.get(name)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or("INVALID_PARAMS")
}
pub fn session_payload(p: &Value) -> Result<Value, &'static str> {
    if !matches!(
        required(p, "mode")?,
        "captions" | "translated_captions" | "lector"
    ) {
        return Err("MODE_UNSUPPORTED");
    }
    let voice = required(p, "voice")?;
    if !VOICES.contains(&voice) {
        return Err("VOICE_UNSUPPORTED");
    }
    let model = required(p, "model")?;
    if model.len() > 128
        || !model
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
    {
        return Err("MODEL_INVALID");
    }
    let instructions = p
        .get("prompt")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(Ok)
        .unwrap_or_else(|| required(p, "instructions"))?;
    if instructions.len() > 32 * 1024 {
        return Err("INSTRUCTIONS_TOO_LARGE");
    }
    let mut result = json!({"model":model,"instructions":instructions,"audio":{"output":{"voice":voice}},"delegation":{"type":"client","ack_filler":false}});
    if let Some(items) = p.get("initial_items") {
        let items = items.as_array().ok_or("INITIAL_ITEMS_INVALID")?;
        if items.len() > 16 {
            return Err("INITIAL_ITEMS_INVALID");
        }
        let mut prepared = Vec::new();
        for item in items {
            let role = required(item, "role")?;
            if !matches!(role, "user" | "developer" | "assistant") {
                return Err("INITIAL_ITEMS_INVALID");
            }
            let text = required(item, "text")?;
            if text.len() > 32 * 1024 {
                return Err("INITIAL_ITEMS_INVALID");
            }
            prepared.push(json!({"type":"message","role":role,"content":[{"type":if role=="assistant"{"output_text"}else{"input_text"},"text":text}]}));
        }
        if !prepared.is_empty() {
            result["initial_items"] = json!(prepared);
        }
    }
    Ok(result)
}
pub fn call_id(location: &str) -> Result<String, &'static str> {
    let candidate = location
        .split('?')
        .next()
        .unwrap_or("")
        .rsplit('/')
        .find(|s| !s.is_empty())
        .unwrap_or("");
    if candidate.is_empty()
        || candidate.len() > 256
        || !candidate
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
    {
        return Err("CALL_ID_INVALID");
    }
    Ok(candidate.into())
}
#[derive(Default)]
pub struct Receipt {
    pub seq: u64,
    pub provider_closed: bool,
    pub incomplete: bool,
    pub open_turns: HashSet<String>,
}
impl Receipt {
    pub fn observe(&mut self, payload: &Value) {
        self.seq += 1;
        let kind = payload.get("type").and_then(Value::as_str).unwrap_or("");
        let turn_id = payload
            .pointer("/turn/id")
            .and_then(Value::as_str)
            .or_else(|| payload.get("turn_id").and_then(Value::as_str))
            .filter(|s| !s.is_empty());
        match kind {
            "turn.created" => {
                if let Some(id) = turn_id {
                    self.open_turns.insert(id.into());
                } else {
                    self.incomplete = true;
                }
            }
            "turn.delta" => {
                if let Some(id) = turn_id {
                    self.open_turns.insert(id.into());
                }
            }
            "turn.done" => {
                match (
                    turn_id,
                    payload.pointer("/turn/role").and_then(Value::as_str),
                    payload.pointer("/turn/transcript").and_then(Value::as_str),
                ) {
                    (Some(id), Some("user" | "assistant"), Some(_)) => {
                        self.open_turns.remove(id);
                    }
                    _ => self.incomplete = true,
                }
            }
            "session.closed" => self.provider_closed = true,
            _ => {}
        }
    }
    pub fn close(&self, sent: bool, reason: &str) -> Value {
        json!({"type":"stella_internal_close","lastSeq":self.seq,"providerClosed":self.provider_closed,
          "captureComplete":self.provider_closed&&!self.incomplete&&self.open_turns.is_empty(),
          "reason":reason,"sessionCloseSent":sent,"openTurnCount":self.open_turns.len(),"wireIncomplete":self.incomplete})
    }
}
