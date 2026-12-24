using System.Security.Cryptography;
using System.Text;
using AiUsage.Windows.Domain;

namespace AiUsage.Windows.Services;

// This token-derived verifier is persisted locally only for equality checks; never display or log it.
// OAuth tokens have high entropy, but the digest still enables correlation and remains sensitive metadata.
// A vault-bound random session ID would remove that verifier but requires changing legacy credential serialization.
internal static class CopilotSnapshotIdentity
{
    public static string? Create(string host, string? token)
    {
        if (string.IsNullOrWhiteSpace(token)) return null;
        var normalizedToken = token.Trim();
        var fingerprint = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(normalizedToken))).ToLowerInvariant();
        return $"{host}:{fingerprint}";
    }

    public static bool TryLoad(CredentialStore credentials, string host, out string? identity)
    {
        try
        {
            identity = Create(host, credentials.Load(CopilotHostAddress.TokenAccount(host)));
            return true;
        }
        catch
        {
            identity = null;
            return false;
        }
    }
}
