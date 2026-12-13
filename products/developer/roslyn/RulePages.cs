using System.Reflection;
using System.Runtime.CompilerServices;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal static class RulePages {
    private static readonly string? s_help = typeof(RulePages).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>().Single(static data => data.Key is "Help").Value;

    internal static string Link([CallerMemberName] string rule = "") => s_help + char.ToUpperInvariant(rule[2]).ToString() + rule[3..] + ".md";
}
