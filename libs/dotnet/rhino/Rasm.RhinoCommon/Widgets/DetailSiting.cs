using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using Rhino;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DetailSiting {
    public Seq<Point3d> Avoid { get; init; }
    public Seq<Seq<Point3d>> Outlines { get; init; }
    public Seq<Point2d> KeepClear { get; init; }
    public Seq<SKRect> Reserved { get; init; }
    public Seq<Vector2d> Sites { get; init; } = [Vector2d.Zero];
    public Option<Vector2d> Toward { get; init; }
    public Metric Clearance { get; init; } = Gap.Row;
    public Metric Hold { get; init; } = Gap.Group;
    public TimingCurve Glide { get; init; } = WidgetStyleSheet.ValueTransition;

    internal Option<Vector2d> Axis => Toward.Filter(static direction => direction.IsValid).Bind(static direction => {
        double length = double.Hypot(direction.X, direction.Y);
        return length > 0d ? Some(direction / length) : None;
    });

    internal Seq<Vector2d> Seats => Sites.Filter(static site => site.IsValid);

    internal bool Placeable => !Seats.IsEmpty || Axis.IsSome;
}

public sealed record DetailPlacement(Widget Widget, Seq<SKRect> Occupied);

internal readonly record struct DetailSite(Vector2d Offset) : IInterpolated<DetailSite> {
    public Option<DetailSite> Toward(DetailSite to, float progress)
        => float.IsFinite(progress) ? Some(new DetailSite(Offset + (to.Offset - Offset) * progress)) : None;

    public float Distance(DetailSite to) => (float)double.Hypot(to.Offset.X - Offset.X, to.Offset.Y - Offset.Y);
}

internal readonly record struct Box2d(Interval X, Interval Y) {
    internal static Box2d Around(double radius) => new(new Interval(-radius, radius), new Interval(-radius, radius));

    internal static Box2d Spanning(Seq<Vector2d> corners)
        => corners.Fold(new Box2d(new Interval(double.PositiveInfinity, double.NegativeInfinity), new Interval(double.PositiveInfinity, double.NegativeInfinity)),
            static (box, corner) => new(
                new Interval(double.Min(box.X.T0, corner.X), double.Max(box.X.T1, corner.X)),
                new Interval(double.Min(box.Y.T0, corner.Y), double.Max(box.Y.T1, corner.Y))));

    internal bool IsEmpty => !(X.T1 > X.T0 && Y.T1 > Y.T0);

    internal Box2d Shifted(Vector2d by) => new(new Interval(X.T0 + by.X, X.T1 + by.X), new Interval(Y.T0 + by.Y, Y.T1 + by.Y));

    internal Box2d Scaled(double factor) => new(new Interval(X.T0 * factor, X.T1 * factor), new Interval(Y.T0 * factor, Y.T1 * factor));

    internal Box2d Inflated(double margin) => new(new Interval(X.T0 - margin, X.T1 + margin), new Interval(Y.T0 - margin, Y.T1 + margin));

    internal Vector2d Clamp(Vector2d site) => new(double.Clamp(site.X, X.T0, X.T1), double.Clamp(site.Y, Y.T0, Y.T1));

    internal Box2d Union(Box2d other)
        => IsEmpty ? other : other.IsEmpty ? this
            : new(new Interval(double.Min(X.T0, other.X.T0), double.Max(X.T1, other.X.T1)), new Interval(double.Min(Y.T0, other.Y.T0), double.Max(Y.T1, other.Y.T1)));

    internal double Support(Vector2d axis) => double.Max(X.T0 * axis.X, X.T1 * axis.X) + double.Max(Y.T0 * axis.Y, Y.T1 * axis.Y);

    internal Interval Project(Vector2d axis) => new(-Support(-axis), Support(axis));

    internal double Depth(Vector2d at) => double.Min(double.Min(at.X - X.T0, X.T1 - at.X), double.Min(at.Y - Y.T0, Y.T1 - at.Y));

    internal double Overlap(Box2d other)
        => double.Max(0d, double.Min(X.T1, other.X.T1) - double.Max(X.T0, other.X.T0)) * double.Max(0d, double.Min(Y.T1, other.Y.T1) - double.Max(Y.T0, other.Y.T0));

    internal double Crossing(Vector2d start, Vector2d toward) {
        Box2d box = this;
        return (from atX in Slab(start.X, toward.X, X)
                from atY in Slab(start.Y, toward.Y, box.Y)
                let enter = double.Max(0d, double.Max(atX.T0, atY.T0))
                let exit = double.Min(1d, double.Min(atX.T1, atY.T1))
                where enter <= exit
                select box.Depth(start + toward * double.Lerp(enter, exit, 0.5d))).IfNone(0d);
    }

    internal Seq<(Vector2d From, Vector2d To)> Edges
        => Seq((From: new Vector2d(X.T0, Y.T0), To: new Vector2d(X.T1, Y.T0)), (From: new Vector2d(X.T1, Y.T0), To: new Vector2d(X.T1, Y.T1)),
            (From: new Vector2d(X.T1, Y.T1), To: new Vector2d(X.T0, Y.T1)), (From: new Vector2d(X.T0, Y.T1), To: new Vector2d(X.T0, Y.T0)));

    internal static Option<Interval> Slab(double start, double direction, Interval range)
        => direction is 0d
            ? Conversions.Present(start >= range.T0 && start <= range.T1, new Interval(0d, 1d))
            : Some(direction > 0d
                ? new Interval((range.T0 - start) / direction, (range.T1 - start) / direction)
                : new Interval((range.T1 - start) / direction, (range.T0 - start) / direction));
}

internal sealed class LensOutline {
    private const double Subpixel = 0.25d;

    private static readonly ConditionalWeakTable<Curve, ICache<(uint Crc0, uint Crc1, double Pixels), Option<LensOutline>>> s_traced = [];

    private readonly Seq<Vector2d> _corners;
    private readonly Seq<(Vector2d From, Vector2d Along)> _edges;

    private LensOutline(Seq<Vector2d> corners, Seq<(Vector2d From, Vector2d Along)> edges, Box2d bounds)
        => (_corners, _edges, Bounds) = (corners, edges, bounds);

    internal Box2d Bounds { get; }

    internal static Option<LensOutline> Of(Seq<Vector2d> corners) {
        Seq<Vector2d> points = corners.Strict();
        Seq<(Vector2d From, Vector2d Along)> edges = points.Zip(points.Tail + points.Take(1))
            .Map(static edge => (From: edge.First, Along: edge.Second - edge.First)).Filter(static edge => edge.Along.SquareLength > 0d).Strict();
        return points.Count >= 3 && edges.Count >= 3 && points.ForAll(static corner => corner.IsValid && double.Abs(corner.X) <= 1d && double.Abs(corner.Y) <= 1d)
            ? Some(new LensOutline(points, edges, Box2d.Spanning(points))).Filter(static outline => outline.Signed(Vector2d.Zero) > 0d)
            : None;
    }

    internal static Option<LensOutline> Of(Curve clip, double pixels)
        => clip is { Disposed: false, IsValid: true, IsClosed: true } && pixels is > 0d and < double.PositiveInfinity && clip.IsInPlane(Plane.WorldXY)
            ? Cached(clip, pixels)
            : None;

    private static Option<LensOutline> Cached(Curve clip, double pixels) {
        ICache<(uint Crc0, uint Crc1, double Pixels), Option<LensOutline>> cache = s_traced.GetOrAdd(clip, static _ =>
            new ConcurrentLruBuilder<(uint Crc0, uint Crc1, double Pixels), Option<LensOutline>>().WithCapacity(8).Build());
        (uint, uint, double) key = (clip.DataCRC(0u), clip.DataCRC(1u), double.Round(pixels, 2, MidpointRounding.ToEven));
        return cache.TryGet(key, out Option<LensOutline> hit) ? hit : Stored();

        Option<LensOutline> Stored() {
            Option<LensOutline> outline = Traced(clip, Subpixel / (2d * pixels))
                .Bind(static polyline => Of(toSeq(polyline).Map(static at => new Vector2d(2d * at.X - 1d, 1d - 2d * at.Y))));
            cache.AddOrUpdate(key, outline);
            return outline;
        }
    }

    private static Option<Polyline> Traced(Curve clip, double tolerance) {
        using PolylineCurve? sampled = clip.TryGetPolyline(out Polyline exact) ? null : clip.ToPolyline(tolerance, RhinoMath.DefaultAngleTolerance, 0d, 0d);
        return sampled switch {
            null when exact is not null => Some(exact),
            not null when sampled.TryGetPolyline(out Polyline traced) => Some(traced),
            _ => None,
        };
    }

    internal double Support(Vector2d axis) => _corners.Map(corner => corner * axis).Max(double.NegativeInfinity);

    internal double Reach(Vector2d direction) => ReachFrom(Vector2d.Zero, direction);

    internal double ReachFrom(Vector2d origin, Vector2d direction) => Exits(origin, direction).Min(double.PositiveInfinity) switch {
        var reach when double.IsFinite(reach) => reach,
        _ => 0d,
    };

    internal double OuterReach(Vector2d direction) => Exits(Vector2d.Zero, direction).Max(0d);

    internal double Signed(Vector2d at) {
        double distance = _edges.Map(edge => Distance(edge, at)).Min(double.PositiveInfinity);
        return _edges.Count(edge => Straddles(edge, at)) % 2 is 1 ? distance : -distance;
    }

    internal double Crossing(Vector2d from, Vector2d to) {
        Vector2d along = to - from;
        return Bounds.Crossing(from, along) > 0d ? Sampled() : 0d;

        double Sampled() {
            double nearest = along.SquareLength > 0d ? double.Clamp(-(from * along) / along.SquareLength, 0d, 1d) : 0d;
            Seq<double> stops = toSeq((Seq(0d, nearest, 1d) + Exits(from, along).Filter(static at => at < 1d)).Order()).Strict();
            return (stops + stops.Zip(stops.Tail).Map(static pair => double.Lerp(pair.First, pair.Second, 0.5d)))
                .Map(at => Signed(from + along * at))
                .Max(0d);
        }
    }

    private Seq<double> Exits(Vector2d origin, Vector2d direction) => _edges.Choose(edge => Exit(edge, origin, direction));

    private static Option<double> Exit((Vector2d From, Vector2d Along) edge, Vector2d origin, Vector2d direction) {
        Vector2d relative = edge.From - origin;
        double turn = Cross(direction, edge.Along);
        double reach = Cross(relative, edge.Along) / turn;
        double share = Cross(relative, direction) / turn;
        return Conversions.Present(turn is not 0d && reach > 0d && share is >= 0d and <= 1d, reach);
    }

    private static double Distance((Vector2d From, Vector2d Along) edge, Vector2d at) {
        double nearest = double.Clamp((at - edge.From) * edge.Along / edge.Along.SquareLength, 0d, 1d);
        Vector2d offset = at - (edge.From + edge.Along * nearest);
        return double.Hypot(offset.X, offset.Y);
    }

    private static bool Straddles((Vector2d From, Vector2d Along) edge, Vector2d at)
        => (edge.From.Y > at.Y) != (edge.From.Y + edge.Along.Y > at.Y)
            && at.X < edge.From.X + (at.Y - edge.From.Y) * edge.Along.X / edge.Along.Y;

    private static double Cross(Vector2d first, Vector2d second) => first.X * second.Y - first.Y * second.X;
}

internal sealed record DetailFootprint(double Radius, Option<LensOutline> Outline, Box2d Caption) {
    internal Box2d Body => Outline.Map(outline => outline.Bounds.Scaled(Radius)).IfNone(() => Box2d.Around(Radius));

    internal Box2d Extent => Body.Union(Caption);

    internal Seq<Box2d> Boxes => Caption.IsEmpty ? [Body] : [Body, Caption];

    internal double Support(Vector2d axis)
        => double.Max(Outline.Map(outline => Radius * outline.Support(axis)).IfNone(Radius * double.Hypot(axis.X, axis.Y)),
            Caption.IsEmpty ? double.NegativeInfinity : Caption.Support(axis));

    internal double Reach(Vector2d direction) => Outline.Map(outline => Radius * outline.Reach(direction)).IfNone(Radius);

    internal double OuterReach(Vector2d direction) => Outline.Map(outline => Radius * outline.OuterReach(direction)).IfNone(Radius);

    internal double Depth(Vector2d at)
        => double.Max(Outline.Map(outline => Radius * outline.Signed(at / Radius)).IfNone(Radius - double.Hypot(at.X, at.Y)),
            Caption.IsEmpty ? double.NegativeInfinity : Caption.Depth(at));

    internal double Crossing(Vector2d from, Vector2d to) {
        Vector2d along = to - from;
        double nearest = along.SquareLength > 0d ? double.Clamp(-(from * along) / along.SquareLength, 0d, 1d) : 0d;
        double body = Outline.Match(
            Some: outline => Radius * outline.Crossing(from / Radius, to / Radius),
            None: () => double.Max(0d, Radius - double.Hypot(from.X + along.X * nearest, from.Y + along.Y * nearest)));
        return double.Max(body, Caption.IsEmpty ? 0d : Caption.Crossing(from, along));
    }
}

internal sealed record DetailField(DetailFootprint Footprint, Box2d Room, double Margin) {
    private readonly record struct Standing(bool Encroaches, bool Overlaps, bool Crosses, bool Crowded, bool Trails, double Cost) {
        internal (bool, bool, bool, bool, bool) Tier => (Encroaches, Overlaps, Crosses, Crowded, Trails);
    }

    internal Seq<(Vector2d From, Vector2d To)> Obstacles { get; init; }
    internal Seq<Vector2d> Protected { get; init; }
    internal Seq<Vector2d> Clear { get; init; }
    internal Seq<Box2d> Reserved { get; init; }
    internal Option<Vector2d> Toward { get; init; }

    internal Option<Box2d> Bounds {
        get {
            Box2d extent = Footprint.Extent;
            Interval across = new(Room.X.T0 + Margin - extent.X.T0, Room.X.T1 - Margin - extent.X.T1);
            Interval up = new(Room.Y.T0 + Margin - extent.Y.T0, Room.Y.T1 - Margin - extent.Y.T1);
            return Conversions.Present(across.T0 <= across.T1 && up.T0 <= up.T1, new Box2d(across, up));
        }
    }

    internal Option<Vector2d> Sited(Seq<Vector2d> sites, Option<Vector2d> prior, double hold) {
        return Bounds.Bind(Chosen);

        Option<Vector2d> Chosen(Box2d bounds) {
            Vector2d Clamped(Vector2d site) => bounds.Clamp(site);
            bool Admitted(Vector2d site) => Protected.ForAll(point => Footprint.Depth(point - site) < 0d);
            Option<(Vector2d At, Standing Score)> held = prior.Filter(static site => site.IsValid).Map(Clamped).Filter(Admitted)
                .Map(site => (At: site, Score: Scored(site)));
            Seq<(Vector2d At, Standing Score)> ranked = (sites + Toward.Map(Around).IfNone([])).Map(Clamped).Distinct().Filter(Admitted)
                .Map(site => (At: site, Score: Scored(site))) + held.ToSeq();
            return toSeq(ranked.OrderBy(static entry => entry.Score.Tier).ThenBy(static entry => entry.Score.Cost).Take(1)).Head
                .Map(best => held.Filter(kept => kept.Score.Tier == best.Score.Tier && kept.Score.Cost <= best.Score.Cost + hold).IfNone(best).At);
        }
    }

    private Seq<Vector2d> Around(Vector2d axis) {
        Seq<(Vector2d From, Vector2d To)> barriers = (Obstacles + Reserved.Bind(static box => box.Edges)).Strict();
        Seq<(Vector2d From, Vector2d To)> kept = Clear.Map(static point => (From: point, To: point)).Strict();
        Vector2d side = new(-axis.Y, axis.X);
        Vector2d left = (axis + side) / double.Sqrt(2d);
        Vector2d right = (axis - side) / double.Sqrt(2d);
        return Seq(axis, left, right, side, -side, -right, -left, -axis).Bind(toward => Along(toward, kept, barriers));
    }

    private Seq<Vector2d> Along(Vector2d axis, Seq<(Vector2d From, Vector2d To)> kept, Seq<(Vector2d From, Vector2d To)> barriers) {
        Vector2d side = new(-axis.Y, axis.X);
        (double left, double right) = (Footprint.Support(-side) + Margin, Footprint.Support(side) + Margin);
        double back = Footprint.Support(-axis) + Margin;
        Seq<double> lanes = (Seq(0d, left, -right) + Reserved.Bind(reserved => {
            Interval span = reserved.Project(side);
            return Seq(span.T0 - right, span.T1 + left);
        })).Distinct();
        return lanes.Bind(across => {
            Interval band = new(across - left, across + right);
            double near = back + Farthest(kept, axis, side, band);
            double far = double.Max(near, back + Farthest(barriers, axis, side, band));
            return Seq(axis * near + side * across, axis * far + side * across);
        });
    }

    private static double Farthest(Seq<(Vector2d From, Vector2d To)> segments, Vector2d axis, Vector2d side, Interval band)
        => segments.Choose(segment => Box2d.Slab(segment.From * side, (segment.To - segment.From) * side, band)
                .Map(static span => new Interval(double.Max(0d, span.T0), double.Min(1d, span.T1)))
                .Filter(static span => span.T0 <= span.T1)
                .Map(span => double.Max((segment.From + (segment.To - segment.From) * span.T0) * axis, (segment.From + (segment.To - segment.From) * span.T1) * axis)))
            .Max(0d);

    private Standing Scored(Vector2d site) {
        Seq<Box2d> placed = Footprint.Boxes.Map(own => own.Shifted(site)).Strict();
        double Overlap(Box2d reserved) => placed.Sum(own => own.Overlap(reserved));
        double encroached = Clear.Map(point => double.Max(0d, Margin + Footprint.Depth(point - site))).Max(0d);
        double overlapped = Reserved.Sum(Overlap);
        double crowded = Margin > 0d
            ? double.Max(0d, Reserved.Sum(reserved => Overlap(reserved.Inflated(Margin))) - overlapped)
            : 0d;
        double crossed = Obstacles.Map(segment => Footprint.Crossing(segment.From - site, segment.To - site)).Max(0d);
        double length = double.Hypot(site.X, site.Y);
        double turned = Toward.Map(axis => (1d - (length > 0d ? site / length * axis : 0d)) * (Footprint.Support(axis) + Footprint.Support(-axis)) / 2d)
            .IfNone(0d);
        return new Standing(encroached > 0d, overlapped > 0d, crossed > 0d, crowded > 0d, Toward.Exists(axis => axis * site < Footprint.Support(-axis)),
            encroached + double.Sqrt(overlapped) + double.Sqrt(crowded) + crossed + turned + length);
    }
}
