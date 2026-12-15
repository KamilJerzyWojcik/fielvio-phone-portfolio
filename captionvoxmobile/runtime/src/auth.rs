//! Device-code and OAuth exchange adapted from pinned Codex login, without
//! desktop keyring, localhost HTTP server, subprocesses, stdout or disk storage.
use crate::{Fault, wire::required};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use reqwest::{Client, StatusCode};
use serde_json::{Value, json};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub const ISSUER: &str = "https://auth.openai.com";
pub const CLIENT_ID: &str = "app_EMoamEEZ73f0CkXaXp7hrann";

pub fn normalize_device(v: &Value) -> Result<Value, Fault> {
    let interval = v
        .get("interval")
        .and_then(|x| x.as_u64().or_else(|| x.as_str()?.trim().parse().ok()))
        .unwrap_or(5)
        .clamp(1, 15);
    let user = v
        .get("user_code")
        .or_else(|| v.get("usercode"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or(Fault("AUTH_RESPONSE_INVALID"))?;
    Ok(
        json!({"verification_url":format!("{ISSUER}/codex/device"),"user_code":user,"device_auth_id":required(v,"device_auth_id").map_err(Fault)?,"interval":interval,"expires_in":900}),
    )
}
fn account_id(id_token: &str) -> String {
    id_token
        .split('.')
        .nth(1)
        .and_then(|s| URL_SAFE_NO_PAD.decode(s).ok())
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| {
            v.pointer("/https:~1~1api.openai.com~1auth/chatgpt_account_id")
                .and_then(Value::as_str)
                .map(str::to_owned)
        })
        .unwrap_or_default()
}
pub fn tokens(v: &Value, previous: &Value) -> Result<Value, Fault> {
    let access = required(v, "access_token").map_err(Fault)?;
    let refresh = v
        .get("refresh_token")
        .and_then(Value::as_str)
        .or_else(|| previous.get("refresh_token").and_then(Value::as_str))
        .unwrap_or("");
    let id = v
        .get("id_token")
        .and_then(Value::as_str)
        .or_else(|| previous.get("id_token").and_then(Value::as_str))
        .unwrap_or("");
    let account = account_id(id);
    let account = if account.is_empty() {
        previous
            .get("account_id")
            .and_then(Value::as_str)
            .unwrap_or("")
            .into()
    } else {
        account
    };
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    Ok(
        json!({"access_token":access,"refresh_token":refresh,"id_token":id,"account_id":account,"expires_at":now+v.get("expires_in").and_then(Value::as_u64).unwrap_or(3600)}),
    )
}
pub async fn checked_json(response: reqwest::Response, auth: bool) -> Result<Value, Fault> {
    let status = response.status();
    if status == StatusCode::UNAUTHORIZED {
        return Err(Fault("AUTH_REQUIRED"));
    }
    if status == StatusCode::FORBIDDEN {
        return Err(Fault("ACCESS_DENIED"));
    }
    if !status.is_success() {
        return Err(Fault(if auth {
            "AUTH_SERVICE_ERROR"
        } else {
            "LIVE_SERVICE_ERROR"
        }));
    }
    let bytes = bounded_body(response).await?;
    serde_json::from_slice(&bytes).map_err(|_| Fault("SERVICE_RESPONSE_INVALID"))
}
pub async fn bounded_body(mut response: reqwest::Response) -> Result<Vec<u8>, Fault> {
    if response
        .content_length()
        .is_some_and(|size| size > crate::wire::MAX_BYTES as u64)
    {
        return Err(Fault("RESPONSE_TOO_LARGE"));
    }
    let mut body = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| Fault("NETWORK_RESPONSE_FAILED"))?
    {
        if body.len() + chunk.len() > crate::wire::MAX_BYTES {
            return Err(Fault("RESPONSE_TOO_LARGE"));
        }
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

pub async fn request_device(client: &Client) -> Result<Value, Fault> {
    let response = client
        .post(format!("{ISSUER}/api/accounts/deviceauth/usercode"))
        .json(&json!({"client_id":CLIENT_ID}))
        .send()
        .await
        .map_err(|_| Fault("NETWORK_REQUEST_FAILED"))?;
    normalize_device(&checked_json(response, true).await?)
}
pub async fn complete_device(client: &Client, p: &Value) -> Result<Value, Fault> {
    let auth_id = required(p, "device_auth_id").map_err(Fault)?;
    let user_code = required(p, "user_code").map_err(Fault)?;
    let interval = p
        .get("interval")
        .and_then(Value::as_u64)
        .unwrap_or(5)
        .clamp(1, 15);
    let start = tokio::time::Instant::now();
    let code = loop {
        if start.elapsed() >= Duration::from_secs(900) {
            return Err(Fault("AUTH_EXPIRED"));
        }
        let response = client
            .post(format!("{ISSUER}/api/accounts/deviceauth/token"))
            .json(&json!({"device_auth_id":auth_id,"user_code":user_code}))
            .send()
            .await
            .map_err(|_| Fault("NETWORK_REQUEST_FAILED"))?;
        if matches!(
            response.status(),
            StatusCode::FORBIDDEN | StatusCode::NOT_FOUND
        ) {
            tokio::time::sleep(Duration::from_secs(interval)).await;
            continue;
        }
        break checked_json(response, true).await?;
    };
    // No retry: the authorization code is one-time and a timeout may consume it.
    let response = client
        .post(format!("{ISSUER}/oauth/token"))
        .form(&[
            ("grant_type", "authorization_code"),
            ("client_id", CLIENT_ID),
            (
                "code",
                required(&code, "authorization_code").map_err(Fault)?,
            ),
            ("redirect_uri", &format!("{ISSUER}/deviceauth/callback")),
            (
                "code_verifier",
                required(&code, "code_verifier").map_err(Fault)?,
            ),
        ])
        .send()
        .await
        .map_err(|_| Fault("AUTH_EXCHANGE_UNCERTAIN"))?;
    tokens(&checked_json(response, true).await?, &Value::Null)
}
pub async fn refresh(client: &Client, p: &Value) -> Result<Value, Fault> {
    let response = client
        .post(format!("{ISSUER}/oauth/token"))
        .form(&[
            ("grant_type", "refresh_token"),
            ("client_id", CLIENT_ID),
            (
                "refresh_token",
                required(p, "refresh_token").map_err(Fault)?,
            ),
        ])
        .send()
        .await
        .map_err(|_| Fault("AUTH_REFRESH_UNCERTAIN"))?;
    tokens(&checked_json(response, true).await?, p)
}
#[cfg(test)]
mod http_integration_tests {
    use super::*;
    fn fixture(response: &'static str) -> String {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        std::thread::spawn(move || {
            use std::io::{Read, Write};
            let (mut socket, _) = listener.accept().unwrap();
            let mut request = [0u8; 2048];
            let _ = socket.read(&mut request);
            socket.write_all(response.as_bytes()).unwrap();
        });
        format!("http://{address}")
    }
    #[tokio::test]
    async fn rejection_does_not_copy_secrets_or_service_body() {
        let url = fixture(
            "HTTP/1.1 401 Unauthorized\r\nContent-Length: 12\r\nConnection: close\r\n\r\nsecret-token",
        );
        let response = reqwest::Client::new().get(url).send().await.unwrap();
        assert_eq!(
            checked_json(response, true).await.unwrap_err().0,
            "AUTH_REQUIRED"
        );
    }
    #[tokio::test]
    async fn service_body_is_bounded_before_allocation() {
        let url =
            fixture("HTTP/1.1 200 OK\r\nContent-Length: 99999999\r\nConnection: close\r\n\r\n{}");
        let response = reqwest::Client::new().get(url).send().await.unwrap();
        assert_eq!(
            checked_json(response, true).await.unwrap_err().0,
            "RESPONSE_TOO_LARGE"
        );
    }
}
