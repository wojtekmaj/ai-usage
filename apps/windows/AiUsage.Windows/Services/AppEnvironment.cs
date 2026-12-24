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
        var identityIsKnown = CopilotSnapshotIdentity.TryLoad(Credentials, Settings.CopilotHost, out var copilotIdentity);
        CopilotCredentialUnavailable = !identityIsKnown;
        if (CopilotCredentialUnavailable)
        {
            CopilotSignInError = Localizer.Text("copilotCredentialUnavailable");
        }
        Snapshots = Usage.LoadSnapshotsForCopilotIdentity(copilotIdentity, identityIsKnown).ToDictionary();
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

    public bool CopilotCredentialUnavailable { get; private set; }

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
        var signInAttemptGeneration = copilotSignInAttemptGeneration;
        var candidateSignInAtRefreshStart = CopilotPhase == CopilotSignInPhase.Authenticating;
        var copilotHost = Settings.CopilotHost;
        var credentialReadFailed = false;
        string? token = null;
        OnChanged();
        try
        {
            var previous = Snapshots.ToDictionary();
            try
            {
                token = Credentials.Load(CopilotHostAddress.TokenAccount(copilotHost));
            }
            catch
            {
                credentialReadFailed = true;
                throw;
            }
            CopilotCredentialUnavailable = false;
            if (CopilotSignInError == Localizer.Text("copilotCredentialUnavailable"))
            {
                CopilotSignInError = null;
            }
            if (!previous.ContainsKey(ProviderId.Copilot))
            {
                var identity = CopilotSnapshotIdentity.Create(copilotHost, token);
                var persisted = Usage.LoadSnapshotsForCopilotIdentity(identity, identityIsKnown: true);
                if (persisted.TryGetValue(ProviderId.Copilot, out var restoredCopilotSnapshot))
                {
                    previous[ProviderId.Copilot] = restoredCopilotSnapshot;
                    Snapshots[ProviderId.Copilot] = restoredCopilotSnapshot;
                    OnChanged();
                }
            }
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
            var candidateSignInOverlappedRefresh = candidateSignInAtRefreshStart
                || CopilotPhase == CopilotSignInPhase.Authenticating
                || copilotSignInAttemptGeneration != signInAttemptGeneration;
            var preserveCopilotSnapshot = candidateSignInOverlappedRefresh
                && updated.GetValueOrDefault(ProviderId.Copilot)?.FetchState != ProviderFetchState.Ok;
            if (preserveCopilotSnapshot)
            {
                if (previous.TryGetValue(ProviderId.Copilot, out var previousCopilot))
                {
                    updated[ProviderId.Copilot] = previousCopilot;
                }
                else
                {
                    updated.Remove(ProviderId.Copilot);
                }
            }

            Snapshots = updated;
            var snapshotPersistenceSucceeded = true;
            try
            {
                Usage.SaveSnapshots(Snapshots, CopilotSnapshotIdentity.Create(copilotHost, token));
            }
            catch (Exception persistenceError)
            {
                snapshotPersistenceSucceeded = false;
                Logs.Append(AppLogLevel.Error, "usage", $"Usage snapshots could not be saved: {persistenceError.Message}");
            }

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
            var notificationSnapshots = preserveCopilotSnapshot || !snapshotPersistenceSucceeded
                ? Snapshots.Where(item => item.Key != ProviderId.Copilot).ToDictionary(item => item.Key, item => item.Value)
                : Snapshots;
            await Notifications.ProcessRefreshAsync(
                previous,
                notificationSnapshots,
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
                var preserveCopilotSnapshot = candidateSignInAtRefreshStart
                    || CopilotPhase == CopilotSignInPhase.Authenticating
                    || copilotSignInAttemptGeneration != signInAttemptGeneration;
                if (credentialReadFailed)
                {
                    CopilotCredentialUnavailable = true;
                    CopilotSignInError = Localizer.Text("copilotCredentialUnavailable");
                    try
                    {
                        Usage.SaveSnapshots(Snapshots, copilotIdentity: null, identityIsKnown: false);
                    }
                    catch (Exception persistenceError)
                    {
                        Logs.Append(AppLogLevel.Error, "usage", $"Previously verified Copilot snapshot could not be preserved: {persistenceError.Message}");
                    }
                    OnChanged();
                }
                else if (!preserveCopilotSnapshot && !string.IsNullOrWhiteSpace(token))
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
                    try
                    {
                        SaveSnapshotsPreservingCopilotIdentity();
                    }
                    catch (Exception persistenceError)
                    {
                        Logs.Append(AppLogLevel.Error, "usage", $"Failed Copilot snapshot could not be saved: {persistenceError.Message}");
                    }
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
            SaveSnapshotsPreservingCopilotIdentity();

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

        var activeHostAtStart = Settings.CopilotHost;
        var activeRefreshGeneration = copilotRefreshGeneration;
        copilotSignInAttemptGeneration++;
        var signInAttemptGeneration = copilotSignInAttemptGeneration;
        copilotSignIn?.Cancel();
        copilotSignIn?.Dispose();
        var signIn = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        copilotSignIn = signIn;
        var cancellationToken = signIn.Token;
        CopilotSignInError = null;
        SetCopilotPhase(CopilotSignInPhase.Authenticating);
        long? committedRefreshGeneration = null;
        try
        {
            var code = await Core.RequestCopilotDeviceCodeAsync(host, cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            if (!CopilotSignInIsCurrent(activeHostAtStart, activeRefreshGeneration, signInAttemptGeneration, signIn)) return;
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
                if (!CopilotSignInIsCurrent(activeHostAtStart, activeRefreshGeneration, signInAttemptGeneration, signIn)) return;
                if (string.Equals(result.Status, "complete", StringComparison.OrdinalIgnoreCase))
                {
                    var accessToken = result.AccessToken?.Trim();
                    if (string.IsNullOrEmpty(accessToken))
                    {
                        throw new InvalidOperationException("GitHub sign-in completed without an access token.");
                    }
                    cancellationToken.ThrowIfCancellationRequested();
                    committedRefreshGeneration = CommitCopilotAccount(
                        host,
                        accessToken,
                        activeHostAtStart,
                        activeRefreshGeneration,
                        signInAttemptGeneration);
                    CopilotSignInError = null;
                    PendingCopilotDeviceCode = null;
                    if (ReferenceEquals(copilotSignIn, signIn))
                    {
                        copilotSignIn = null;
                        signIn.Dispose();
                    }
                    SetCopilotPhase(CopilotSignInPhase.Refreshing, host, committedRefreshGeneration.Value);
                    try
                    {
                        await RefreshAsync(lifetime.Token, waitForExisting: true);
                    }
                    finally
                    {
                        CompleteCopilotRefreshPhase(host, committedRefreshGeneration.Value);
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
            var activeAccountStillMatches = committedRefreshGeneration is long committedGeneration
                ? copilotRefreshGeneration == committedGeneration
                    && string.Equals(Settings.CopilotHost, host, StringComparison.Ordinal)
                    && HasCopilotTokenFor(host)
                : copilotRefreshGeneration == activeRefreshGeneration
                    && string.Equals(Settings.CopilotHost, activeHostAtStart, StringComparison.Ordinal);
            if (OwnsCopilotSignInAttempt(signInAttemptGeneration))
            {
                if (error is CopilotAccountCommitRollbackError)
                {
                    CopilotSignInError = Localizer.Text("copilotAccountRollbackFailed");
                    Logs.Append(AppLogLevel.Error, "copilot", CopilotSignInError);
                    OnChanged();
                }
                else if (activeAccountStillMatches)
                {
                    CopilotSignInError = error.Message;
                    Logs.Append(AppLogLevel.Error, "copilot", error.Message);
                    if (committedRefreshGeneration is long generation)
                    {
                        CompleteCopilotRefreshPhase(host, generation);
                    }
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

    private bool OwnsCopilotSignInAttempt(long attemptGeneration) =>
        attemptGeneration == copilotSignInAttemptGeneration;

    private bool CopilotSignInIsCurrent(
        string activeHostAtStart,
        long activeRefreshGeneration,
        long attemptGeneration,
        CancellationTokenSource signIn) =>
        !signIn.IsCancellationRequested
        && ReferenceEquals(copilotSignIn, signIn)
        && activeRefreshGeneration == copilotRefreshGeneration
        && string.Equals(Settings.CopilotHost, activeHostAtStart, StringComparison.Ordinal)
        && OwnsCopilotSignInAttempt(attemptGeneration);

    private sealed class CopilotAccountCommitRollbackError : Exception
    {
        public CopilotAccountCommitRollbackError()
            : base("Copilot account activation rollback failed. The active host or credential may have changed; verify the active account before relying on usage data.")
        {
        }
    }

    private long CommitCopilotAccount(
        string host,
        string token,
        string activeHostAtStart,
        long activeRefreshGeneration,
        long signInAttemptGeneration)
    {
        if (activeRefreshGeneration != copilotRefreshGeneration
            || !string.Equals(Settings.CopilotHost, activeHostAtStart, StringComparison.Ordinal)
            || !OwnsCopilotSignInAttempt(signInAttemptGeneration))
        {
            throw new OperationCanceledException();
        }

        var account = CopilotHostAddress.TokenAccount(host);
        var previousTargetToken = Credentials.Load(account);
        var previousSnapshots = Snapshots.ToDictionary();
        try
        {
            Credentials.Save(account, token.Trim());
            Settings.SetCopilotHost(host, notify: false);
            var committedSnapshots = previousSnapshots.ToDictionary();
            committedSnapshots[ProviderId.Copilot] = EmptyCopilotSnapshot(host);
            Usage.CommitCopilotAccountChange(
                committedSnapshots,
                CopilotSnapshotIdentity.Create(host, token)
            );
            Snapshots = committedSnapshots;
        }
        catch
        {
            var rollbackFailed = false;
            try
            {
                Settings.SetCopilotHost(activeHostAtStart, notify: false);
            }
            catch
            {
                rollbackFailed = true;
            }
            if (!rollbackFailed)
            {
                try
                {
                    RestoreCopilotCredential(account, previousTargetToken);
                }
                catch
                {
                    rollbackFailed = true;
                }
            }
            if (rollbackFailed)
            {
                FailClosedCopilotState();
                throw new CopilotAccountCommitRollbackError();
            }
            throw;
        }

        copilotRefreshGeneration++;
        CopilotSignInError = null;
        Settings.NotifyChanged();
        OnChanged();
        Logs.Append(AppLogLevel.Info, "copilot", $"Copilot token saved for {host}; previous usage data was invalidated.");
        return copilotRefreshGeneration;
    }

    private static ProviderSnapshot EmptyCopilotSnapshot(string host)
    {
        var now = DateTimeOffset.UtcNow;
        return new ProviderSnapshot(
            ProviderId.Copilot,
            ProviderAuthState.Configured,
            ProviderFetchState.MissingAuth,
            null,
            [new UsageMetric(UsageMetricKind.CopilotMonthly, null, null, null, MetricUnit.Credits, null, now, null)],
            null,
            host);
    }

    private void FailClosedCopilotState(string? statusMessage = null)
    {
        copilotRefreshGeneration++;
        var host = Settings.CopilotHost;
        var now = DateTimeOffset.UtcNow;
        var message = statusMessage ?? Localizer.Text("copilotAccountRollbackFailed");
        Snapshots[ProviderId.Copilot] = new ProviderSnapshot(
            ProviderId.Copilot,
            HasCopilotTokenFor(host) ? ProviderAuthState.Configured : ProviderAuthState.SignedOut,
            ProviderFetchState.Failed,
            now,
            [new UsageMetric(UsageMetricKind.CopilotMonthly, null, null, null, MetricUnit.Credits, null, now, null)],
            message,
            host);
        try
        {
            Usage.ClearCopilotAlertStates();
            SaveSnapshotsPreservingCopilotIdentity();
        }
        catch
        {
        }
        OnChanged();
    }

    private void RestoreCopilotCredential(string account, string? token)
    {
        if (token is null)
        {
            Credentials.Delete(account);
        }
        else
        {
            Credentials.Save(account, token);
        }
    }

    private bool HasCopilotTokenFor(string host)
    {
        try
        {
            return !string.IsNullOrWhiteSpace(Credentials.Load(CopilotHostAddress.TokenAccount(host)));
        }
        catch
        {
            return false;
        }
    }

    public async Task SignOutFromCopilotAsync()
    {
        copilotSignIn?.Cancel();
        CopilotSignInError = null;
        PendingCopilotDeviceCode = null;
        copilotRefreshGeneration++;
        copilotSignInAttemptGeneration++;
        SetCopilotPhase(CopilotSignInPhase.Idle);
        try
        {
            Credentials.Delete(CopilotHostAddress.TokenAccount(Settings.CopilotHost));
            CopilotCredentialUnavailable = false;
        }
        catch (Exception error)
        {
            CopilotSignInError = Localizer.Text("copilotSignOutFailed");
            FailClosedCopilotState(CopilotSignInError);
            Logs.Append(AppLogLevel.Error, "copilot", $"Sign-out could not be confirmed: {error.Message}");
            OnChanged();
            return;
        }

        try
        {
            InvalidateCopilotState();
        }
        catch (Exception error)
        {
            CopilotSignInError = Localizer.Text("copilotSignOutStateSaveFailed");
            FailClosedCopilotState(CopilotSignInError);
            Logs.Append(AppLogLevel.Error, "copilot", $"Sign-out succeeded, but usage state persistence failed: {error.Message}");
            OnChanged();
        }
        await RefreshAsync(lifetime.Token);
    }

    public bool? HasCopilotToken()
    {
        try
        {
            return !string.IsNullOrWhiteSpace(Credentials.Load(CopilotHostAddress.TokenAccount(Settings.CopilotHost)));
        }
        catch
        {
            return null;
        }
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
        SaveSnapshotsPreservingCopilotIdentity();
        OnChanged();
    }

    private void SaveSnapshotsPreservingCopilotIdentity()
    {
        var identityIsKnown = CopilotSnapshotIdentity.TryLoad(Credentials, Settings.CopilotHost, out var identity);
        Usage.SaveSnapshots(Snapshots, identity, identityIsKnown);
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
                try
                {
                    await RefreshAsync(cancellationToken);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    return;
                }
                catch (Exception error)
                {
                    Logs.Append(AppLogLevel.Error, "refresh", $"Refresh loop recovered from an unexpected error: {error.Message}");
                }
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
