using System.Diagnostics;
using AiUsage.Windows.Domain;

namespace AiUsage.Windows.Services;

internal sealed class AppEnvironment : IDisposable
{
    private readonly SemaphoreSlim refreshLock = new(1, 1);
    private readonly CancellationTokenSource lifetime = new();
    private Task? refreshLoop;
    private CancellationTokenSource? refreshLoopCancellation;
    private CancellationTokenSource? copilotSignIn;
    private CancellationTokenSource? claudeSignIn;
    private long copilotRefreshGeneration;
    private long copilotSignInAttemptGeneration;
    private long copilotPhaseGeneration;
    private string? copilotPhaseHost;

    public AppEnvironment()
    {
        Settings = new SettingsStore();
        Logs = new LogStore();
        Usage = new UsageStore();
        Credentials = new CredentialStore();
        ClaudeSession = new ClaudeSessionStore(Credentials);
        Core = new CoreClient();
        Localizer = new Localizer(Settings.Preferences.Language);
        Notifications = new NotificationService(Core, Usage, Logs);
        Updates = new UpdateChecker(Notifications, Logs);
        Snapshots = Usage.Snapshots.ToDictionary();
        Settings.Changed += SettingsChanged;
        Updates.Changed += UpdatesChanged;
    }

    public SettingsStore Settings { get; }

    public LogStore Logs { get; }

    public UsageStore Usage { get; }

    public CredentialStore Credentials { get; }

    public ClaudeSessionStore ClaudeSession { get; }

    public bool HasClaudeSession
    {
        get
        {
            try
            {
                return ClaudeSession.Load() is not null;
            }
            catch
            {
                return false;
            }
        }
    }

    public CoreClient Core { get; }

    public Localizer Localizer { get; }

    public NotificationService Notifications { get; }

    public UpdateChecker Updates { get; }

    public Dictionary<ProviderId, ProviderSnapshot> Snapshots { get; private set; }

    public bool IsRefreshing { get; private set; }

    public ClaudeReconnectPhase? ClaudeReconnectPhase { get; private set; }

    public bool IsReconnectingClaude => ClaudeReconnectPhase is not null;

    public string? ClaudeSignInError { get; private set; }

    public CopilotDeviceCode? PendingCopilotDeviceCode { get; private set; }

    public CopilotSignInPhase CopilotPhase { get; private set; }

    public bool IsSigningInCopilot => CopilotPhase != CopilotSignInPhase.Idle;

    public string? CopilotSignInError { get; private set; }

    public event EventHandler? Changed;

    public void Start()
    {
        Notifications.Start();
        RestartRefreshLoop();
        _ = RefreshAsync(lifetime.Token);
        if (Settings.Preferences.AutomaticallyCheckForUpdates)
        {
            _ = Updates.CheckIfDueAsync(Localizer, lifetime.Token);
        }
    }

    public async Task RefreshAsync(CancellationToken cancellationToken = default, bool waitForExisting = false)
    {
        if (waitForExisting)
        {
            await refreshLock.WaitAsync(cancellationToken);
        }
        else if (!await refreshLock.WaitAsync(0, cancellationToken))
        {
            return;
        }
        IsRefreshing = true;
        var generation = copilotRefreshGeneration;
        var copilotHost = Settings.CopilotHost;
        OnChanged();
        try
        {
            var previous = Snapshots.ToDictionary();
            var token = Credentials.Load(CopilotHostAddress.TokenAccount(copilotHost));
            var session = ClaudeSession.Load();
            var refreshedSnapshots = await Core.RefreshAsync(copilotHost, token, session is null ? null : "{}", cancellationToken);
            if (generation != copilotRefreshGeneration) return;
            var updated = refreshedSnapshots.ToDictionary(snapshot => snapshot.Provider);
            if (session is not null)
            {
                try
                {
                    updated[ProviderId.Claude] = await RefreshClaudeSessionAsync(session, cancellationToken);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception error)
                {
                    updated[ProviderId.Claude] = new ProviderSnapshot(
                        ProviderId.Claude,
                        ProviderAuthState.Configured,
                        ProviderFetchState.Failed,
                        DateTimeOffset.UtcNow,
                        [],
                        error.Message,
                        "AI Usage Claude connection");
                }
            }
            if (updated.GetValueOrDefault(ProviderId.Claude)?.FetchState == ProviderFetchState.Ok)
            {
                ClaudeSignInError = null;
            }
            if (generation != copilotRefreshGeneration) return;

            Snapshots = updated;
            Usage.SaveSnapshots(Snapshots);

            foreach (var snapshot in Snapshots.Values)
            {
                var level = snapshot.FetchState switch
                {
                    ProviderFetchState.Ok => AppLogLevel.Info,
                    ProviderFetchState.MissingAuth => AppLogLevel.Warning,
                    _ => AppLogLevel.Error,
                };
                Logs.Append(level, snapshot.Provider.ToString().ToLowerInvariant(),
                    snapshot.FetchState == ProviderFetchState.Ok
                        ? "Usage refreshed."
                        : snapshot.ErrorDescription ?? "Authentication is not configured.");
            }
            await Notifications.ProcessRefreshAsync(
                previous,
                Snapshots,
                Settings.Preferences,
                Localizer,
                DateTimeOffset.UtcNow,
                cancellationToken,
                () => generation == copilotRefreshGeneration);
            if (generation != copilotRefreshGeneration)
            {
                Usage.ClearCopilotAlertStates();
            }
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
        }
        catch (Exception error)
        {
            if (generation == copilotRefreshGeneration)
            {
                Logs.Append(AppLogLevel.Error, "refresh", error.Message);
                if (HasCopilotToken())
                {
                    CopilotSignInError = error.Message;
                    var now = DateTimeOffset.UtcNow;
                    Snapshots[ProviderId.Copilot] = new ProviderSnapshot(
                        ProviderId.Copilot,
                        ProviderAuthState.Configured,
                        ProviderFetchState.Failed,
                        now,
                        [new UsageMetric(UsageMetricKind.CopilotMonthly, null, null, null, MetricUnit.Credits, null, now, null)],
                        error.Message,
                        "Shared Rust core");
                    Usage.SaveSnapshots(Snapshots);
                    OnChanged();
                }
            }
        }
        finally
        {
            var hostChanged = generation != copilotRefreshGeneration;
            IsRefreshing = false;
            refreshLock.Release();
            OnChanged();
            if (hostChanged && !lifetime.IsCancellationRequested)
            {
                _ = RefreshAsync(lifetime.Token);
            }
        }
    }

    public async Task ReconnectClaudeAsync()
    {
        if (IsReconnectingClaude)
        {
            return;
        }

        using var signIn = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        claudeSignIn = signIn;
        ClaudeReconnectPhase = Domain.ClaudeReconnectPhase.SigningIn;
        ClaudeSignInError = null;
        OnChanged();
        try
        {
            var credentials = await Core.SignInClaudeAsync(Localizer.Text("claudeSignInCallbackMessage"), signIn.Token);
            signIn.Token.ThrowIfCancellationRequested();
            var snapshot = await RefreshClaudeUsageAsync(credentials, signIn.Token);

            Logs.Append(AppLogLevel.Info, "claude", $"Recovery verification: {snapshot.FetchState}, auth={snapshot.AuthState}.");
            if (snapshot.RequiresClaudeSignIn)
            {
                ClaudeSignInError = "claudeSignInFailed";
            }
        }
        catch (OperationCanceledException) when (signIn.IsCancellationRequested)
        {
        }
        catch (OperationCanceledException)
        {
            ClaudeSignInError = "claudeReconnectTimedOut";
        }
        catch (TimeoutException)
        {
            ClaudeSignInError = "claudeReconnectTimedOut";
        }
        catch (Exception)
        {
            ClaudeSignInError = "claudeSignInFailed";
        }
        finally
        {
            ClaudeReconnectPhase = null;
            claudeSignIn = null;
            OnChanged();
        }
    }

    private async Task<ProviderSnapshot> RefreshClaudeUsageAsync(string credentials, CancellationToken cancellationToken)
    {
        await refreshLock.WaitAsync(cancellationToken);
        IsRefreshing = true;
        OnChanged();
        try
        {
            ClaudeSession.Save(credentials);
            var snapshot = await RefreshClaudeSessionAsync(credentials, cancellationToken);
            Snapshots[ProviderId.Claude] = snapshot;
            Usage.SaveSnapshots(Snapshots);

            return snapshot;
        }
        finally
        {
            IsRefreshing = false;
            refreshLock.Release();
            OnChanged();
        }
    }

    public void CancelClaudeSignIn() => claudeSignIn?.Cancel();

    private async Task<ProviderSnapshot> RefreshClaudeSessionAsync(string credentials, CancellationToken cancellationToken)
    {
        var result = await Core.RefreshClaudeSessionAsync(credentials, cancellationToken);
        try
        {
            ClaudeSession.Save(result.CredentialsJson);
        }
        catch
        {
            Logs.Append(AppLogLevel.Warning, "claude", "Claude session could not be saved to Credential Manager; retaining it in memory and retrying the save on the next refresh.");
        }

        return result.Snapshot;
    }

    public async Task SignInToCopilotAsync(string requestedHost, bool requireEnterprise = false)
    {
        if (CopilotPhase != CopilotSignInPhase.Idle) return;
        if (!CopilotHostAddress.TryParse(requestedHost, out var host, out var isGitHub))
        {
            CopilotSignInError = "copilotHostInvalid";
            OnChanged();
            return;
        }
        if (requireEnterprise && isGitHub)
        {
            CopilotSignInError = "copilotGheHostInvalid";
            OnChanged();
            return;
        }

        var previousHost = Settings.CopilotHost;
        var didSwitchHost = !string.Equals(previousHost, host, StringComparison.Ordinal);
        SelectCopilotHost(host);
        var signInGeneration = copilotRefreshGeneration;
        var signInRefreshGeneration = signInGeneration;
        if (didSwitchHost && HasCopilotToken())
        {
            CopilotSignInError = null;
            var refreshGeneration = copilotRefreshGeneration;
            SetCopilotPhase(CopilotSignInPhase.Refreshing, host, refreshGeneration);
            try
            {
                await RefreshAsync(lifetime.Token, waitForExisting: true);
            }
            finally
            {
                CompleteCopilotRefreshPhase(host, refreshGeneration);
            }
            return;
        }

        copilotSignInAttemptGeneration++;
        var signInAttemptGeneration = copilotSignInAttemptGeneration;
        copilotSignIn?.Cancel();
        copilotSignIn?.Dispose();
        var signIn = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        copilotSignIn = signIn;
        var cancellationToken = signIn.Token;
        CopilotSignInError = null;
        SetCopilotPhase(CopilotSignInPhase.Authenticating);
        try
        {
            var code = await Core.RequestCopilotDeviceCodeAsync(host, cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            if (!CopilotSignInIsCurrent(host, signInGeneration, signInAttemptGeneration, signIn)) return;
            if (!CopilotHostAddress.IsSafeVerificationUri(host, code.VerificationUri))
            {
                throw new InvalidOperationException("GitHub sign-in returned an unsafe verification URL.");
            }
            if (code.ExpiresIn == 0)
            {
                throw new InvalidOperationException("GitHub sign-in returned an expired device code.");
            }
            PendingCopilotDeviceCode = code with { VerificationUri = $"https://{host}/login/device" };
            OnChanged();
            OpenUrl(PendingCopilotDeviceCode.VerificationUri);
            var expiresAt = DateTimeOffset.UtcNow.AddSeconds(Math.Min(code.ExpiresIn, 3_600UL));
            var delay = Math.Clamp(code.Interval, 1UL, 60UL);
            while (DateTimeOffset.UtcNow < expiresAt)
            {
                await Task.Delay(TimeSpan.FromSeconds(delay), cancellationToken);
                var result = await Core.PollCopilotTokenAsync(host, code.DeviceCode, delay, cancellationToken);
                cancellationToken.ThrowIfCancellationRequested();
                if (!CopilotSignInIsCurrent(host, signInGeneration, signInAttemptGeneration, signIn)) return;
                if (string.Equals(result.Status, "complete", StringComparison.OrdinalIgnoreCase) && result.AccessToken is not null)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    Credentials.Save(CopilotHostAddress.TokenAccount(host), result.AccessToken);
                    copilotRefreshGeneration++;
                    signInRefreshGeneration = copilotRefreshGeneration;
                    CopilotSignInError = null;
                    InvalidateCopilotState();
                    PendingCopilotDeviceCode = null;
                    if (ReferenceEquals(copilotSignIn, signIn))
                    {
                        copilotSignIn = null;
                        signIn.Dispose();
                    }
                    var refreshGeneration = copilotRefreshGeneration;
                    SetCopilotPhase(CopilotSignInPhase.Refreshing, host, refreshGeneration);
                    try
                    {
                        await RefreshAsync(lifetime.Token, waitForExisting: true);
                    }
                    finally
                    {
                        CompleteCopilotRefreshPhase(host, refreshGeneration);
                    }
                    return;
                }
                if (string.Equals(result.Status, "expired", StringComparison.OrdinalIgnoreCase))
                {
                    throw new InvalidOperationException("GitHub sign-in expired before it was completed.");
                }
                delay = Math.Clamp(result.RetryAfterSeconds ?? delay, 1UL, 60UL);
            }
            throw new InvalidOperationException("GitHub sign-in expired before it was completed.");
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
        }
        catch (Exception error)
        {
            if (OwnsCopilotSignInAttempt(host, signInAttemptGeneration))
            {
                CopilotSignInError = error.Message;
                Logs.Append(AppLogLevel.Error, "copilot", error.Message);
                if (CopilotPhase == CopilotSignInPhase.Refreshing)
                {
                    CompleteCopilotRefreshPhase(host, signInRefreshGeneration);
                }
            }
        }
        finally
        {
            if (ReferenceEquals(copilotSignIn, signIn))
            {
                PendingCopilotDeviceCode = null;
                copilotSignIn = null;
                signIn.Dispose();
                if (CopilotPhase == CopilotSignInPhase.Authenticating)
                {
                    SetCopilotPhase(CopilotSignInPhase.Idle);
                }
                else
                {
                    OnChanged();
                }
            }
            if (didSwitchHost
                && signInGeneration == copilotRefreshGeneration
                && string.Equals(Settings.CopilotHost, host, StringComparison.Ordinal))
            {
                SelectCopilotHost(previousHost);
                _ = RefreshAsync(lifetime.Token);
            }
        }
    }

    public void CancelCopilotSignIn()
    {
        if (CopilotPhase == CopilotSignInPhase.Authenticating)
        {
            copilotSignInAttemptGeneration++;
            copilotSignIn?.Cancel();
        }
    }

    private void SetCopilotPhase(CopilotSignInPhase phase, string? host = null, long generation = 0)
    {
        CopilotPhase = phase;
        copilotPhaseHost = phase == CopilotSignInPhase.Refreshing ? host : null;
        copilotPhaseGeneration = phase == CopilotSignInPhase.Refreshing ? generation : 0;
        OnChanged();
    }

    private void CompleteCopilotRefreshPhase(string host, long generation)
    {
        if (CopilotPhase == CopilotSignInPhase.Refreshing
            && copilotPhaseGeneration == generation
            && copilotPhaseHost == host
            && generation == copilotRefreshGeneration
            && string.Equals(Settings.CopilotHost, host, StringComparison.Ordinal))
        {
            SetCopilotPhase(CopilotSignInPhase.Idle);
        }
    }

    private bool OwnsCopilotSignInAttempt(string host, long attemptGeneration) =>
        attemptGeneration == copilotSignInAttemptGeneration
        && string.Equals(Settings.CopilotHost, host, StringComparison.Ordinal);

    private bool CopilotSignInIsCurrent(
        string host,
        long generation,
        long attemptGeneration,
        CancellationTokenSource signIn) =>
        !signIn.IsCancellationRequested
        && ReferenceEquals(copilotSignIn, signIn)
        && generation == copilotRefreshGeneration
        && OwnsCopilotSignInAttempt(host, attemptGeneration);

    public async Task SignOutFromCopilotAsync()
    {
        copilotSignIn?.Cancel();
        CopilotSignInError = null;
        PendingCopilotDeviceCode = null;
        copilotRefreshGeneration++;
        copilotSignInAttemptGeneration++;
        SetCopilotPhase(CopilotSignInPhase.Idle);
        Credentials.Delete(CopilotHostAddress.TokenAccount(Settings.CopilotHost));
        InvalidateCopilotState();
        await RefreshAsync(lifetime.Token);
    }

    public bool HasCopilotToken()
    {
        try
        {
            return !string.IsNullOrWhiteSpace(Credentials.Load(CopilotHostAddress.TokenAccount(Settings.CopilotHost)));
        }
        catch
        {
            return false;
        }
    }

    private void SelectCopilotHost(string host)
    {
        if (string.Equals(Settings.CopilotHost, host, StringComparison.Ordinal)) return;
        copilotRefreshGeneration++;
        copilotSignInAttemptGeneration++;
        copilotSignIn?.Cancel();
        SetCopilotPhase(CopilotSignInPhase.Idle);
        InvalidateCopilotState();
        Settings.SetCopilotHost(host);
        Logs.Append(AppLogLevel.Info, "copilot", $"Active Copilot host changed to {host}; previous usage data was invalidated.");
    }

    private void InvalidateCopilotState()
    {
        var now = DateTimeOffset.UtcNow;
        Snapshots[ProviderId.Copilot] = new ProviderSnapshot(
            ProviderId.Copilot,
            ProviderAuthState.SignedOut,
            ProviderFetchState.MissingAuth,
            null,
            [new UsageMetric(UsageMetricKind.CopilotMonthly, null, null, null, MetricUnit.Credits, null, now, null)],
            null,
            null);
        Usage.ClearCopilotAlertStates();
        Usage.SaveSnapshots(Snapshots);
        OnChanged();
    }

    public void OpenProviderSettings(ProviderId provider) => OpenUrl(provider switch
    {
        ProviderId.Codex => "https://chatgpt.com/codex/cloud/settings/usage",
        ProviderId.Claude => "https://claude.ai/settings/usage",
        ProviderId.Copilot => CopilotHostAddress.SettingsUrl(Settings.CopilotHost),
        _ => "https://github.com/wojtekmaj/ai-usage",
    });

    public void Dispose()
    {
        Settings.Changed -= SettingsChanged;
        Updates.Changed -= UpdatesChanged;
        lifetime.Cancel();
        copilotSignInAttemptGeneration++;
        claudeSignIn?.Cancel();
        refreshLoopCancellation?.Cancel();
        refreshLoopCancellation?.Dispose();
        copilotSignIn?.Cancel();
        copilotSignIn?.Dispose();
        Updates.Dispose();
        Notifications.Dispose();
        refreshLock.Dispose();
        lifetime.Dispose();
    }

    private void SettingsChanged(object? sender, EventArgs args)
    {
        Localizer.SetLanguage(Settings.Preferences.Language);
        RestartRefreshLoop();
        OnChanged();
    }

    private void UpdatesChanged(object? sender, EventArgs args) => OnChanged();

    private void RestartRefreshLoop()
    {
        refreshLoopCancellation?.Cancel();
        refreshLoopCancellation?.Dispose();
        refreshLoopCancellation = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        refreshLoop = RunRefreshLoopAsync(refreshLoopCancellation.Token);
    }

    private async Task RunRefreshLoopAsync(CancellationToken cancellationToken)
    {
        var interval = TimeSpan.FromMinutes(Settings.Preferences.RefreshIntervalMinutes);
        using var timer = new PeriodicTimer(interval);
        try
        {
            while (await timer.WaitForNextTickAsync(cancellationToken))
            {
                await RefreshAsync(cancellationToken);
            }
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
        }
    }

    public void OpenUrl(string url)
    {
        Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
    }

    private void OnChanged() => Changed?.Invoke(this, EventArgs.Empty);
}
