use std::{fmt, time::Duration};

use chrono::{DateTime, Utc};
use reqwest::{Client, StatusCode, redirect::Policy};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{
    models::{
        ProviderAuthState, ProviderFetchState, ProviderId, ProviderSnapshot, UsageMetric,
        UsageMetricKind,
    },
    parsers::{next_copilot_reset, parse_copilot_usage},
};

use super::ProviderError;

const CLIENT_ID: &str = "Iv1.b507a08c87ecfe98";
const SCOPES: &str = "read:user";
const MAX_DEVICE_CODE_TTL_SECONDS: u64 = 3_600;
const MAX_POLL_INTERVAL_SECONDS: u64 = 60;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct CopilotHost {
    host: String,
}

impl CopilotHost {
    pub fn parse(input: &str) -> Result<Self, ProviderError> {
        let input = input.trim();
        if input.is_empty() || has_unsafe_url_delimiter(input) {
            return Err(invalid_host());
        }

        let authority_and_path = if let Some((scheme, remainder)) = input.split_once("://") {
            if !scheme.eq_ignore_ascii_case("https") {
                return Err(invalid_host());
            }
            remainder
        } else {
            input
        };

        let authority = match authority_and_path.split_once('/') {
            Some((authority, "")) => authority,
            Some(_) => return Err(invalid_host()),
            None => authority_and_path,
        };
        if authority.is_empty() || authority.contains(':') || !authority.is_ascii() {
            return Err(invalid_host());
        }
        let authority = authority.to_ascii_lowercase();
        if authority == "github.com" {
            return Ok(Self { host: authority });
        }

        let Some(tenant) = authority.strip_suffix(".ghe.com") else {
            return Err(invalid_host());
        };
        if !valid_dns_label(tenant) || matches!(tenant, "api" | "auth") {
            return Err(invalid_host());
        }
        Ok(Self { host: authority })
    }

    pub fn host(&self) -> &str {
        &self.host
    }

    pub fn web_url(&self, path: &str) -> String {
        format!("https://{}{path}", self.host)
    }

    pub fn api_url(&self, path: &str) -> String {
        let api_host = if self.host == "github.com" {
            "api.github.com".to_owned()
        } else {
            format!("api.{}", self.host)
        };
        format!("https://{api_host}{path}")
    }

    fn accepts_verification_uri(&self, input: &str) -> bool {
        let Some((scheme, remainder)) = input.split_once("://") else {
            return false;
        };
        if !scheme.eq_ignore_ascii_case("https") || has_unsafe_url_delimiter(remainder) {
            return false;
        }
        let Some((authority, path)) = remainder.split_once('/') else {
            return false;
        };
        let Ok(uri_host) = Self::parse(authority) else {
            return false;
        };
        uri_host.host == self.host && path == "login/device"
    }
}

impl fmt::Display for CopilotHost {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.host)
    }
}

fn has_unsafe_url_delimiter(input: &str) -> bool {
    input
        .chars()
        .any(|character| matches!(character, '?' | '#' | '@'))
}

fn valid_dns_label(label: &str) -> bool {
    !label.is_empty()
        && label.len() <= 63
        && label.is_ascii()
        && label
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
        && label.as_bytes()[0].is_ascii_alphanumeric()
        && label.as_bytes()[label.len() - 1].is_ascii_alphanumeric()
}

fn invalid_host() -> ProviderError {
    ProviderError::InvalidResponse(
        "Copilot host must be github.com or one tenant subdomain ending in .ghe.com, without a port or path.".to_owned(),
    )
}

fn http_client() -> Result<Client, ProviderError> {
    Client::builder()
        .redirect(Policy::none())
        .timeout(Duration::from_secs(30))
        .build()
        .map_err(network_error)
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct CopilotDeviceCode {
    #[serde(rename = "deviceCode", alias = "device_code")]
    pub device_code: String,
    #[serde(rename = "userCode", alias = "user_code")]
    pub user_code: String,
    #[serde(rename = "verificationUri", alias = "verification_uri")]
    pub verification_uri: String,
    #[serde(rename = "expiresIn", alias = "expires_in")]
    pub expires_in: u64,
    pub interval: u64,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(
    tag = "status",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum CopilotPollResult {
    Pending { retry_after_seconds: u64 },
    Complete { access_token: String },
    Expired,
}

pub async fn refresh(
    host: &CopilotHost,
    token: Option<&str>,
    now: DateTime<Utc>,
) -> ProviderSnapshot {
    let mut base_metric = UsageMetric::unavailable(UsageMetricKind::CopilotMonthly, now);
    base_metric.reset_at_utc = Some(next_copilot_reset(now));
    let base_metrics = vec![base_metric];
    let Some(token) = token.map(str::trim).filter(|token| !token.is_empty()) else {
        return ProviderSnapshot {
            provider: ProviderId::Copilot,
            auth_state: ProviderAuthState::SignedOut,
            fetch_state: ProviderFetchState::MissingAuth,
            fetched_at_utc: None,
            metrics: base_metrics,
            error_description: None,
            source_description: Some(format!("GitHub device-flow token ({host})")),
        };
    };

    match fetch_usage(host, token, now).await {
        Ok(metric) => ProviderSnapshot {
            provider: ProviderId::Copilot,
            auth_state: ProviderAuthState::Authenticated,
            fetch_state: ProviderFetchState::Ok,
            fetched_at_utc: Some(now),
            metrics: vec![metric],
            error_description: None,
            source_description: Some(format!("GitHub device-flow token ({host})")),
        },
        Err(error) => ProviderSnapshot {
            provider: ProviderId::Copilot,
            auth_state: ProviderAuthState::Configured,
            fetch_state: ProviderFetchState::Failed,
            fetched_at_utc: Some(now),
            metrics: base_metrics,
            error_description: Some(error.to_string()),
            source_description: Some(format!("GitHub device-flow token ({host})")),
        },
    }
}

pub async fn request_copilot_device_code(
    host: &CopilotHost,
) -> Result<CopilotDeviceCode, ProviderError> {
    let response = http_client()?
        .post(host.web_url("/login/device/code"))
        .header("Accept", "application/json")
        .form(&[("client_id", CLIENT_ID), ("scope", SCOPES)])
        .send()
        .await
        .map_err(network_error)?;
    if !response.status().is_success() {
        return Err(ProviderError::InvalidResponse(format!(
            "GitHub sign-in returned HTTP {}.",
            response.status().as_u16()
        )));
    }
    let code: CopilotDeviceCode = response.json().await.map_err(|_| {
        ProviderError::InvalidResponse("GitHub sign-in returned an unexpected response.".to_owned())
    })?;
    normalize_device_code(code, host)
}

fn normalize_device_code(
    mut code: CopilotDeviceCode,
    host: &CopilotHost,
) -> Result<CopilotDeviceCode, ProviderError> {
    if !host.accepts_verification_uri(&code.verification_uri) || code.expires_in == 0 {
        return Err(ProviderError::InvalidResponse(
            "GitHub sign-in returned an invalid device-code response.".to_owned(),
        ));
    }
    code.expires_in = code.expires_in.min(MAX_DEVICE_CODE_TTL_SECONDS);
    code.interval = code.interval.clamp(1, MAX_POLL_INTERVAL_SECONDS);
    code.verification_uri = host.web_url("/login/device");
    Ok(code)
}

pub async fn poll_copilot_token(
    host: &CopilotHost,
    device_code: &str,
    default_interval: u64,
) -> Result<CopilotPollResult, ProviderError> {
    let default_interval = default_interval.clamp(1, MAX_POLL_INTERVAL_SECONDS);
    let response = http_client()?
        .post(host.web_url("/login/oauth/access_token"))
        .header("Accept", "application/json")
        .form(&[
            ("client_id", CLIENT_ID),
            ("device_code", device_code),
            ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
        ])
        .send()
        .await
        .map_err(network_error)?;
    if !response.status().is_success() {
        return Err(ProviderError::InvalidResponse(format!(
            "GitHub sign-in returned HTTP {}.",
            response.status().as_u16()
        )));
    }
    let payload: Value = response.json().await.map_err(|_| {
        ProviderError::InvalidResponse("GitHub sign-in returned an unexpected response.".to_owned())
    })?;

    parse_poll_payload(payload, default_interval)
}

fn parse_poll_payload(
    payload: Value,
    default_interval: u64,
) -> Result<CopilotPollResult, ProviderError> {
    let default_interval = default_interval.clamp(1, MAX_POLL_INTERVAL_SECONDS);
    if let Some(error) = payload.get("error").and_then(Value::as_str) {
        return match error {
            "authorization_pending" => Ok(CopilotPollResult::Pending {
                retry_after_seconds: default_interval,
            }),
            "slow_down" => Ok(CopilotPollResult::Pending {
                retry_after_seconds: default_interval
                    .saturating_add(5)
                    .min(MAX_POLL_INTERVAL_SECONDS),
            }),
            "expired_token" => Ok(CopilotPollResult::Expired),
            _ => Err(ProviderError::InvalidAuth(
                "GitHub sign-in could not be completed.".to_owned(),
            )),
        };
    }

    if payload.get("refresh_token").is_some() || payload.get("expires_in").is_some() {
        return Err(ProviderError::InvalidAuth(
            "This sign-in returned expiry or refresh-token data that this app cannot safely renew. No token was saved; retry only if the authorization server can issue a non-expiring token.".to_owned(),
        ));
    }
    let access_token = payload
        .get("access_token")
        .and_then(Value::as_str)
        .filter(|token| !token.is_empty())
        .ok_or_else(|| {
            ProviderError::InvalidResponse(
                "GitHub sign-in returned an unexpected response.".to_owned(),
            )
        })?;
    Ok(CopilotPollResult::Complete {
        access_token: access_token.to_owned(),
    })
}

async fn fetch_usage(
    host: &CopilotHost,
    token: &str,
    now: DateTime<Utc>,
) -> Result<UsageMetric, ProviderError> {
    let response = http_client()?
        .get(host.api_url("/copilot_internal/user"))
        .header("Authorization", format!("token {token}"))
        .header("Accept", "application/json")
        .header("Editor-Version", "vscode/1.96.2")
        .header("Editor-Plugin-Version", "copilot-chat/0.26.7")
        .header("User-Agent", "GitHubCopilotChat/0.26.7")
        .header("X-Github-Api-Version", "2025-04-01")
        .send()
        .await
        .map_err(network_error)?;
    let status = response.status();
    if matches!(status, StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN) {
        return Err(ProviderError::InvalidAuth(
            "GitHub Copilot sign-in expired or the usage API rejected access. Sign in again and refresh.".to_owned(),
        ));
    }
    if !status.is_success() {
        return Err(ProviderError::InvalidResponse(format!(
            "GitHub Copilot usage API returned HTTP {}.",
            status.as_u16()
        )));
    }
    let payload: Value = response.json().await.map_err(|_| {
        ProviderError::InvalidResponse(
            "GitHub Copilot usage API returned an unexpected response.".to_owned(),
        )
    })?;
    parse_copilot_usage(&payload, now).map_err(|_| {
        ProviderError::InvalidResponse(
            "GitHub Copilot usage API returned an unexpected response.".to_owned(),
        )
    })
}

fn network_error(error: reqwest::Error) -> ProviderError {
    ProviderError::Network(format!("GitHub request failed: {error}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_only_public_github_or_one_ghe_tenant() {
        for (input, expected) in [
            ("github.com", "github.com"),
            ("https://GITHUB.COM/", "github.com"),
            ("my-company.ghe.com", "my-company.ghe.com"),
            ("https://my-company.ghe.com", "my-company.ghe.com"),
        ] {
            assert_eq!(CopilotHost::parse(input).unwrap().host(), expected);
        }
    }

    #[test]
    fn rejects_unsafe_hosts_and_urls() {
        for input in [
            "http://github.com",
            "https://user@github.com",
            "github.com:443",
            "github.com/path",
            "github.com?next=evil.com",
            "github.com#fragment",
            "api.my-company.ghe.com",
            "api.ghe.com",
            "auth.ghe.com",
            "my-company.ghe.com.evil.test",
            "my-company.foo.ghe.com",
            "orange_france.ghe.com",
            "-tenant.ghe.com",
            "tenant-.ghe.com",
            "tenant.ghe.com.",
            "ghe.com",
        ] {
            assert!(CopilotHost::parse(input).is_err(), "accepted {input}");
        }
    }

    #[test]
    fn constructs_only_host_bound_urls() {
        let public = CopilotHost::parse("github.com").unwrap();
        assert_eq!(
            public.web_url("/login/device/code"),
            "https://github.com/login/device/code"
        );
        assert_eq!(
            public.api_url("/copilot_internal/user"),
            "https://api.github.com/copilot_internal/user"
        );

        let enterprise = CopilotHost::parse("my-company.ghe.com").unwrap();
        assert_eq!(
            enterprise.web_url("/login/device/code"),
            "https://my-company.ghe.com/login/device/code"
        );
        assert_eq!(
            enterprise.api_url("/copilot_internal/user"),
            "https://api.my-company.ghe.com/copilot_internal/user"
        );
    }

    #[test]
    fn rejects_unhandled_token_lifecycle_fields_and_hides_oauth_error_payloads() {
        for payload in [
            serde_json::json!({"access_token": "opaque-access", "expires_in": 3600}),
            serde_json::json!({"access_token": "opaque-access", "refresh_token": "opaque-refresh"}),
        ] {
            let error = parse_poll_payload(payload, 5).unwrap_err();
            assert!(!error.to_string().contains("opaque"));
            assert!(error.to_string().contains("cannot safely renew"));
            assert!(error.to_string().contains("No token was saved"));
        }

        let error = parse_poll_payload(
            serde_json::json!({"error": "access_denied", "error_description": "sensitive server detail"}),
            5,
        ).unwrap_err();
        assert!(!error.to_string().contains("sensitive server detail"));
    }

    #[test]
    fn bounds_device_code_lifetime_and_poll_interval() {
        let host = CopilotHost::parse("my-company.ghe.com").unwrap();
        let code = normalize_device_code(
            CopilotDeviceCode {
                device_code: "device".to_owned(),
                user_code: "ABCD-EFGH".to_owned(),
                verification_uri: "https://my-company.ghe.com/login/device".to_owned(),
                expires_in: u64::MAX,
                interval: u64::MAX,
            },
            &host,
        )
        .unwrap();
        assert_eq!(code.expires_in, MAX_DEVICE_CODE_TTL_SECONDS);
        assert_eq!(code.interval, MAX_POLL_INTERVAL_SECONDS);

        let code = CopilotDeviceCode {
            expires_in: 0,
            interval: 0,
            ..code
        };
        assert!(normalize_device_code(code, &host).is_err());
    }

    #[test]
    fn maps_expected_oauth_poll_states() {
        assert!(matches!(
            parse_poll_payload(serde_json::json!({"error": "authorization_pending"}), 4).unwrap(),
            CopilotPollResult::Pending {
                retry_after_seconds: 4
            }
        ));
        assert!(matches!(
            parse_poll_payload(serde_json::json!({"access_token": "token"}), 4).unwrap(),
            CopilotPollResult::Complete { access_token } if access_token == "token"
        ));
        assert!(matches!(
            parse_poll_payload(serde_json::json!({"error": "slow_down"}), u64::MAX).unwrap(),
            CopilotPollResult::Pending {
                retry_after_seconds: MAX_POLL_INTERVAL_SECONDS
            }
        ));
    }

    #[test]
    fn verification_uri_must_match_expected_host_and_path() {
        let host = CopilotHost::parse("my-company.ghe.com").unwrap();
        assert!(host.accepts_verification_uri("https://my-company.ghe.com/login/device"));
        for uri in [
            "http://my-company.ghe.com/login/device",
            "https://github.com/login/device",
            "https://my-company.ghe.com.evil.test/login/device",
            "https://my-company.ghe.com/login/device?next=evil",
            "https://user@my-company.ghe.com/login/device",
            "https://my-company.ghe.com:443/login/device",
        ] {
            assert!(!host.accepts_verification_uri(uri), "accepted {uri}");
        }
    }

    #[tokio::test]
    async fn oauth_and_usage_client_does_not_follow_redirects() {
        use tokio::{
            io::{AsyncReadExt, AsyncWriteExt},
            net::TcpListener,
            time::timeout,
        };

        let redirect_target = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let redirect_target_address = redirect_target.local_addr().unwrap();
        let first = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let first_address = first.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut stream, _) = first.accept().await.unwrap();
            let mut request = [0; 1024];
            let _ = stream.read(&mut request).await.unwrap();
            stream.write_all(format!(
                "HTTP/1.1 302 Found\r\nLocation: http://{redirect_target_address}/moved\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            ).as_bytes()).await.unwrap();
        });

        let response = http_client()
            .unwrap()
            .get(format!("http://{first_address}/start"))
            .send()
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::FOUND);
        server.await.unwrap();
        assert!(
            timeout(Duration::from_millis(100), redirect_target.accept())
                .await
                .is_err()
        );
    }
}
