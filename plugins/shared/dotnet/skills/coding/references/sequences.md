# [SEQUENCES]

Covers the sequence flows behind the expression rules, from deferral to the pipeline that turns one text into one report.

## [01]-[DEFERRAL]

Operators over a lazy source run per element at enumeration, and each element passes every stage before the next one starts:
- `AsIterable()` lifts an `IEnumerable<A>` into `Iterable<A>`, which reruns its stages per enumeration
- `toSeq` and `ToSeq()` memoize a lazy source, and `Strict()` enumerates it at that point
- Sources read twice, or read after their input changes, take `Strict()` where they enter

## [02]-[AGGREGATION]

Reductions take the named member for their operation, and `Fold` with a tuple seed computes more than one result in a pass, its seed holding only values the step changes and a constant staying a captured argument. `AggregateBy` and `CountBy` reduce per key with no intermediate groups:

```csharp
using MathNet.Numerics.Statistics;

internal static class Totals {
    public static (decimal Cost, decimal Revenue) Both(Seq<Item> items) =>
        items.Fold((Cost: 0m, Revenue: 0m), static (sum, item) => (sum.Cost + item.Cost, sum.Revenue + item.Revenue));
    public static HashMap<string, decimal> ByGroup(Seq<Item> items) =>
        toHashMap(items.AggregateBy(static item => item.Group, 0m, static (sum, item) => sum + item.Revenue).Select(static total => (total.Key, total.Value)));
    public static Option<double> Median(Seq<double> samples) => Some(Statistics.Median(samples)).Filter(double.IsFinite);
}
```

- `FoldBack` visits elements from last to first, and replaces `Cons` with its step and the empty sequence with its seed
- `FoldWhile` and `FoldUntil` test the state and value before each step, `FoldM` stops at the first failed step, and `Scan` keeps each state
- `Map((item, index) => …)` and `Index()` supply positions, and `Lst<A>.SetItem` replaces one position

## [03]-[ADJACENCY]

SuperLinq members read neighbors, and LINQ `Any` and `All` end their enumeration at the deciding pair:

```csharp
using SuperLinq;

internal static class Adjacency {
    public static bool Rising<A>(Seq<A> source) where A : IComparisonOperators<A, A, bool> =>
        source.Window(2, static pair => pair[0] < pair[1]).All(identity);
    public static Seq<Seq<A>> Runs<A>(A gap, Seq<A> sorted) where A : INumber<A> =>
        toSeq(sorted.Segment((current, previous, _) => current - previous > gap)).Map(static run => toSeq(run));
}
```

- `Window(n, selector)` projects `n` neighbors from a span, and a source shorter than `n` yields none
- `Lag` and `Lead` pair an element with one at an offset, and `GroupAdjacent` collects runs of one key

## [04]-[PIPELINE]

Report pipelines read one text, parse typed rows, aggregate per group, and join formatted lines. A list pattern binds the fields of a line, tuple `Apply` joins independent parses, and `Traverse` makes one malformed line the outcome of the whole text:

```csharp
internal static class Reports {
    public static Option<string> Rendered(char delimiter, string text) =>
        toSeq(text.ReplaceLineEndings("\n").Split('\n')).Traverse(line => Parsed(delimiter, line)).As()
            .Map(rows => string.Join('\n', rows
                .AggregateBy(static row => row.Group, (Count: 0, Missing: 0), static (sum, row) => (sum.Count + row.Count, sum.Missing + row.Missing))
                .Select(total => string.Create(CultureInfo.InvariantCulture, $"{total.Key}{delimiter}{total.Value.Count}{delimiter}{total.Value.Missing}"))));

    private static Option<(int Group, int Count, int Missing)> Parsed(char delimiter, string line) =>
        line.Split(delimiter) switch {
            [var group, _, var count, var missing] =>
                (parseInt(group), parseInt(count), parseInt(missing)).Apply(static (group, count, missing) => (group, count, missing)).As(),
            _ => None,
        };
}
```

Formats with quoting, nesting, or operators take a `Parsec` grammar or `[GeneratedRegex]` in place of `Split`.
