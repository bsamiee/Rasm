using System.Reflection;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal static class RulePages {
    /// <summary>Tags a rule whose findings a code fix rewrites.</summary>
    internal const string Fixed = "CodeFix";

    private static readonly string? s_help = typeof(RulePages).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>().Single(static data => data.Key is "Help").Value;

    internal static DiagnosticDescriptor Rule(string id, string category, string title, string message, string description, string[]? tags = null, [CallerMemberName] string rule = "")
        => new(id, title, message, category, DiagnosticSeverity.Error, isEnabledByDefault: true, description, s_help + char.ToUpperInvariant(rule[2]).ToString() + rule[3..] + ".md", tags ?? []);

    internal static DiagnosticDescriptor Template(string id, string reason, string file, int line)
        => new(id, reason.TrimEnd('.'), "Write `{1}` in place of `{0}`", $"Code.{Path.GetFileNameWithoutExtension(file)}", DiagnosticSeverity.Error, isEnabledByDefault: true, reason, FormattableString.Invariant($"{s_help}../Templates/{file}#L{line}"), Fixed);
}
