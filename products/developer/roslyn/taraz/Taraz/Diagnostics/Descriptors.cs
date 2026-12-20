using System.Collections.Immutable;
using System.Reflection;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal static partial class Descriptors {
    internal const string Fixable = nameof(Fixable);

    internal const string Replacement = "Write `{1}` in place of `{0}`";

    internal static ImmutableArray<string> FixableIds
        => field.IsDefault ? field = [
            .. typeof(Descriptors).GetFields().Select(static info => info.GetValue(null)).OfType<DiagnosticDescriptor>()
                .Where(static rule => rule.CustomTags.Contains(Fixable, StringComparer.Ordinal)).Select(static rule => rule.Id),
        ] : field;

    private static string Help
        => field ??= typeof(Descriptors).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>()
            .Single(static attribute => string.Equals(attribute.Key, nameof(Help), StringComparison.Ordinal)).Value;

    private static DiagnosticDescriptor Create(
        string id, string category, string title, string messageFormat, string description, string[]? tags = null, [CallerMemberName] string rule = "")
        => new(id, title, messageFormat, category, DiagnosticSeverity.Error, isEnabledByDefault: true, description, Help + rule + ".md", tags ?? []);
}
