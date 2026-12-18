using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal enum MemberRole {
    NewResource,
    OwnedOutput,
    ConditionalOwner,
    OptionalDisposal,
    FilledOutput,
    Cleanup,
    UiDispatch,
    ParallelLoop,
    ReceiverEdit,
    ScopedLifetime,
    ProcessLifetime,
    ImageEncoder,
    ImageDecoder,
    PngFormat,
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class CompilationStart {
    private static readonly ConditionalWeakTable<SourceText, ImmutableArray<string>[]> s_rows = new();

    internal ImmutableArray<ISymbol> Members(MemberRole role)
        => Members([
            .. Table(static host => (
                from row in host.Rows("MemberRoles")
                where (row is [_, var name] && Enum.IsDefined(typeof(MemberRole), name)) || !host._symbols.GetOrAdd(string.Join(";", row), static _ => []).IsEmpty
                select row).ToLookup(static row => row[1], static row => row[0], StringComparer.Ordinal))[role.ToString()],
        ]);

    internal IEnumerable<ImmutableArray<string>> Rows(string table)
        => from file in Options.AdditionalFiles
           let name = Path.GetFileName(file.Path)
           where name.StartsWith($"{table}.", StringComparison.OrdinalIgnoreCase) && name.EndsWith(".txt", StringComparison.OrdinalIgnoreCase)
           let text = file.GetText(CancellationToken.None)
           where text is not null
           from row in s_rows.GetValue(text, static source => [
               .. from line in source.Lines
                  let row = line.ToString().Trim()
                  where row.Length > 0 && !row.StartsWith("//", StringComparison.Ordinal)
                  select row.Split(';').Select(static field => field.Trim()).ToImmutableArray(),
           ])
           select row;
}
