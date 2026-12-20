using System.Collections.Generic;

namespace Rasm.Storage;

public sealed record Page(Option<string> Prefix = default, Option<string> After = default, Option<int> Limit = default) {
    public IEnumerable<TRow> Ordered<TRow>(IEnumerable<TRow> rows, Func<TRow, string> key, StringComparison comparison = StringComparison.Ordinal) {
        StringComparer comparer = StringComparer.FromComparison(comparison);
        return rows
            .Select(row => (Row: row, Key: key(row)))
            .Where(row => Prefix.ForAll(prefix => row.Key.StartsWith(prefix, comparison)) && After.ForAll(after => comparer.Compare(row.Key, after) > 0))
            .OrderBy(static row => row.Key, comparer)
            .Select(static row => row.Row);
    }

    public Seq<TRow> Over<TRow>(IEnumerable<TRow> rows, Func<TRow, string> key, StringComparison comparison = StringComparison.Ordinal)
        => toSeq(Limit.Fold(Ordered(rows, key, comparison), static (found, count) => found.Take(count))).Strict();

    public Fin<Page> Validated() => Fault.Unless(Limit.ForAll(static count => count >= 1), StorageReason.Invalid, this).Map(_ => this);

    internal static Operation<Seq<TRow>> Listed<TRow>(Option<Page> page, Func<StoreInterpreter, Page, Fin<IO<IO<Seq<TRow>>>>> hook)
        => page.IfNone(static () => new Page()).Validated().Reading(hook);
}
