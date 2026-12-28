using System.Numerics;
using BitFaster.Caching.Lru;
using Rasm.Skia.Layout;
using SkiaSharp;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class PointIndex(Seq<SKPoint> points) {
    private static readonly FastConcurrentLru<(Seq<Vector2> Values, PlotFrame Frame), PointIndex> s_displayed = new(capacity: 256);

    private readonly Func<Option<PhysicalAxis>, SpatialIndex<(SKPoint At, int Index)>> _projected = memo((Option<PhysicalAxis> along) => {
        Seq<(SKPoint At, int Index)> finite = points.Map(static (at, index) => (At: at, Index: index)).Filter(static point => Figure.Placeable(point.At))
            .Map(point => (At: Project(point.At, along), point.Index));
        return SpatialIndex.Of(along.Fold(finite, static (held, axis) => toSeq(held.OrderByDescending(point => axis.Of(point.At))))
            .Map(static point => (SKRect.Create(point.At, SKSize.Empty), point)));
    });

    internal static (PointIndex Index, SKPoint Local) Displayed(Seq<Vector2> values, PlotFrame frame, SKPoint local) {
        (PlotFrame anchored, SKPoint at) = frame.Anchored(local);
        return (s_displayed.GetOrAdd((values, anchored), static key => new PointIndex(key.Frame.Points(key.Values))), at);
    }

    internal static Option<int> Closest(Seq<Vector2> values, PlotFrame frame, SKPoint local, Option<PhysicalAxis> along, Func<Vector2, bool> admitted) {
        (PointIndex index, SKPoint at) = Displayed(values, frame, local);
        return index.Closest(at, along, SKRect.Inflate(SKRect.Create(frame.Box.Location + (at - local), frame.Box.Size), 1f, 1f), held => admitted(values[held]));
    }

    internal Option<int> Closest(SKPoint local, Option<PhysicalAxis> along, SKRect window, Func<int, bool> admitted) {
        (SKPoint origin, SKPoint low, SKPoint high) = (Project(local, along), Project(window.Location, along), Project(new SKPoint(window.Right, window.Bottom), along));
        SpatialIndex<(SKPoint At, int Index)> index = _projected(along);
        return index.Nearest(origin).Bind(point => index.Query(point.At).Map(static held => held.Index).Find(admitted))
            || toSeq(index.Query(new SKRect(low.X, low.Y, high.X, high.Y)).OrderBy(point => Distance(point.At, origin)).ThenBy(static point => point.Index))
                .Map(static point => point.Index).Find(admitted);
    }

    internal bool Covers(SKPoint local, float radius, Func<int, float, bool> hit)
        => _projected(None).Query(SKRect.Inflate(SKRect.Create(local, SKSize.Empty), radius, radius)).Exists(point => hit(point.Index, Distance(point.At, local)));

    private static float Distance(SKPoint from, SKPoint to) => (float)double.Hypot((double)to.X - from.X, (double)to.Y - from.Y);

    private static SKPoint Project(SKPoint at, Option<PhysicalAxis> along)
        => along.Fold((Vector2)at, static (point, axis) => axis.With(Vector2.Zero, axis.Of(point)));
}
