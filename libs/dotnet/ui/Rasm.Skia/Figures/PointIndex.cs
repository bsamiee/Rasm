using System.Numerics;
using Rasm.Skia.Layout;
using SkiaSharp;

namespace Rasm.Skia.Figures;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class PointIndex(SKRect box, Seq<SKPoint> points, Func<int, DataPoint> datum) {
    private readonly Func<Option<PhysicalAxis>, SpatialIndex<(SKPoint At, int Index)>> _projected = memo((Option<PhysicalAxis> along) => {
        Seq<(SKPoint At, int Index)> finite = points.Map(static (at, index) => (At: at, Index: index)).Filter(static point => Figure.Placeable(point.At))
            .Map(point => (At: Project(point.At, along), point.Index));
        return SpatialIndex.Of(along.Fold(finite, static (held, axis) => toSeq(held.OrderByDescending(point => axis.Of(point.At))))
            .Map(static point => (SKRect.Create(point.At, SKSize.Empty), point)));
    });

    internal Option<DataPoint> Closest(SKPoint local, Option<PhysicalAxis> along, float reach, Func<Vector2, bool> admitted) {
        SKPoint origin = Project(local, along);
        SpatialIndex<(SKPoint At, int Index)> index = _projected(along);
        return index.Nearest(origin).Bind(point => index.Query(point.At)
            .Map(held => datum(held.Index)).Find(held => admitted(held.Value)) || Visible());

        Option<DataPoint> Visible() {
            SKRect window = SKRect.Inflate(float.IsFinite(reach) ? SKRect.Inflate(SKRect.Create(origin, SKSize.Empty), reach, reach) : box, 1f, 1f);
            SKPoint low = Project(window.Location, along);
            SKPoint high = Project(new SKPoint(window.Right, window.Bottom), along);
            return index.Query(new SKRect(low.X, low.Y, high.X, high.Y)).Fold((Distance: float.PositiveInfinity, Index: int.MaxValue), (best, point) => {
                (float Distance, int Index) candidate = (Distance(point.At, origin), point.Index);
                return candidate.CompareTo(best) < 0 && admitted(datum(point.Index).Value) ? candidate : best;
            }) switch { { Index: < int.MaxValue and var found } => Some(datum(found)), _ => None };
        }
    }

    internal bool Covers(SKPoint local, float radius, Func<int, float, bool> hit)
        => _projected(None).Query(SKRect.Inflate(SKRect.Create(local, SKSize.Empty), radius, radius)).Exists(point => hit(point.Index, Distance(point.At, local)));

    private static float Distance(SKPoint from, SKPoint to) => (float)double.Hypot((double)to.X - from.X, (double)to.Y - from.Y);

    private static SKPoint Project(SKPoint at, Option<PhysicalAxis> along)
        => along.Fold((Vector2)at, static (point, axis) => axis.With(Vector2.Zero, axis.Of(point)));
}
