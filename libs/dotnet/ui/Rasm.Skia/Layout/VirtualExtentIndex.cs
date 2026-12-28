using Rasm.Editing;
using Rasm.Traversals;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Ruler(int Count, float Total, Func<int, (float Start, float Extent)> At) {
    internal static Ruler Uniform(int count, float extent, float gap)
        => new(count, (float)((double)count * extent + (double)gap * int.Max(0, count - 1)), index => ((float)(index * ((double)extent + gap)), extent));

    internal static Ruler Of(Seq<float> extents, float gap) {
        Seq<(double Start, float Extent)> spans = extents.Offsets(0d, (start, extent) => start + extent + gap, static (extent, start) => (Start: start, Extent: extent)).Strict();
        return new(spans.Count, spans.Last.Map(static last => (float)(last.Start + last.Extent)).IfNone(0f), index => {
            (double start, float extent) = spans[index];
            return ((float)start, extent);
        });
    }
}

internal sealed class VirtualExtentIndex {
    private readonly double[] _starts;
    private readonly float[] _extents;
    private readonly FrozenDictionary<Key, int> _positions;
    private readonly float _defaultExtent;
    private readonly Option<Func<Key, float>> _estimate;
    private readonly Option<Func<Key, float>> _exact;

    public Seq<Key> Keys { get; }
    public int PerLine { get; }
    public float Gap { get; }
    public HashMap<Key, float> Measured { get; }

    private VirtualExtentIndex(Seq<Key> keys, int perLine, float defaultExtent, float gap, Option<Func<Key, float>> estimate, Option<Func<Key, float>> exact,
        double[] starts, float[] extents, FrozenDictionary<Key, int> positions, HashMap<Key, float> measured)
        => (Keys, PerLine, _defaultExtent, Gap, _estimate, _exact, _starts, _extents, _positions, Measured)
            = (keys, perLine, defaultExtent, gap, estimate, exact, starts, extents, positions, measured);

    public static VirtualExtentIndex Build(Seq<Key> keys, int perLine, float defaultExtent, float gap,
        Option<Func<Key, float>> estimate = default, HashMap<Key, float> measured = default, Option<Func<Key, float>> exact = default)
        => Build(keys, perLine, defaultExtent, gap, estimate, measured, exact, None);

    internal static VirtualExtentIndex Build(Seq<Key> keys, int perLine, float defaultExtent, float gap,
        Option<Func<Key, float>> estimate, HashMap<Key, float> measured, Option<Func<Key, float>> exact, Option<VirtualExtentIndex> prior) {
        Seq<Key> strict = keys.Strict();
        int columns = int.Max(1, perLine);
        float fallback = Usable(defaultExtent) ? defaultExtent : 1f;
        float space = float.IsFinite(gap) ? float.Max(gap, 0f) : 0f;
        Option<VirtualExtentIndex> listed = prior.Filter(held => held.Keys == strict);
        return listed.Filter(held => held.PerLine == columns && held.Gap == space && held._defaultExtent == fallback
            && held.Measured == measured && ViewComparison.SameReference(held._estimate, estimate) && ViewComparison.SameReference(held._exact, exact)).IfNone(Index);

        VirtualExtentIndex Index() {
            FrozenDictionary<Key, int> positions = listed.Map(static held => held._positions).IfNone(() => strict.AsIterable()
                .Select(static (key, index) => (key, index)).DistinctBy(static held => held.key).ToFrozenDictionary(static held => held.key, static held => held.index));
            float[] extents = columns is 1 ? [.. strict.Map(Extent)]
                : [.. strict.AsEnumerable().Chunk(columns).Select(line => line.Max(Extent))];
            double[] starts = [.. toSeq(extents).Scan(0d, (start, extent) => start + extent + space)];
            return new(strict, columns, fallback, space, estimate, exact, starts, extents, positions, measured);
        }

        float Extent(Key key) => (exact.Map(fn => fn(key)).Filter(static value => value is >= 0f and < float.PositiveInfinity)
            || measured.Find(key).Filter(Usable) || estimate.Map(fn => fn(key)).Filter(Usable)).IfNone(fallback);
        static bool Usable(float extent) => extent is > 0f and < float.PositiveInfinity;
    }

    public int Count => Keys.Count;

    public int LineCount => _extents.Length;

    public float Total => LineCount is 0 ? 0f : (float)(_starts[^2] + _extents[^1]);

    public (float Start, float Extent) LineSpan(int line)
        => line >= 0 && line < LineCount ? ((float)_starts[line], _extents[line]) : (0f, 0f);

    public Option<(int Line, int Track, float Start, float Extent)> SlotOf(Key key)
        => _positions.TryGetValue(key, out int index) && int.DivRem(index, PerLine) is var slot
            ? Some((Line: slot.Quotient, Track: slot.Remainder, Start: (float)_starts[slot.Quotient], Extent: _extents[slot.Quotient])) : None;

    public Option<(float Start, float Extent)> SpanOf(Key key)
        => SlotOf(key).Map(static slot => (slot.Start, slot.Extent));

    public int LineAt(float offset)
        => LineCount <= 1 || float.IsNaN(offset) || offset <= 0f ? 0
            : offset >= Total ? LineCount - 1
            : System.Array.BinarySearch(_starts, 0, LineCount, (double)offset) switch {
                >= 0 and var found => found,
                var missing => int.Clamp(~missing - 1, 0, LineCount - 1),
            };

    public (int FirstLine, int LastLine) VisibleLines(float low, float high) {
        int first = LineAt(low);
        return LineCount is 0 ? (0, -1) : (first, int.Max(first, LineAt(high)));
    }

    public Option<Key> FirstVisibleKey(float offset) => Keys.At(LineAt(offset) * PerLine);

    public float AnchorDelta(VirtualExtentIndex prior, float currentOffset, Option<Key> explicitAnchor = default) {
        int first = prior.LineAt(currentOffset) * prior.PerLine;
        return (explicitAnchor.Filter(key => prior._positions.ContainsKey(key) && _positions.ContainsKey(key))
            || prior.Keys.Skip(first).Find(_positions.ContainsKey)
            || prior.Keys.Take(first).Rev().Find(_positions.ContainsKey)).Map(key =>
                (float)(_starts[_positions[key] / PerLine] - prior._starts[prior._positions[key] / prior.PerLine])).Filter(float.IsFinite).IfNone(0f);
    }
}
