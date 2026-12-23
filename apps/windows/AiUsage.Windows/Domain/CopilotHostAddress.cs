namespace AiUsage.Windows.Domain;

internal static class CopilotHostAddress
{
    public static bool TryParse(string? input, out string host, out bool isGitHub)
    {
        host = string.Empty;
        isGitHub = false;
        if (string.IsNullOrWhiteSpace(input)) return false;
        var value = input.Trim();
        if (value.IndexOfAny(['?', '#', '@']) >= 0) return false;
        var candidate = value.Contains("://", StringComparison.Ordinal) ? value : $"https://{value}";
        if (!Uri.TryCreate(candidate, UriKind.Absolute, out var uri)
            || !string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
            || !string.IsNullOrEmpty(uri.UserInfo)
            || !uri.IsDefaultPort
            || (uri.AbsolutePath != "/" && uri.AbsolutePath != string.Empty)
            || !string.IsNullOrEmpty(uri.Query)
            || !string.IsNullOrEmpty(uri.Fragment))
        {
            return false;
        }

        var authority = candidate[(candidate.IndexOf("://", StringComparison.Ordinal) + 3)..]
            .Split('/', 2)[0];
        if (authority.Contains(':') || !authority.All(char.IsAscii)) return false;
        var normalized = uri.IdnHost.ToLowerInvariant();
        if (normalized == "github.com")
        {
            host = normalized;
            isGitHub = true;
            return true;
        }

        const string suffix = ".ghe.com";
        if (!normalized.EndsWith(suffix, StringComparison.Ordinal)) return false;
        var tenant = normalized[..^suffix.Length];
        if (tenant is "api" or "auth"
            || tenant.Length is 0 or > 63
            || !char.IsAsciiLetterOrDigit(tenant[0])
            || !char.IsAsciiLetterOrDigit(tenant[^1])
            || tenant.Any(character => !char.IsAsciiLetterOrDigit(character) && character != '-'))
        {
            return false;
        }

        host = normalized;
        return true;
    }

    public static string TokenAccount(string host) => host == "github.com"
        ? "copilot.github-oauth-token"
        : $"copilot.{host}.oauth-token";

    public static string SettingsUrl(string host) => $"https://{host}/settings/copilot/features";

    public static bool IsSafeVerificationUri(string host, string value)
    {
        if (!Uri.TryCreate(value, UriKind.Absolute, out var uri)) return false;
        var schemeSeparator = value.IndexOf("://", StringComparison.Ordinal);
        if (schemeSeparator < 0) return false;
        var authority = value[(schemeSeparator + 3)..].Split('/', 2)[0];
        return !authority.Contains(':')
            && string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
            && uri.UserInfo.Length == 0
            && uri.IsDefaultPort
            && uri.AbsolutePath == "/login/device"
            && uri.Query.Length == 0
            && uri.Fragment.Length == 0
            && string.Equals(uri.Host, host, StringComparison.OrdinalIgnoreCase)
            && value.IndexOfAny(['?', '#', '@']) < 0;
    }
}
