using Rasm.Editing.Values;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TrackPartition : IInterpolated<TrackPartition> {
    public int Count => Edges.Count - 1;

    public Seq<float> Edges { get; }

    private TrackPartition(Seq<float> edges) => Edges = edges;

    public static TrackPartition Equal(int count)
        => new(Fraction.Partition(int.Max(count, 0) + 1).Map(static edge => (float)edge).Strict());

    public static TrackPartition Focused(int count, int index, Fraction share) {
        ArgumentOutOfRangeException.ThrowIfNegative(index);
        ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(index, count);
        double other = (1d - double.Max((float)share, 1d / count)) / int.Max(count - 1, 1);
        return new(toSeq(Range(0, count + 1)).Map(edge => (float)(edge <= index ? edge * other : 1d - (count - edge) * other)).Strict());
    }

    public static TrackPartition Weighted(Seq<Fraction> weights) => FromWidths(weights.Map(static weight => (float)weight));

    public static TrackPartition FromEdges(Seq<float> edges) {
        Seq<float> strict = edges.Strict();
        return strict.Count <= 1 ? Equal(0) : new([
            .. strict.Tail.Init.Scan(0f, static (prior, edge) => float.IsFinite(edge) ? float.Clamp(edge, prior, 1f) : prior),
            1f,
        ]);
    }

    public static TrackPartition FromWidths(Seq<float> widths) {
        Seq<double> offsets = widths.Scan(0d, static (total, width) => total + (float.IsFinite(width) && width > 0f ? width : 0d)).Strict();
        double sum = offsets[^1];
        return sum > 0d ? new(offsets.Map(edge => (float)(edge / sum)).Strict()) : Equal(offsets.Count - 1);
    }

    public Seq<(float Start, float End)> Spans => Edges.Zip(Edges.Tail);

    public Seq<float> Widths => Spans.Map(static span => span.End - span.Start);

    public Seq<(float Start, float End)> PixelSpans(float origin, float extent)
        => float.IsFinite(origin) && extent is > 0f and < float.PositiveInfinity
            ? FromEdges(Edges.Map(edge => edge is 0f or 1f ? edge
                : (float)((double.Round(double.FusedMultiplyAdd(edge, extent, origin), MidpointRounding.ToEven) - origin) / extent))).Spans
            : throw new ArgumentOutOfRangeException(!float.IsFinite(origin) ? nameof(origin) : nameof(extent));

    public static Seq<float> MaxWidths(Seq<TrackPartition> states, float overshoot = 1f) {
        Seq<Seq<float>> widths = states.Map(static state => state.Widths.Strict()).Strict();
        float factor = float.IsFinite(overshoot) ? float.Max(overshoot, 1f) : 1f;
        return toSeq(Range(0, widths.Map(static row => row.Count).Max(0)))
            .Map(index => float.Min(1f, widths.Choose(row => row.At(index)).Max(0f) * factor)).Strict();
    }

    public Option<TrackPartition> Toward(TrackPartition to, float progress)
        => Count == to.Count && float.IsFinite(progress)
            ? Some(FromEdges(Edges.Zip(to.Edges, (left, right) => (float)double.Lerp(left, right, progress))))
            : None;

    public float Distance(TrackPartition to) => Count == to.Count
        ? Edges.Zip(to.Edges, static (left, right) => float.Abs(right - left)).Max(0f)
        : float.PositiveInfinity;
}
