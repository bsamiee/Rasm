using Rasm.Skia.Typography;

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
