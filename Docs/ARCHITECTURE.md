# Architecture

## Overview

AI Usage consists of independent native macOS and Windows 11 shells around a shared Rust data core and shared JSON localization catalogs. It tracks remaining usage for three providers:

- Codex
- Claude
- GitHub Copilot

The macOS app is SwiftUI/AppKit. The Windows app is WinUI 3 on the current stable Windows App SDK and .NET, with direct Win32 shell integration for notification-area icons. Each platform is packaged and distributed independently.

The portable Windows build references only the modular WinUI, Foundation, Interactive Experiences, and Runtime packages rather than the full Windows App SDK metapackage. It uses source-generated JSON metadata so the self-contained .NET application can be safely trimmed without removing persisted models or shared-core protocol types.

## Package Layout

```text
Sources/AiUsageApp/
  App/         App bootstrap, environment, status item, settings window
  Domain/      Shared models, localization, display pace evaluation, formatting
  Providers/   shared-core client plus platform-specific credential integrations
  Services/    Keychain, persistence, notifications, logs
  UI/          SwiftUI views used in the popover and settings window
  Resources/   Provider icons and other bundled assets

apps/windows/AiUsage.Windows/
  Domain/      Windows domain models and preferences
  Interop/     Shell_NotifyIcon tray integration
  Services/    shared-core client, persistence, Credential Manager, notifications
  UI/          reusable WinUI usage-card construction

core/ai-usage-core/
  parsers/     provider payload and credential parsing
  providers/   provider HTTP/auth integrations
  schedule/    shared pace and alert evaluation
  protocol/    versioned, batch-oriented JSON process protocol

shared/localization/
  Canonical catalogs for all seven supported languages

Tests/AiUsageAppTests/
  Formatting, persistence, protocol integration, and small domain-level tests
```

## Runtime Flow

1. The platform shell creates one application environment and one shared-core client.
2. `AppEnvironment.start()` creates the status item and settings window controllers.
3. The environment loads persisted snapshots and preferences, requests notification permission, and starts the refresh loop.
4. The refresh loop makes one request to the bundled `ai-usage-core` helper. The core refreshes every provider concurrently and returns exactly one `ProviderSnapshot` per provider.
5. The shell validates the complete snapshot set, persists it, surfaces it in the UI, and sends one batch of pace-alert evaluations back through the core.

`AppEnvironment` is the hub for app state. It owns:

- current provider snapshots
- refresh state and refresh errors
- user preferences
- Keychain access
- notification processing
- diagnostic logging

The core is a short-lived helper rather than a background service. The UI sends one JSON request over standard input and receives one JSON response over standard output. Refresh and schedule requests are batched. Claude authentication recovery can make one additional `refreshClaude` request, so retrying Claude does not refresh the other providers. This keeps crashes and credentials isolated, avoids a local port, and lets each platform retain its native secret store.

Every request and response carries an explicit protocol version. Both shells reject mismatched helpers and incomplete or duplicate refresh result sets instead of silently decoding a partially compatible contract.

## UI Structure

### Menu bar item

`StatusItemController` renders a custom AppKit status item that shows one percentage per visible provider. The provider list comes from user preferences and is displayed alphabetically.

- Left click toggles the SwiftUI popover.
- Right click opens a context menu with `Refresh`, `Settings`, and `Quit`.

### Windows system tray

`TrayIconManager` uses `Shell_NotifyIcon` directly and creates one icon for every provider enabled in preferences. Left click toggles a transient, acrylic WinUI usage panel next to the notification area. Right click opens native `Refresh`, `Settings`, and `Quit` commands. The full settings window is separate from the quick panel.

### Popover

`UsagePanelView` on macOS and `UsageFlyoutWindow` on Windows are the read-only quick dashboards. They show cards for the providers enabled in display preferences:

- Claude 5-hour usage
- Claude 7-day usage
- Codex 5-hour usage
- Codex weekly usage
- Codex credits
- Codex available limit resets
- GitHub Copilot monthly quota

Each card renders:

- the current remaining value
- a remaining-usage progress bar
- a time-based comparison bar when that metric supports schedule evaluation
- the next reset time when it is known

### Settings window

The SwiftUI `SettingsView` and WinUI `MainWindow` are divided into five equivalent sections:

- `Accounts`
- `Display`
- `Notifications`
- `Logs`
- `About`

The settings window is hosted through AppKit so it behaves like a conventional macOS preferences window, while the contents remain SwiftUI.

## Provider Layer

The canonical parsing, provider HTTP, GitHub device-flow, and alert-scheduling boundary lives in the Rust core. The macOS shell only reads platform-specific credentials, passes the Claude credentials JSON and Copilot token to the helper, and exposes account state plus sign-in/sign-out operations to the UI. Codex credentials are read directly by the helper from the local Codex auth file.

Each provider returns a `ProviderSnapshot` that includes:

- provider identity
- auth state
- fetch state
- fetched timestamp
- usage metrics
- error details
- source description

### Codex provider

The shared core uses the local Codex auth file created by the Codex desktop app or Codex CLI.

Refresh behavior:

1. Read `~/.codex/auth.json` or `$CODEX_HOME/auth.json`.
2. Refresh the OAuth token when the local auth state is stale.
3. Resolve the effective ChatGPT base URL from Codex config.
4. Fetch usage directly from the Codex API and parse the JSON response.

Codex currently exposes six metrics:

- 5-hour window
- weekly window
- credits balance
- available limit resets

### Claude provider

Both shells pass their app-managed Claude credentials to the shared core. Until the user connects directly, they can read local Claude Code credentials as a fallback.

Refresh behavior:

1. Read app-managed Claude OAuth auth from the platform vault, or use local Claude Code credentials.
2. Validate that the token includes the scope required for usage requests.
3. Fetch usage from `https://api.anthropic.com/api/oauth/usage`.
4. Parse the returned payload into 5-hour and 7-day usage metrics.

Missing or rejected credentials use `signedOut`; credential-access, network, and API failures retain `configured`. Both shells hide Claude metrics when the snapshot is unhealthy or recovery is pending. Failed refreshes replace previous metrics instead of carrying old values forward. For the local fallback, Windows reads the credential file on each refresh. macOS caches credentials, reloads them without interaction when expired or unhealthy, and retries a rejected cached token only if the stored credentials changed. Expired fallback credentials require sign-in because the app never renews another application's session.

**Sign in to Claude** starts `signInClaude` in the shared core. It uses authorization-code OAuth with PKCE, `user:profile` scope, and a state-validated callback bound to IPv4 loopback on an ephemeral port. The listener closes after sign-in, cancellation, or a five-minute timeout. The resulting credentials are stored under `claude.oauth-session` in the app's platform vault, independently of Claude Code's login.

For that connection, `refreshClaudeSession` renews tokens five minutes before expiry or once after an authentication rejection, then fetches usage. It returns rotated credentials even if usage fails, so the shell can persist them before the next refresh. The shells retain unsaved credentials in memory and retry failed vault writes; macOS background reads and writes prohibit interaction. Persisted retry deadlines honor rate limits, and an `invalid_grant` stops renewal attempts until a new sign-in. A managed refresh uses a separate core request and replaces the placeholder Claude result from the batched refresh. Claude Code credentials remain read-only and are used only when there is no app-managed connection.

Claude currently exposes two metrics:

- 5-hour window
- 7-day window

### GitHub Copilot provider

Le cœur partagé exécute le flux OAuth par appareil et les shells stockent le jeton dans le Keychain ou le Gestionnaire d’identifiants Windows. Un seul hôte Copilot est actif à la fois : `github.com` (valeur par défaut et migration de la clé historique) ou un hôte GitHub Enterprise Cloud `<tenant>.ghe.com`. Les jetons des autres hôtes restent dans le coffre-fort, mais ne sont ni utilisés ni supprimés lors d’un changement d’hôte ; la déconnexion supprime uniquement le jeton de l’hôte actif. Un jeton déjà enregistré peut être activé sur un autre hôte, tandis qu’un nouvel échec ou une annulation OAuth rétablit l’hôte précédent. Lors d’une reconnexion sur le même hôte, snapshots et alertes Copilot sont invalidés après l’enregistrement du nouveau jeton.

L’entrée accepte `github.com` ou un seul sous-domaine valide de `ghe.com`, avec HTTPS facultatif normalisé. Les ports, chemins, paramètres, fragments, identifiants intégrés, domaines API saisis directement et hôtes ressemblants sont refusés. Les URL de flux OAuth et d’API sont construites à partir de cet hôte validé, et les clients HTTP ne suivent aucune redirection. L’URL de vérification est validée dans le cœur puis à nouveau avant ouverture par le shell.

Pour `github.com`, le cœur utilise les URL publiques GitHub et `https://api.github.com/copilot_internal/user`. Pour un locataire GHE Cloud, il construit les URL OAuth sous `https://<tenant>.ghe.com` et l’URL d’utilisation sous `https://api.<tenant>.ghe.com/copilot_internal/user`. L’identifiant client OAuth existant et la disponibilité de cet endpoint interne sur GHE Cloud sont des hypothèses non vérifiées : aucune compatibilité avec une instance particulière n’est garantie. GHES auto-hébergé n’est pas pris en charge. Les réponses HTTP en erreur sont affichées sans recopier leur contenu dans les journaux.

Le flux ne renouvelle pas les jetons Copilot. Si la réponse OAuth contient un champ d’expiration ou de renouvellement, le jeton n’est pas enregistré et le shell affiche que cette durée de vie n’est pas gérée ; aucune compatibilité n’est affirmée pour ce type de réponse. Si un jeton précédemment enregistré est ensuite rejeté ou expiré, l’erreur est affichée et une nouvelle connexion est nécessaire. Les délais fournis par le serveur sont bornés. Le succès OAuth ne garantit pas la disponibilité de l’API de quota : un échec de rafraîchissement reste visible dans les réglages et l’état d’utilisation.

## Persistence

### Secret storage

Secrets are stored in Keychain on macOS and Windows Credential Manager on Windows:

- Claude Code OAuth auth may be sourced from Keychain when available.
- GitHub Copilot OAuth token

### Non-secret state

macOS persists non-secret state in `UserDefaults`. Windows persists JSON under `%LocalAppData%\AI Usage`:

- `SettingsStore` stores `DisplayPreferences`
- `UsageStore` stores provider snapshots, alert state, and Codex reset markers
- `LogStore` stores up to 300 diagnostic entries

Menu bar and panel provider visibility are each persisted as opt-out lists, so providers remain visible by default when no explicit hide setting exists. Dates are encoded in ISO 8601 so stored state remains stable across launches.

## Notifications And Scheduling

`NotificationService` evaluates refreshed metrics and sends local notifications for:

- ahead-of-schedule usage
- behind-schedule usage
- early Codex resets

The shared core owns alert eligibility, thresholds, hysteresis, and re-arming. Each shell submits all enabled metric/direction pairs as one batch and persists the resulting alert states. The native UI keeps only a small presentation-only pace calculation for drawing the comparison bar.

Refresh cadence is preference-driven. `AppEnvironment` listens for preference changes and restarts the refresh loop whenever the interval changes.

## Localization

The canonical JSON catalogs under `shared/localization` support:

- English (`en_US`)
- Polish (`pl_PL`)
- Spanish (`es_ES`)
- German (`de_DE`)
- French (`fr_FR`)
- Japanese (`ja_JP`)
- Brazilian Portuguese (`pt_BR`)

Formatting helpers such as `ResetDateTextFormatter` use the selected locale for user-facing timestamps while persistence remains UTC-based.

## Extension Points

To add a new provider:

1. Add a new `ProviderID`.
2. Implement the provider integration in the Rust core.
3. Define any new `UsageMetricKind` values.
4. Include it in the core's batched refresh result and update the platform protocol models.
5. Add localization strings, settings UI, icons, and panel cards as needed.

That separation keeps network and auth logic outside the UI and lets the app evolve provider-by-provider.
