using System.Collections.Generic;
using Rasm.Editing;
using Rasm.Skia.Controls.Collections;
using Rasm.Traversals;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Ruler(int Count, float Total, Func<int, (double Start, float Extent)> Span, Option<double> Pitch = default) {
    internal static Ruler Uniform(int count, float extent, float gap) {
        double step = (double)extent + gap;
        return new(count, (float)((double)count * extent + (double)gap * int.Max(0, count - 1)), index => (index * step, extent), step);
    }

    internal static Ruler Of(Seq<float> extents, float gap) {
        Seq<(double Start, float Extent)> spans = extents.Offsets(0d, (start, extent) => start + extent + gap, static (extent, start) => (Start: start, Extent: extent)).Strict();
        return new(spans.Count, spans.Last.Map(static last => (float)(last.Start + last.Extent)).IfNone(0f), index => spans[index]);
    }

    internal (float Start, float Extent) At(int index) {
        (double start, float extent) = Span(index);
        return ((float)start, extent);
    }

    internal int LineAt(float offset, int collapsed = 0) => Pitch.Match(
        Some: step => step > 0d ? int.Clamp(int.CreateSaturating(double.Floor(offset / step)), 0, Count - 1) : collapsed,
        None: () => offset <= 0f ? 0 : Sequences.LowerBound(0, Count - 1, line => Span(line + 1).Start > offset));
}

internal sealed class VirtualExtentIndex {
    private readonly Seq<Key> _keys;
    private readonly Option<Func<Key, float>> _estimate;
    private readonly Option<Func<Key, float>> _exact;
    private readonly float _cross;
    private readonly float _fallback;
    private readonly float _gap;
    private readonly Dictionary<Key, int> _positions;
    private readonly (Option<float> Expected, float Extent)[] _items;

    internal int PerLine { get; }
    internal Ruler Lines { get; }

    private VirtualExtentIndex(View.List list, int perLine, float cross, float fallback, float gap, Dictionary<Key, int> positions, (Option<float> Expected, float Extent)[] items) {
        (_keys, _estimate, _exact) = (list.Keys, list.Estimate, list.ExactExtent);
        (PerLine, _cross, _fallback, _gap, _positions, _items) = (perLine, cross, fallback, gap, positions, items);
        IEnumerable<float> extents = items.Select(static item => item.Extent);
        Lines = Ruler.Of(toSeq(perLine is 1 ? extents : extents.Chunk(perLine).Select(static line => line.Max())), gap);
    }

    internal static VirtualExtentIndex Of(View.List list, int perLine, float cross, float extent, float gap, Option<VirtualExtentIndex> prior, Seq<(Key Key, float Extent)> measured) {
        float fallback = Usable(extent) ? extent : 1f;
        float space = float.IsFinite(gap) ? float.Max(gap, 0f) : 0f;
        Option<VirtualExtentIndex> listed = prior.Filter(held => Keyed.Same(held._keys, list.Keys));
        Option<VirtualExtentIndex> alike = prior.Filter(held => held.PerLine == perLine && held._cross.CompareTo(cross) is 0);
        Option<VirtualExtentIndex> known = listed.Filter(held => held._fallback == fallback
            && ViewComparison.SameReference(held._estimate, list.Estimate) && ViewComparison.SameReference(held._exact, list.ExactExtent));
        Option<VirtualExtentIndex> reusable = known.Filter(_ => alike.IsSome);
        Dictionary<Key, int> positions = listed.Map(static held => held._positions).IfNone(() => list.Keys.Index()
            .DistinctBy(static held => held.Item).ToDictionary(static held => held.Item, static held => held.Index));
        (Option<float> Expected, float Extent)[] items = reusable.Map(static held => held._items).IfNone(() => known.Match<(Option<float> Expected, float Extent)[]>(
            Some: static held => [.. held._items.Select(static item => (item.Expected, Extent: item.Expected.IfNone(item.Extent)))],
            None: () => [.. list.Keys.Map(Size)]));
        Seq<(int At, float Extent)> changed = measured.Choose(held => positions.TryGetValue(held.Key, out int at)
            && items[at].Expected.IsSome && items[at].Extent != held.Extent ? Some((at, held.Extent)) : None).Strict();
        return reusable.Filter(held => held._gap == space && changed.IsEmpty).IfNone(Updated);

        VirtualExtentIndex Updated() {
            (Option<float> Expected, float Extent)[] updated = reusable.IsSome && !changed.IsEmpty ? [.. items] : items;
            foreach ((int at, float value) in changed)
                updated[at].Extent = value;
            return new(list, perLine, cross, fallback, space, positions, updated);
        }

        (Option<float> Expected, float Extent) Size(Key key) => list.ExactExtent.Map(read => read(key)).Filter(static value => value is >= 0f and < float.PositiveInfinity)
            .Match(Some: static value => (Option<float>.None, value), None: () => {
                float expected = list.Estimate.Map(read => read(key)).Filter(Usable).IfNone(fallback);
                return alike.Bind(held => held.Position(key).Map(at => held._items[at])).Filter(item => item.Expected == Some(expected)).IfNone((Some(expected), expected));
            });
    }

    internal Option<int> Position(Key key) => _positions.TryGetValue(key, out int index) ? Some(index) : None;

    internal float Shifted(VirtualExtentIndex prior, float offset, float viewport, Option<Key> anchor) {
        int line = prior.Lines.LineAt(offset);
        int first = line * prior.PerLine;
        bool settled = PerLine == prior.PerLine && _keys.Count == prior._keys.Count
            && (ReferenceEquals(_positions, prior._positions) || _keys.AsSpan()[..first].SequenceEqual(prior._keys.AsSpan()[..first]));
        return (float)(settled ? Lines.Span(line).Start - prior.Lines.Span(line).Start
            : ((from key in anchor
                where _positions.ContainsKey(key)
                from index in prior.Position(key)
                let span = prior.Lines.Span(index / prior.PerLine)
                where span.Start < offset + viewport && span.Start + span.Extent > offset
                select key)
                || prior._keys.Skip(first).Find(_positions.ContainsKey) || prior._keys.Take(first).Rev().Find(_positions.ContainsKey))
                .Map(key => Lines.Span(_positions[key] / PerLine).Start - prior.Lines.Span(prior._positions[key] / prior.PerLine).Start).IfNone(0d));
    }

    private static bool Usable(float extent) => extent is > 0f and < float.PositiveInfinity;
}
