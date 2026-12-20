using Rasm.RhinoCommon.Widgets.Drawing;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using Rhino;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Details;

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

    internal Option<Vector2d> Axis => from direction in Toward.Filter(static direction => direction.IsValid)
                                      let length = direction.Length
                                      where length is > 0d and < double.PositiveInfinity
                                      select direction / length;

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
        return (from across in Slab(start.X, toward.X, X)
                from up in Slab(start.Y, toward.Y, Y, across)
                select box.Depth(start + toward * up.Mid)).IfNone(0d);
    }

    internal Seq<(Vector2d From, Vector2d To)> Edges
        => Seq((From: new Vector2d(X.T0, Y.T0), To: new Vector2d(X.T1, Y.T0)), (From: new Vector2d(X.T1, Y.T0), To: new Vector2d(X.T1, Y.T1)),
            (From: new Vector2d(X.T1, Y.T1), To: new Vector2d(X.T0, Y.T1)), (From: new Vector2d(X.T0, Y.T1), To: new Vector2d(X.T0, Y.T0)));

    internal static Option<Interval> Slab(double start, double direction, Interval range)
        => Slab(start, direction, range, new Interval(0d, 1d));

    private static Option<Interval> Slab(double start, double direction, Interval range, Interval domain) {
        double first = (range.T0 - start) / direction;
        double last = (range.T1 - start) / direction;
        double enter = double.Max(domain.T0, double.Min(first, last));
        double exit = double.Min(domain.T1, double.Max(first, last));
        return direction is 0d ? Conversions.Present(range.IncludesParameter(start), domain) : Conversions.Present(enter <= exit, new Interval(enter, exit));
    }
}

internal sealed class LensOutline {
    private const double Subpixel = 0.25d;

    private static readonly ConditionalWeakTable<Curve, ICache<(uint Crc0, uint Crc1, double Pixels), Option<LensOutline>>> s_traced = [];

    private readonly Seq<(Vector2d From, Vector2d Along)> _edges;

    private LensOutline(Seq<(Vector2d From, Vector2d Along)> edges)
        => (_edges, Bounds) = (edges, Box2d.Spanning(edges.Map(static edge => edge.From)));

    internal Box2d Bounds { get; }

    internal static Option<LensOutline> Of(Seq<Vector2d> corners)
        => corners.Head.Filter(_ => corners.ForAll(static at => at.IsValid && double.Abs(at.X) <= 1d && double.Abs(at.Y) <= 1d))
            .Map(first => corners.Zip(corners.Tail.Add(first)).Map(static edge => (From: edge.First, Along: edge.Second - edge.First))
                .Filter(static edge => edge.Along.SquareLength > 0d).Strict())
            .Filter(static edges => edges.Count >= 3).Map(static edges => new LensOutline(edges)).Filter(static outline => outline.Signed(Vector2d.Zero) > 0d);

    internal static Option<LensOutline> Of(Curve clip, double pixels)
        => clip is { Disposed: false, IsValid: true, IsClosed: true } && pixels is > 0d and < double.PositiveInfinity && clip.IsInPlane(Plane.WorldXY)
            ? Cached(clip, pixels)
            : None;

    private static Option<LensOutline> Cached(Curve clip, double pixels) {
        ICache<(uint Crc0, uint Crc1, double Pixels), Option<LensOutline>> cache = s_traced.GetOrAdd(clip, static _ =>
            new ConcurrentLruBuilder<(uint Crc0, uint Crc1, double Pixels), Option<LensOutline>>().WithCapacity(8).Build());
        return cache.GetOrAdd((clip.DataCRC(0u), clip.DataCRC(1u), double.Round(pixels, 2, MidpointRounding.ToEven)),
            static (_, source) => Traced(source.Clip, Subpixel / (2d * source.Pixels))
                .Bind(static polyline => Of(toSeq(polyline).Map(static at => new Vector2d(2d * at.X - 1d, 1d - 2d * at.Y)))),
            (Clip: clip, Pixels: pixels));
    }

    private static Option<Polyline> Traced(Curve clip, double tolerance) {
        using PolylineCurve? sampled = clip.TryGetPolyline(out Polyline exact) ? null : clip.ToPolyline(tolerance, RhinoMath.DefaultAngleTolerance, 0d, 0d);
        return sampled switch {
            null when exact is not null => Some(exact),
            not null when sampled.TryGetPolyline(out Polyline traced) => Some(traced),
            _ => None,
        };
    }

    internal double Support(Vector2d axis) => _edges.Map(edge => edge.From * axis).Max(double.NegativeInfinity);

    internal double Reach(Vector2d direction) => ReachFrom(Vector2d.Zero, direction);

    internal double ReachFrom(Vector2d origin, Vector2d direction) => Exits(origin, direction).Min(double.PositiveInfinity) switch {
        var reach when double.IsFinite(reach) => reach,
        _ => 0d,
    };

    internal double Signed(Vector2d at) {
        (double magnitude, bool inside) = _edges.Fold((Magnitude: double.PositiveInfinity, Inside: false), (held, edge) =>
            (double.Min(held.Magnitude, Distance(edge, at)), held.Inside ^ Straddles(edge, at)));
        return inside ? magnitude : -magnitude;
    }

    internal double Crossing(Vector2d from, Vector2d to) {
        Vector2d along = to - from;
        return Bounds.Crossing(from, along) > 0d ? Sampled() : 0d;

        double Sampled() {
            double nearest = Nearest(from, along);
            Seq<double> stops = toSeq((Seq(0d, nearest, 1d) + Exits(from, along).Filter(static at => at < 1d)).Order()).Strict();
            return (stops + stops.Zip(stops.Tail).Map(static pair => double.Lerp(pair.First, pair.Second, 0.5d)))
                .Map(at => Signed(from + along * at))
                .Max(0d);
        }
    }

    internal bool Contains(Seq<Vector2d> perimeter, double clearance)
        => perimeter.ForAll(point => Signed(point) >= clearance) && perimeter.Head.ForAll(first => perimeter.Zip(perimeter.Tail.Add(first))
            .ForAll(edge => !Exits(edge.First, edge.Second - edge.First).Exists(static at => at < 1d)));

    private Seq<double> Exits(Vector2d origin, Vector2d direction) => _edges.Choose(edge => Exit(edge, origin, direction));

    private static Option<double> Exit((Vector2d From, Vector2d Along) edge, Vector2d origin, Vector2d direction) {
        Vector2d relative = edge.From - origin;
        double turn = Cross(direction, edge.Along);
        double reach = Cross(relative, edge.Along) / turn;
        double share = Cross(relative, direction) / turn;
        return Conversions.Present(turn is not 0d && reach > 0d && share is >= 0d and <= 1d, reach);
    }

    private static double Distance((Vector2d From, Vector2d Along) edge, Vector2d at) {
        double nearest = Nearest(edge.From - at, edge.Along);
        Vector2d offset = at - (edge.From + edge.Along * nearest);
        return double.Hypot(offset.X, offset.Y);
    }

    private static bool Straddles((Vector2d From, Vector2d Along) edge, Vector2d at)
        => (edge.From.Y > at.Y) != (edge.From.Y + edge.Along.Y > at.Y)
            && at.X < edge.From.X + (at.Y - edge.From.Y) * edge.Along.X / edge.Along.Y;

    internal static double Nearest(Vector2d from, Vector2d along)
        => along.SquareLength > 0d ? double.Clamp(-(from * along) / along.SquareLength, 0d, 1d) : 0d;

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

    internal double Depth(Vector2d at)
        => double.Max(Outline.Map(outline => Radius * outline.Signed(at / Radius)).IfNone(Radius - double.Hypot(at.X, at.Y)),
            Caption.IsEmpty ? double.NegativeInfinity : Caption.Depth(at));

    internal double Crossing(Vector2d from, Vector2d to) {
        Vector2d along = to - from;
        double nearest = LensOutline.Nearest(from, along);
        double body = Outline.Match(
            Some: outline => Radius * outline.Crossing(from / Radius, to / Radius),
            None: () => double.Max(0d, Radius - double.Hypot(from.X + along.X * nearest, from.Y + along.Y * nearest)));
        return double.Max(body, Caption.IsEmpty ? 0d : Caption.Crossing(from, along));
    }
}

internal sealed record DetailField(DetailFootprint Footprint, Box2d Room, double Margin) {
    private readonly record struct Standing(bool Encroaches, bool Overlaps, bool Crosses, bool Crowded, bool Trails, double Cost) {
        internal (bool, bool, bool, bool, bool) Tier => (Encroaches, Overlaps, Trails, Crosses, Crowded);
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
            return Ranked.First(ranked, static entry => (entry.Score.Tier, entry.Score.Cost))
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
        => segments.Choose(segment => {
            Vector2d direction = segment.To - segment.From;
            double front = direction * axis;
            return Box2d.Slab(segment.From * side, direction * side, band).Map(span => segment.From * axis + front * (front > 0d ? span.T1 : span.T0));
        }).Max(0d);

    private Standing Scored(Vector2d site) {
        Seq<Box2d> placed = Footprint.Boxes.Map(own => own.Shifted(site)).Strict();
        double Overlap(Box2d reserved) => placed.Sum(own => own.Overlap(reserved));
        double encroached = Clear.Map(point => double.Max(0d, Margin + Footprint.Depth(point - site))).Max(0d);
        (double overlapped, double bordered) = Reserved.Fold((Body: 0d, Border: 0d), (total, box) =>
            (total.Body + Overlap(box), total.Border + (Margin > 0d ? Overlap(box.Inflated(Margin)) : 0d)));
        double crowded = double.Max(0d, bordered - overlapped);
        double crossed = Obstacles.Map(segment => Footprint.Crossing(segment.From - site, segment.To - site)).Max(0d);
        double length = double.Hypot(site.X, site.Y);
        double turned = Toward.Map(axis => (1d - (length > 0d ? site / length * axis : 0d)) * (Footprint.Support(axis) + Footprint.Support(-axis)) / 2d)
            .IfNone(0d);
        return new Standing(encroached > 0d, overlapped > 0d, crossed > 0d, crowded > 0d, Toward.Exists(axis => axis * site < Footprint.Support(-axis)),
            encroached + double.Sqrt(overlapped) + double.Sqrt(crowded) + crossed + turned + length);
    }
}

internal static class Ranked {
    internal static Option<T> First<T, TOrder>(Seq<T> rows, Func<T, TOrder> order) where T : notnull
        => rows.Map(row => (Row: Some(row), Rank: order(row))).AsEnumerable().DefaultIfEmpty().MinBy(static row => row.Rank).Row;
}
