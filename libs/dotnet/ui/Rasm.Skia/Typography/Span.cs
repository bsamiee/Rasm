using System.Globalization;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using SuperLinq;

namespace Rasm.Skia.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Span(string Text) {
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    public Option<CultureInfo> Language { get; init; }
    public Option<Part> Part { get; init; }

    public static implicit operator Span(string text) => new(text);

    public static Seq<Span> Cut(Seq<Span> runs, Seq<int> offsets) {
        Set<int> cuts = toSet(offsets);
        return runs.Offsets(0, static (start, run) => start + run.Text.Length, (run, start) => run.Text.Length switch {
            0 => Seq<Span>(),
            1 => Seq(run),
            var length => toSeq(cuts.FindRange(start + 1, start + length - 1).Cons(start).Add(start + length)
                .Window(2, edges => run with { Text = run.Text[(edges[0] - start)..(edges[1] - start)] })),
        }).Flatten().Strict();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SeqOffsets {
    extension<T>(Seq<T> items) {
        internal Seq<TResult> Offsets<TAt, TResult>(TAt seed, Func<TAt, T, TAt> step, Func<T, TAt, TResult> join) => items.Zip(items.Scan(seed, step), join);
    }
}

internal static class TextInfoLists {
    extension(TextInfo text) {
        internal string Listed(Seq<string> items) => string.Join($"{text.ListSeparator} ", items);
    }
}
