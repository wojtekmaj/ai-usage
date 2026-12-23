mod claude;
mod claude_session;
mod codex;
mod copilot;

use chrono::{DateTime, Utc};

use crate::models::ProviderSnapshot;

pub use claude::refresh as refresh_claude;
pub use claude_session::{refresh_session as refresh_claude_session, sign_in as sign_in_claude};

pub use copilot::{
    CopilotDeviceCode, CopilotHost, CopilotPollResult, poll_copilot_token,
    request_copilot_device_code,
};

pub async fn preheat_codex() -> Result<(), ProviderError> {
    codex::preheat().await
}

#[derive(Debug, thiserror::Error)]
pub enum ProviderError {
    #[error("{0}")]
    MissingAuth(String),
    #[error("{0}")]
    CredentialAccess(String),
    #[error("{0}")]
    InvalidAuth(String),
    #[error("{0}")]
    Network(String),
    #[error("Claude usage is rate limited. Usage will retry automatically.")]
    RateLimited(i64),
    #[error("{0}")]
    InvalidResponse(String),
}

pub async fn refresh_all(
    copilot_host: &CopilotHost,
    copilot_token: Option<&str>,
    claude_credentials_json: Option<&str>,
    now: DateTime<Utc>,
) -> Vec<ProviderSnapshot> {
    let (codex, claude, copilot) = tokio::join!(
        codex::refresh(now),
        claude::refresh(claude_credentials_json, now),
        copilot::refresh(copilot_host, copilot_token, now),
    );
    vec![codex, claude, copilot]
}
