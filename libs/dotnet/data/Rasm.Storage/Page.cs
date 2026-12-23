using System.Collections.Generic;
using SuperLinq;

namespace Rasm.Storage;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Page(Option<string> Prefix = default, Option<string> After = default, Option<int> Limit = default) {
    public IEnumerable<TRow> Ordered<TRow>(IEnumerable<TRow> rows, Func<TRow, string> key, StringComparison comparison = StringComparison.Ordinal)
        => Candidates(rows, key, comparison).OrderBy(static row => row.Key, StringComparer.FromComparison(comparison)).Select(static row => row.Row);

    public Seq<TRow> Over<TRow>(IEnumerable<TRow> rows, Func<TRow, string> key, StringComparison comparison = StringComparison.Ordinal)
        => Limit.Match(
            Some: count => count > 0 ? toSeq(Candidates(rows, key, comparison)
                .PartialSortBy(count, static row => row.Key, StringComparer.FromComparison(comparison)).Select(static row => row.Row)).Strict() : Seq<TRow>(),
            None: () => toSeq(Ordered(rows, key, comparison)).Strict());

    private IEnumerable<(TRow Row, string Key)> Candidates<TRow>(IEnumerable<TRow> rows, Func<TRow, string> key, StringComparison comparison) {
        StringComparer comparer = StringComparer.FromComparison(comparison);
        return rows.Select(row => (Row: row, Key: key(row)))
            .Where(row => Prefix.ForAll(prefix => row.Key.StartsWith(prefix, comparison)) && After.ForAll(after => comparer.Compare(row.Key, after) > 0));
    }

    public Fin<Page> Validated() => Fault.Unless(Limit.ForAll(static count => count >= 1), StorageReason.Invalid, this).Map(_ => this);

    internal static Operation<Seq<TRow>> Listed<TRow>(Option<Page> page, Func<StoreInterpreter, Page, Fin<Execution<Seq<TRow>>>> hook)
        => page.IfNone(static () => new Page()).Validated().Reading(hook);
}
