using System.Collections.Generic;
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
    private readonly View.List _list;
    private readonly float _cross;
    private readonly float _fallback;
    private readonly float _gap;
    private readonly Dictionary<Key, int> _positions;
    private readonly float[] _expected;
    private readonly float[] _measured;
    private readonly float[] _extents;
    private readonly double[] _starts;

    internal int PerLine { get; }

    private VirtualExtentIndex(View.List list, int perLine, float cross, float fallback, float gap, Dictionary<Key, int> positions, float[] expected, float[] measured) {
        (_list, PerLine, _cross, _fallback, _gap, _positions, _expected, _measured) = (list, perLine, cross, fallback, gap, positions, expected, measured);
        float[] extents = [.. expected.Select((stated, index) => float.IsNaN(measured[index]) ? stated : measured[index])];
        _extents = perLine is 1 ? extents : [.. extents.Chunk(perLine).Select(static line => line.Max())];
        _starts = [.. toSeq(_extents).Scan(0d, (start, extent) => start + extent + gap)];
    }

    internal static VirtualExtentIndex Of(View.List list, int perLine, float cross, float extent, float gap, Option<VirtualExtentIndex> prior) {
        float fallback = Usable(extent) ? extent : 1f;
        float space = float.IsFinite(gap) ? float.Max(gap, 0f) : 0f;
        Option<VirtualExtentIndex> listed = prior.Filter(held => SameKeys(held._list, list));
        return listed.Filter(held => held.PerLine == perLine && held._cross.CompareTo(cross) is 0 && held._gap == space && held._fallback == fallback
            && ViewComparison.SameReference(held._list.Estimate, list.Estimate) && ViewComparison.SameReference(held._list.ExactExtent, list.ExactExtent)).IfNone(() => {
                Dictionary<Key, int> positions = listed.Map(static held => held._positions).IfNone(() => list.Keys.AsIterable()
                    .Select(static (key, index) => (key, index)).DistinctBy(static held => held.key).ToDictionary(static held => held.key, static held => held.index));
                float[] expected = [.. list.Keys.Map(key => (Exact(list, key) || list.Estimate.Map(read => read(key)).Filter(Usable)).IfNone(fallback))];
                Option<VirtualExtentIndex> alike = prior.Filter(held => held.PerLine == perLine && held._cross.CompareTo(cross) is 0);
                return new(list, perLine, cross, fallback, space, positions, expected, [.. list.Keys.Map((key, index) => alike
                    .Bind(held => held.Position(key).Filter(at => held._expected[at] == expected[index]).Map(at => held._measured[at])).IfNone(float.NaN))]);
            });
    }

    internal VirtualExtentIndex Measured(Seq<(Key Key, float Extent)> found) {
        Seq<(int At, float Extent)> changed = found.Filter(held => Exact(_list, held.Key).IsNone)
            .Choose(held => Position(held.Key).Filter(at => _measured[at].CompareTo(held.Extent) is not 0).Map(at => (at, held.Extent))).Strict();
        return changed.IsEmpty ? this : Updated();

        VirtualExtentIndex Updated() {
            float[] measured = [.. _measured];
            changed.Iter(held => measured[held.At] = held.Extent);
            return new(_list, PerLine, _cross, _fallback, _gap, _positions, _expected, measured);
        }
    }

    internal static bool SameKeys(View.List left, View.List right) => left.Keys.AsSpan() == right.Keys.AsSpan() || left.Keys == right.Keys;

    private static bool Usable(float extent) => extent is > 0f and < float.PositiveInfinity;

    private static Option<float> Exact(View.List list, Key key) => list.ExactExtent.Map(read => read(key)).Filter(static value => value is >= 0f and < float.PositiveInfinity);

    private Option<int> Position(Key key) => _positions.TryGetValue(key, out int index) ? Some(index) : None;

    internal int LineCount => _extents.Length;

    internal float Total => LineCount is 0 ? 0f : (float)(_starts[^2] + _extents[^1]);

    internal (float Start, float Extent) LineSpan(int line)
        => line >= 0 && line < LineCount ? ((float)_starts[line], _extents[line]) : (0f, 0f);

    internal Option<(int Track, float Start, float Extent)> SlotOf(Key key)
        => Position(key).Map(index => int.DivRem(index, PerLine)).Map(slot => (slot.Remainder, (float)_starts[slot.Quotient], _extents[slot.Quotient]));

    private int LineAt(float offset)
        => LineCount <= 1 || float.IsNaN(offset) || offset <= 0f ? 0
            : offset >= Total ? LineCount - 1
            : System.Array.BinarySearch(_starts, 0, LineCount, (double)offset) switch {
                >= 0 and var found => found,
                var missing => int.Clamp(~missing - 1, 0, LineCount - 1),
            };

    internal (int First, int Last) VisibleLines(float low, float high) {
        int first = LineAt(low);
        return LineCount is 0 ? (0, -1) : (first, int.Max(first, LineAt(high)));
    }

    internal float Shifted(VirtualExtentIndex prior, float offset, float viewport, Option<Key> anchor) {
        int line = prior.LineAt(offset);
        int first = line * prior.PerLine;
        (Seq<Key> keys, Seq<Key> before) = (_list.Keys, prior._list.Keys);
        bool settled = PerLine == prior.PerLine && (SameKeys(_list, prior._list) || (keys.Count == before.Count && keys.Take(first) == before.Take(first)));
        return (float)(settled ? _starts[line] - prior._starts[line]
            : (anchor.Filter(key => _positions.ContainsKey(key)
                    && prior.SlotOf(key).Exists(slot => slot.Start < offset + viewport && slot.Start + slot.Extent > offset))
                || before.Skip(first).Find(_positions.ContainsKey) || before.Take(first).Rev().Find(_positions.ContainsKey))
                .Map(key => _starts[_positions[key] / PerLine] - prior._starts[prior._positions[key] / prior.PerLine]).IfNone(0d));
    }
}
