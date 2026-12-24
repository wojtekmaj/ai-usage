using System.Text.Json;
using AiUsage.Windows.Domain;

namespace AiUsage.Windows.Services;

internal sealed class UsageStore
{
    private PersistedUsage state;

    public UsageStore()
    {
        state = Load();
    }

    public IReadOnlyDictionary<ProviderId, ProviderSnapshot> Snapshots => state.Snapshots;

    public IReadOnlyDictionary<string, UsageAlertState> AlertStates => state.AlertStates;

    public IReadOnlySet<string> ResetMarkers => state.ResetMarkers;

    public IReadOnlyDictionary<ProviderId, ProviderSnapshot> LoadSnapshotsForCopilotIdentity(
        string? identity,
        bool identityIsKnown)
    {
        var snapshots = state.Snapshots.ToDictionary();
        if (!identityIsKnown)
        {
            snapshots.Remove(ProviderId.Copilot);
            return snapshots;
        }
        if (!string.IsNullOrEmpty(identity)
            && string.Equals(state.CopilotSnapshotIdentity, identity, StringComparison.Ordinal))
        {
            return snapshots;
        }

        snapshots.Remove(ProviderId.Copilot);
        state.Snapshots = snapshots;
        state.CopilotSnapshotIdentity = identity;
        state.AlertStates = state.AlertStates
            .Where(item => !item.Key.StartsWith("CopilotMonthly-", StringComparison.Ordinal))
            .ToDictionary(item => item.Key, item => item.Value);
        try
        {
            SaveAtomically();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
        }
        return snapshots;
    }

    public void SaveSnapshots(
        IReadOnlyDictionary<ProviderId, ProviderSnapshot> snapshots,
        string? copilotIdentity,
        bool identityIsKnown = true)
    {
        var snapshotsToSave = snapshots.ToDictionary();
        var identityToSave = copilotIdentity;
        if (!identityIsKnown)
        {
            if (state.Snapshots.TryGetValue(ProviderId.Copilot, out var previousCopilotSnapshot))
            {
                snapshotsToSave[ProviderId.Copilot] = previousCopilotSnapshot;
            }
            else
            {
                snapshotsToSave.Remove(ProviderId.Copilot);
            }
            identityToSave = state.CopilotSnapshotIdentity;
        }
        var previousSnapshots = state.Snapshots;
        var previousIdentity = state.CopilotSnapshotIdentity;
        state.Snapshots = snapshotsToSave;
        state.CopilotSnapshotIdentity = identityToSave;
        try
        {
            SaveAtomically();
        }
        catch
        {
            state.Snapshots = previousSnapshots;
            state.CopilotSnapshotIdentity = previousIdentity;
            throw;
        }
    }

    public void SaveAlertStates(IReadOnlyDictionary<string, UsageAlertState> alertStates)
    {
        state.AlertStates = alertStates.ToDictionary();
        Save();
    }

    public void ClearCopilotAlertStates()
    {
        state.AlertStates = state.AlertStates
            .Where(item => !item.Key.StartsWith("CopilotMonthly-", StringComparison.Ordinal))
            .ToDictionary(item => item.Key, item => item.Value);
        Save();
    }

    public void CommitCopilotAccountChange(
        IReadOnlyDictionary<ProviderId, ProviderSnapshot> snapshots,
        string? copilotIdentity)
    {
        var previousSnapshots = state.Snapshots;
        var previousAlertStates = state.AlertStates;
        var previousCopilotIdentity = state.CopilotSnapshotIdentity;
        state.Snapshots = snapshots.ToDictionary();
        state.CopilotSnapshotIdentity = copilotIdentity;
        state.AlertStates = state.AlertStates
            .Where(item => !item.Key.StartsWith("CopilotMonthly-", StringComparison.Ordinal))
            .ToDictionary(item => item.Key, item => item.Value);
        try
        {
            SaveAtomically();
        }
        catch
        {
            state.Snapshots = previousSnapshots;
            state.AlertStates = previousAlertStates;
            state.CopilotSnapshotIdentity = previousCopilotIdentity;
            throw;
        }
    }

    public void AddResetMarker(string marker)
    {
        state.ResetMarkers.Add(marker);
        Save();
    }

    private static PersistedUsage Load()
    {
        try
        {
            if (File.Exists(AppPaths.UsageFile))
            {
                return JsonSerializer.Deserialize<PersistedUsage>(
                    File.ReadAllText(AppPaths.UsageFile),
                    JsonDefaults.TypeInfo<PersistedUsage>()) ?? new PersistedUsage();
            }
        }
        catch (Exception error) when (error is JsonException or IOException)
        {
        }
        return new PersistedUsage();
    }

    private void Save()
    {
        AppPaths.EnsureDataDirectory();
        File.WriteAllText(
            AppPaths.UsageFile,
            JsonSerializer.Serialize(state, JsonDefaults.TypeInfo<PersistedUsage>()));
    }

    private void SaveAtomically()
    {
        AppPaths.EnsureDataDirectory();
        var temporaryPath = $"{AppPaths.UsageFile}.{Guid.NewGuid():N}.tmp";
        try
        {
            File.WriteAllText(
                temporaryPath,
                JsonSerializer.Serialize(state, JsonDefaults.TypeInfo<PersistedUsage>()));
            File.Move(temporaryPath, AppPaths.UsageFile, overwrite: true);
        }
        finally
        {
            try
            {
                if (File.Exists(temporaryPath)) File.Delete(temporaryPath);
            }
            catch (IOException)
            {
            }
        }
    }
}
