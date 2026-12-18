using System.Reflection;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal static class RulePages {
    internal const string Fixed = "CodeFix";

    internal const string Replacement = "Write `{1}` in place of `{0}`";

    private static readonly string s_help = typeof(RulePages).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>()
        .Single(static data => string.Equals(data.Key, "Help", StringComparison.Ordinal)).Value;

    internal static DiagnosticDescriptor Rule(
        string id, string category, string title, string messageFormat, string description, string[]? tags = null, [CallerMemberName] string rule = "")
        => new(id, title, messageFormat, category, DiagnosticSeverity.Error, isEnabledByDefault: true, description,
            s_help + char.ToUpperInvariant(rule[2]).ToString() + rule[3..] + ".md", tags ?? []);
}
