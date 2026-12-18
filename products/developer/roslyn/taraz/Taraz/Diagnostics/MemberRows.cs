using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class CompilationStart {
    private static readonly ConditionalWeakTable<SourceText, ImmutableArray<string>[]> s_rows = new();

    private ImmutableHashSet<ISymbol>? _defined;

    internal ImmutableArray<ISymbol> Configured(string key)
        => Options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue(key, out string? stated)
            ? Members([.. stated.Split(['|'], StringSplitOptions.RemoveEmptyEntries).Select(static id => id.Trim())])
            : [];

    internal ImmutableArray<ISymbol> Releases {
        get {
            if (field.IsDefault)
                ImmutableInterlocked.InterlockedInitialize(ref field, Configured("taraz.release_members"));
            return field;
        }
    }

    internal IEnumerable<ImmutableArray<string>> Listed(string prefix, CancellationToken token)
        => from file in Options.AdditionalFiles
           let name = Path.GetFileName(file.Path)
           where name.StartsWith(prefix + ".", StringComparison.OrdinalIgnoreCase) && name.EndsWith(".txt", StringComparison.OrdinalIgnoreCase)
           let text = file.GetText(token)
           where text is not null
           from row in s_rows.GetValue(text, Rows)
           select row;

    private static ImmutableArray<string>[] Rows(SourceText text)
        => [
            .. from line in text.Lines
               let row = line.ToString().Trim()
               where row.Length > 0 && !row.StartsWith("//", StringComparison.Ordinal)
               select row.Split(';').Select(static field => field.Trim()).ToImmutableArray(),
        ];

    internal bool Defined(IMethodSymbol method, CancellationToken token)
        => LazyInitializer.EnsureInitialized(ref _defined, () => Members([.. Listed("DefinedOutputs", token).Select(static row => row[0])])
            .ToImmutableHashSet(DeclarationComparer.s_shared)) is { IsEmpty: false } methods && OverriddenOrImplementedMembers(method).Any(methods.Contains);
}
