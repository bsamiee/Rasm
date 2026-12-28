using System.ComponentModel;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Layout;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Callouts;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CalloutSiting {
    public Seq<Point3d> Avoid { get; init; }
    public Seq<Seq<Point3d>> Outlines { get; init; }
    public Seq<Point2d> KeepClear { get; init; }
    public Seq<(Point2d From, Point2d To)> KeepClearLines { get; init; }
    public Seq<SKRect> Reserved { get; init; }
    public Seq<Vector2d> Sites { get; init; } = [Vector2d.Zero];
    public Option<Vector2d> Toward { get; init; }
    public int Directions { get; init; } = 8;
    public Seq<StyleLength> Gaps { get; init; }
    public StyleLength Clearance { get; init; } = Gap.Row;
    public StyleLength Hold { get; init; } = Gap.Group;
    public TimingCurve Glide { get; init; } = WidgetStyleSheet.ValueTransition;

    internal Option<Vector2d> Axis => from direction in Toward.Filter(static direction => direction.IsValid)
                                      let length = CalloutSite.Length(direction)
                                      where length is > 0d and < double.PositiveInfinity
                                      select direction / length;

    internal Seq<Vector2d> Seats => Sites.Filter(static site => site.IsValid).Strict();

    public Fin<Option<CalloutPlacement>> Place<TState>(WidgetState<TState> widget, RhinoViewport viewport, CalloutViewport screen, Key slot, Point3d source,
        SKRect ink, Seq<SKRect> occupied = default) where TState : notnull
        => !widget.Presence.Visible || ink.IsEmpty ? Option<CalloutPlacement>.None
            : from theme in widget.Theme.ToFin(Fault.Of(RhinoReason.Missing, typeof(SolvedTheme)))
              let view = screen.Scaled(widget.Presence.EffectiveScale)
              let box = new Box2d(new Interval(ink.Left, ink.Right), new Interval(-ink.Bottom, -ink.Top))
              let key = MotionKey(view.Id, slot)
              from placed in (from origin in view.ProjectVisible(source).Filter(_ => view.Id == viewport.Id)
                              let field = Field(view, theme, origin, new CalloutFootprint(0d, None, box), occupied, [])
                              from target in field.Sited(Seats, widget.Destination<CalloutSite>(key).Map(static at => at.Offset), theme.Points(Hold))
                              let site = widget.Sample(key, new CalloutSite(target), Glide, accepts: at => field.Admits(at.Offset)).Value.Offset
                              select Placed(viewport, view, slot, source, origin, field, site, target, [])).Traverse(identity).As()
              select placed;

    internal static Key MotionKey(Guid viewport, Key slot) => new Key.Named(viewport.ToString()).Under(slot);

    internal CalloutField Field(CalloutViewport screen, SolvedTheme theme, Point2d origin, CalloutFootprint footprint, Seq<SKRect> occupied,
        Seq<(Point2d From, Point2d To)> leaders, double leaderRadius = 0d) {
        Vector2d Local(Point2d at) => screen.Local(origin, at);
        Option<Vector2d> axis = Axis;
        Box2d room = screen.Room(origin);
        Seq<(Vector2d From, Vector2d To)> visible = (Avoid.Choose(screen.ProjectVisible).Map(static at => (From: at, To: at)) + Outlines.Bind(screen.Contour))
            .Choose(segment => {
                Vector2d from = Local(segment.From);
                Vector2d along = Local(segment.To) - from;
                return room.Clip(from, along).Map(span => (From: from + along * span.T0, To: from + along * span.T1));
            }).Strict();
        return new CalloutField(footprint, room, theme.Points(Clearance), visible) {
            Protected = (KeepClear.Filter(static point => point.IsValid).Map(Local) + axis.Map(static _ => Vector2d.Zero).ToSeq()).Distinct().Strict(),
            LeaderRadius = double.Max(leaderRadius, 0.5d / screen.Dpi),
            ProtectedLines = (KeepClearLines + leaders).Filter(static line => line.From.IsValid && line.To.IsValid)
                .Map(segment => (From: Local(segment.From), To: Local(segment.To))).Strict(),
            Reserved = Reserved.Map(box => screen.Local(origin, box)).Filter(static box => !box.IsEmpty).Strict(),
            Occupied = occupied.Map(box => screen.Local(origin, box)).Filter(static box => !box.IsEmpty).Strict(),
            Toward = axis, Directions = int.Max(0, Directions),
            Gaps = Gaps.Map(gap => (double)theme.Points(gap)).Filter(static gap => gap >= 0d && double.IsFinite(gap)).Distinct().Strict(),
        };
    }

    internal static Fin<CalloutPlacement> Placed(RhinoViewport viewport, CalloutViewport screen, Key slot, Point3d source, Point2d origin,
        CalloutField field, Vector2d site, Vector2d target, Seq<Vector2d> leader) {
        Seq<SKRect> BoundsAt(Vector2d at) => field.Footprint.Boxes.Map(box => screen.ClientBounds(origin, box.Shifted(at))).Strict();
        Point2d client = screen.Client(origin, site);
        Seq<SKRect> occupied = BoundsAt(site);
        return screen.Unproject(viewport, client, new Plane(source, screen.Forward)).ToFin(Fault.Of(RhinoReason.Unavailable, (viewport.Id, source)))
            .Map(at => new CalloutPlacement(screen.Id, slot, at, client, screen.Dpi, occupied, site == target ? occupied : BoundsAt(target)) {
                Leader = leader.Zip(leader.Skip(1)).Map(pair => (screen.Client(origin, pair.First), screen.Client(origin, pair.Second))).Strict(),
            });
    }
}

public sealed record CalloutPlacement(Guid Viewport, Key Slot, Point3d Anchor, Point2d Client, double PixelsPerPoint, Seq<SKRect> Occupied, Seq<SKRect> Destination) {
    public Widget Widget { get; init; } = Widget.Empty;
    public Seq<(Point2d From, Point2d To)> Leader { get; init; }

    public Widget Place(Widget local) => local.In(new PartFrame.Facing(Anchor)).In(Slot).In(Viewport);
}

internal readonly record struct CalloutSite(Vector2d Offset) : IInterpolated<CalloutSite> {
    public Option<CalloutSite> Toward(CalloutSite to, float progress)
        => float.IsFinite(progress) ? Some(new CalloutSite(Offset + (to.Offset - Offset) * progress)) : None;

    public float Distance(CalloutSite to) => (float)Length(to.Offset - Offset);

    internal static double Length(Vector2d offset) => double.Hypot(offset.X, offset.Y);
}

internal readonly record struct Box2d(Interval X, Interval Y) {
    internal static Box2d Around(double radius) => new(new Interval(-radius, radius), new Interval(-radius, radius));

    internal static Box2d Spanning(Seq<Vector2d> corners)
        => corners.Fold(new Box2d(new Interval(double.PositiveInfinity, double.NegativeInfinity), new Interval(double.PositiveInfinity, double.NegativeInfinity)),
            static (box, corner) => new(
                new Interval(double.Min(box.X.T0, corner.X), double.Max(box.X.T1, corner.X)),
                new Interval(double.Min(box.Y.T0, corner.Y), double.Max(box.Y.T1, corner.Y))));

    internal bool IsEmpty => !(X.T1 > X.T0 && Y.T1 > Y.T0);

    internal SKRect Enclosure => new(float.BitDecrement((float)X.T0), float.BitDecrement((float)Y.T0),
        float.BitIncrement((float)X.T1), float.BitIncrement((float)Y.T1));

    internal Seq<(Vector2d From, Vector2d To)> Edges
        => Seq((From: new Vector2d(X.T0, Y.T0), To: new Vector2d(X.T1, Y.T0)), (From: new Vector2d(X.T1, Y.T0), To: new Vector2d(X.T1, Y.T1)),
            (From: new Vector2d(X.T1, Y.T1), To: new Vector2d(X.T0, Y.T1)), (From: new Vector2d(X.T0, Y.T1), To: new Vector2d(X.T0, Y.T0)));

    internal bool Includes(Vector2d point) => X.IncludesParameter(point.X) && Y.IncludesParameter(point.Y);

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

    internal Option<Interval> Clip(Vector2d start, Vector2d toward, Interval? domain = null) {
        Interval y = Y;
        return Slab(start.X, toward.X, X, domain ?? new Interval(0d, 1d)).Bind(across => Slab(start.Y, toward.Y, y, across));
    }

    internal double Crossing(Vector2d start, Vector2d toward) {
        Box2d box = this;
        return Clip(start, toward).Map(span => box.Depth(start + toward * span.Mid)).IfNone(0d);
    }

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
    private static readonly ConditionalWeakTable<Curve, ICache<(uint Crc0, uint Crc1, double Pixels), Option<LensOutline>>> s_traced = [];

    private readonly Seq<(Vector2d From, Vector2d Along)> _edges;

    private LensOutline(Seq<(Vector2d From, Vector2d Along)> edges)
        => (_edges, Bounds) = (edges, Box2d.Spanning(edges.Map(static edge => edge.From)));

    internal Box2d Bounds { get; }

    internal Seq<Vector2d> Vertices => _edges.Map(static edge => edge.From);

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
        return cache.GetOrAdd((clip.DataCRC(0u), clip.DataCRC(1u), double.Ceiling(pixels)),
            static (key, curve) => Traced(curve, CalloutMark.PixelTolerance / (2d * key.Pixels))
                .Bind(static polyline => Of(toSeq(polyline).Map(static at => new Vector2d(2d * at.X - 1d, 1d - 2d * at.Y)))),
            clip);
    }

    private static Option<Polyline> Traced(Curve clip, double tolerance) {
        using PolylineCurve? sampled = clip.TryGetPolyline(out Polyline exact) ? null : clip.ToPolyline(tolerance, RhinoMath.DefaultAngleTolerance, 0d, 0d);
        return sampled switch {
            null when exact is not null => Some(exact),
            not null when sampled.TryGetPolyline(out Polyline traced) => Some(traced),
            _ => None,
        };
    }

    internal double Support(Vector2d axis) => Vertices.Map(point => point * axis).Max(double.NegativeInfinity);

    internal double Reach(Vector2d direction, bool outermost = false) {
        Seq<double> hits = Exits(Vector2d.Zero, direction);
        return outermost ? hits.Max(0d) : hits.Min(double.PositiveInfinity) switch {
            var reach when double.IsFinite(reach) => reach,
            _ => 0d,
        };
    }

    internal double Signed(Vector2d at) {
        (double magnitude, bool inside) = _edges.Fold((Magnitude: double.PositiveInfinity, Inside: false), (held, edge) =>
            (double.Min(held.Magnitude, Distance(edge, at)), held.Inside ^ Straddles(edge, at)));
        return inside ? magnitude : -magnitude;
    }

    internal double Crossing(Vector2d from, Vector2d to, double margin = 0d) {
        Vector2d along = to - from;
        return Bounds.Inflated(margin).Crossing(from, along) > 0d ? Sampled() : 0d;

        double Sampled() {
            double nearest = Nearest(from, along);
            Seq<double> stops = toSeq((Seq(0d, nearest, 1d) + Exits(from, along).Filter(static at => at < 1d)).Order()).Strict();
            double depth = (stops + stops.Zip(stops.Tail).Map(static pair => double.Lerp(pair.First, pair.Second, 0.5d)))
                .Map(at => Signed(from + along * at)).Max(0d);
            return depth > 0d || margin <= 0d ? depth + margin : margin - _edges.Map(edge => Separation(from, along, edge.From, edge.Along)).Min(margin);
        }
    }

    internal bool Overlaps(Box2d area)
        => Bounds.Overlap(area) > 0d && (area.Edges.Exists(edge => Signed(edge.From) > 0d)
            || Signed(new Vector2d(area.X.Mid, area.Y.Mid)) > 0d
            || _edges.Exists(edge => area.Crossing(edge.From, edge.Along) > 0d));

    internal double BoxScale(Vector2d origin, Vector2d across, Vector2d up, double clearance) {
        Vector2d x = across / across.SquareLength;
        Vector2d y = up / up.SquareLength;
        Vector2d margin = new(clearance * CalloutSite.Length(x), clearance * CalloutSite.Length(y));
        return _edges.Map(edge => Contact(Coordinates(edge.From - origin), Coordinates(edge.Along), margin)).Min(1d);

        Vector2d Coordinates(Vector2d point) => new(point * x, point * y);
    }

    private static double Contact(Vector2d from, Vector2d step, Vector2d margin) {
        double difference = margin.X - margin.Y;
        Seq<double> stations = [0d, 1d, -from.X / step.X, -from.Y / step.Y,
            (difference - from.X + from.Y) / (step.X - step.Y), (difference - from.X - from.Y) / (step.X + step.Y),
            (-difference - from.X + from.Y) / (step.X - step.Y), (-difference - from.X - from.Y) / (step.X + step.Y)];
        return stations.Filter(static at => at is >= 0d and <= 1d).Map(at => from + at * step)
            .Map(point => double.Max(0d, double.Max(double.Abs(point.X) - margin.X, double.Abs(point.Y) - margin.Y))).Min(1d);
    }

    private Seq<double> Exits(Vector2d origin, Vector2d direction)
        => _edges.Choose(edge => Intersection(origin, direction, edge.From, edge.Along)).Filter(static reach => reach > 0d);

    private static Option<double> Intersection(Vector2d origin, Vector2d direction, Vector2d from, Vector2d along) {
        Vector2d relative = from - origin;
        double turn = Cross(direction, along);
        double reach = Cross(relative, along) / turn;
        double share = Cross(relative, direction) / turn;
        return Conversions.Present(turn is not 0d && share is >= 0d and <= 1d, reach);
    }

    internal static double Separation(Vector2d origin, Vector2d direction, Vector2d from, Vector2d along)
        => Intersection(origin, direction, from, along).Exists(static distance => distance is >= 0d and <= 1d) ? 0d
            : double.Min(double.Min(Distance((origin, direction), from), Distance((origin, direction), from + along)),
                double.Min(Distance((from, along), origin), Distance((from, along), origin + direction)));

    private static double Distance((Vector2d From, Vector2d Along) edge, Vector2d at) {
        double nearest = Nearest(edge.From - at, edge.Along);
        return CalloutSite.Length(at - (edge.From + edge.Along * nearest));
    }

    private static bool Straddles((Vector2d From, Vector2d Along) edge, Vector2d at)
        => (edge.From.Y > at.Y) != (edge.From.Y + edge.Along.Y > at.Y)
            && at.X < edge.From.X + (at.Y - edge.From.Y) * edge.Along.X / edge.Along.Y;

    internal static double Nearest(Vector2d from, Vector2d along)
        => along.SquareLength > 0d ? double.Clamp(-(from * along) / along.SquareLength, 0d, 1d) : 0d;

    private static double Cross(Vector2d first, Vector2d second) => first.X * second.Y - first.Y * second.X;
}

internal sealed record CalloutFootprint(double Radius, Option<LensOutline> Outline, Box2d Caption) {
    internal Box2d Body => Outline.Map(outline => outline.Bounds.Scaled(Radius)).IfNone(() => Box2d.Around(Radius));

    internal Box2d Extent => Body.Union(Caption);

    internal Seq<Box2d> Boxes => Radius <= 0d ? [Caption] : Caption.IsEmpty ? [Body] : [Body, Caption];

    internal double Support(Vector2d axis)
        => double.Max(Radius > 0d ? Outline.Map(outline => Radius * outline.Support(axis)).IfNone(Radius * CalloutSite.Length(axis)) : double.NegativeInfinity,
            Caption.IsEmpty ? double.NegativeInfinity : Caption.Support(axis));

    internal double Reach(Vector2d direction) => Outline.Map(outline => Radius * outline.Reach(direction, outermost: true)).IfNone(Radius);

    internal double Depth(Vector2d at)
        => double.Max(Radius > 0d ? Outline.Map(outline => Radius * outline.Signed(at / Radius)).IfNone(Radius - CalloutSite.Length(at)) : double.NegativeInfinity,
            Caption.IsEmpty ? double.NegativeInfinity : Caption.Depth(at));

    internal double Crossing(Vector2d from, Vector2d to, double margin = 0d) {
        Vector2d along = to - from;
        double nearest = LensOutline.Nearest(from, along);
        double body = Radius <= 0d ? 0d : Outline.Match(
            Some: outline => Radius * outline.Crossing(from / Radius, to / Radius, margin / Radius),
            None: () => double.Max(0d, Radius + margin - CalloutSite.Length(from + along * nearest)));
        return double.Max(body, Caption.IsEmpty ? 0d : Caption.Inflated(margin).Crossing(from, along));
    }

    internal bool Overlaps(Box2d area)
        => Caption.Overlap(area) > 0d || (Body.Overlap(area) > 0d && Outline.Match(
            Some: outline => outline.Overlaps(area.Scaled(1d / Radius)),
            None: () => area.Clamp(Vector2d.Zero).SquareLength < Radius * Radius));
}

internal sealed record CalloutField(CalloutFootprint Footprint, Box2d Room, double Margin, Seq<(Vector2d From, Vector2d To)> Obstacles = default) {
    internal readonly record struct Fit(Vector2d At, Seq<Vector2d> Route,
        (bool Encroaches, bool Overlaps, bool Crosses, bool Unlinked, bool Crowded, double Direction) Tier, double Cost, double Travel);

    private readonly SpatialIndex<(Vector2d From, Vector2d To)> _obstacles = Index(Obstacles);

    public Seq<(Vector2d From, Vector2d To)> Obstacles { get; init => (field, _obstacles) = (value, Index(value)); } = Obstacles;

    private static SpatialIndex<(Vector2d From, Vector2d To)> Index(Seq<(Vector2d From, Vector2d To)> segments)
        => SpatialIndex.Of(segments.Map(static segment => (Box2d.Spanning([segment.From, segment.To]).Enclosure, segment)));

    internal Seq<(Vector2d From, Vector2d To)> ProtectedLines { get; init; }
    internal Seq<Vector2d> Protected { get; init; }
    internal Seq<Vector2d> Clear { get => field.IsEmpty ? Protected : field; init; }
    internal double LeaderRadius { get; init; }
    internal Seq<Box2d> Reserved { get; init; }
    internal Seq<Box2d> Occupied { get; init; }
    internal Option<Vector2d> Toward { get; init; }
    internal int Directions { get; init; } = 8;
    internal Seq<double> Gaps { get; init; }

    private Option<Box2d> Bounds {
        get {
            Box2d extent = Footprint.Extent;
            Box2d room = Room.Inflated(-Margin);
            Interval x = new(room.X.T0 - extent.X.T0, room.X.T1 - extent.X.T1);
            Interval y = new(room.Y.T0 - extent.Y.T0, room.Y.T1 - extent.Y.T1);
            return Conversions.Present(x.T0 <= x.T1 && y.T0 <= y.T1, new Box2d(x, y));
        }
    }

    internal bool Admits(Vector2d site) => Bounds.Exists(bounds => Admits(bounds, site));

    private bool Admits(Box2d bounds, Vector2d site)
        => site.IsValid && bounds.Includes(site) && Protected.ForAll(point => Footprint.Depth(point - site) < 0d)
            && !Occupied.Exists(other => Footprint.Overlaps(other.Shifted(-site)))
            && !ProtectedLines.Exists(line => Footprint.Crossing(line.From - site, line.To - site, LeaderRadius) > 0d);

    internal Seq<Vector2d> Lead(Vector2d site)
        => Seq(Option<Vector2d>.None, Some(new Vector2d(site.X, 0d)), Some(new Vector2d(0d, site.Y)))
            .Choose(bend => Available(site, bend)).Head.IfNone([]);

    private Option<Seq<Vector2d>> Available(Vector2d site, Option<Vector2d> bend) {
        Vector2d first = bend.IfNone(site);
        Vector2d end = site - bend.IfNone(Vector2d.Zero);
        double opening = CalloutSite.Length(first);
        double ending = CalloutSite.Length(end);
        double border = Margin + LeaderRadius;
        return from departure in Conversions.Present(opening > border && ending > 0d, first).Map(vector => vector / opening)
               let start = border + Protected.Filter(point => CalloutSite.Length(point) <= border).Map(point => point * departure).Max(0d)
               where opening > start
               let clear = departure * start
               let axis = end / ending
               let reach = Footprint.Reach(-axis)
               where reach > 0d && ending > reach + (bend.IsNone ? start : 0d)
               where bend.ForAll(at => Footprint.Crossing(clear - site, at - site, LeaderRadius) <= 0d)
               let points = Seq(clear) + bend.ToSeq() + Seq(site - axis * reach)
               where points.ForAll(Room.Inflated(-LeaderRadius).Includes) && points.Zip(points.Tail).ForAll(span => LeadsBetween(site, span.First, span.Second))
               select points;
    }

    private bool LeadsBetween(Vector2d site, Vector2d from, Vector2d to) {
        Vector2d step = to - from;
        return (Footprint.Caption.IsEmpty || Footprint.Caption.Inflated(LeaderRadius).Clip(from - site, step).IsNone)
            && !(Occupied + Reserved).Exists(box => box.Inflated(LeaderRadius).Clip(from, step).IsSome)
            && !Protected.Exists(point => point != Vector2d.Zero && CalloutSite.Length(point - from - step * LensOutline.Nearest(from - point, step)) < Margin + LeaderRadius)
            && !ProtectedLines.Exists(line => Distance(line) <= 2d * LeaderRadius)
            && !_obstacles.Query(Box2d.Spanning([from, to]).Inflated(LeaderRadius).Enclosure).Exists(line => Distance(line) <= LeaderRadius);

        double Distance((Vector2d From, Vector2d To) line) => LensOutline.Separation(from, step, line.From, line.To - line.From);
    }

    internal Option<Vector2d> Sited(Seq<Vector2d> sites, Option<Vector2d> prior, double hold)
        => Best(Fits(sites, prior, lead: false, hold), static fit => fit, hold).Map(static fit => fit.At);

    [Description("""
        The places `Best` can choose from, nearest first. Once one has no fault, none that turns farther away or costs more than it by the hold is measured,
        as an arcade gives thousands of places in every view it is seen in
        """)]
    internal Seq<Fit> Fits(Seq<Vector2d> sites, Option<Vector2d> prior, bool lead, double hold = 0d)
        => Bounds.Filter(_ => !sites.IsEmpty || Toward.IsSome).Map(bounds => {
            Seq<Vector2d> authored = sites.Map(bounds.Clamp).Distinct();
            (Seq<Fit> Fits, (double Direction, double Cost) Limit) initial = Measured(authored, ([], (double.PositiveInfinity, double.PositiveInfinity)));
            Option<Vector2d> search = Toward || Conversions.Present(double.IsPositiveInfinity(initial.Limit.Direction), new Vector2d(0d, 1d));
            Seq<Vector2d> extra = search.Map(axis => Around(axis, lead).Map(bounds.Clamp)).IfNone([]);
            return Measured((extra + prior.ToSeq()).Distinct().Filter(site => !authored.Exists(candidate => candidate == site)), initial).Fits;

            (Seq<Fit> Fits, (double Direction, double Cost) Limit) Measured(Seq<Vector2d> points, (Seq<Fit> Fits, (double Direction, double Cost) Limit) held)
                => toSeq(points.Map(site => (Site: site, Turn: Turned(site))).OrderBy(static row => (row.Turn.Direction, row.Turn.Cost))).FoldWhile(held,
                    (state, row) => !Admits(bounds, row.Site) ? state : Scored(row.Site, row.Turn, lead, prior) switch {
                        { Tier: (false, false, false, false, false, var direction) } fit when (direction, fit.Cost + hold).CompareTo(state.Limit) < 0
                            => (state.Fits.Add(fit), (direction, fit.Cost + hold)),
                        var fit => (state.Fits.Add(fit), state.Limit),
                    },
                    static step => (step.Value.Turn.Direction, step.Value.Turn.Cost).CompareTo(step.State.Limit) <= 0);
        }).IfNone([]);

    internal static Option<T> Best<T>(Seq<T> choices, Func<T, Fit> fit, double hold, Func<T, int>? preference = null) where T : notnull {
        Seq<(T Choice, Fit Fit)> ranked = choices.Map(choice => (choice, fit(choice))).Strict();
        return Ranked.First(ranked, static entry => (entry.Fit.Tier, entry.Fit.Cost)).Map(best =>
            Ranked.First(ranked.Filter(entry => entry.Fit.Tier == best.Fit.Tier && entry.Fit.Cost <= best.Fit.Cost + hold),
                entry => (entry.Fit.Travel > 0d, preference?.Invoke(entry.Choice) ?? 0, entry.Fit.Cost, entry.Fit.Travel)).IfNone(best))
            .Map(static entry => entry.Choice);
    }

    private Seq<Vector2d> Around(Vector2d axis, bool lead) {
        Seq<(Vector2d From, Vector2d To)> kept = (Clear.Map(static point => (From: point, To: point)) + ProtectedLines).Strict();
        Seq<double> gaps = Gaps.IsEmpty ? Seq(lead ? Margin + double.Max(Margin, 2d * LeaderRadius) : Margin) : Gaps;
        return toSeq(Enumerable.Range(0, int.Max(0, Directions))).Bind(index => {
            int turn = int.IsOddInteger(index) ? (index + 1) / 2 : -index / 2;
            (double sin, double cos) = double.SinCosPi(2d * turn / Directions);
            Vector2d toward = new(cos * axis.X - sin * axis.Y, sin * axis.X + cos * axis.Y);
            return Along(toward, kept, gaps);
        });
    }

    private Seq<Vector2d> Along(Vector2d axis, Seq<(Vector2d From, Vector2d To)> kept, Seq<double> gaps) {
        Vector2d side = new(-axis.Y, axis.X);
        Box2d span = new(new Interval(-Footprint.Support(-side), Footprint.Support(side)), new Interval(-Footprint.Support(-axis), Footprint.Support(axis)));
        Seq<Box2d> panels = (Reserved + Occupied).Map(box => new Box2d(box.Project(side), box.Project(axis))).Strict();
        ((Vector2d From, Vector2d Along)[] near, (Vector2d From, Vector2d Along)[] far) = (Turned(kept), Turned(Obstacles));
        return gaps.Bind(gap => {
            Box2d ink = span.Inflated(gap);
            Seq<double> lanes = Seq(0d, -ink.X.T0, -ink.X.T1) + panels.Bind(box => Seq(box.X.T0 - ink.X.T1, box.X.T1 - ink.X.T0));
            return lanes.Distinct().Bind(across => Contacts(ink, across).Distinct().Map(at => axis * at + side * across));
        });

        Seq<double> Contacts(Box2d ink, double across) {
            Interval band = new(across + ink.X.T0, across + ink.X.T1);
            double start = Reach(near, band, 0d).Farthest - ink.Y.T0;
            (double local, double farthest) = Reach(far, band, start + ink.Y.T1);
            return Seq(-ink.Y.T0, start, local - ink.Y.T0, farthest - ink.Y.T0) + panels.Filter(box => box.X.T0 < band.T1 && band.T0 < box.X.T1)
                .Bind(box => Seq(box.Y.T0 - ink.Y.T1, box.Y.T1 - ink.Y.T0));
        }

        (Vector2d From, Vector2d Along)[] Turned(Seq<(Vector2d From, Vector2d To)> segments)
            => [.. segments.Map(segment => (new Vector2d(segment.From * side, segment.From * axis), new Vector2d((segment.To - segment.From) * side, (segment.To - segment.From) * axis)))];
    }

    [Description("How far segments reach along an axis inside a band across it, and how far those do that end within a limit")]
    private static (double Within, double Farthest) Reach((Vector2d From, Vector2d Along)[] segments, Interval band, double limit) {
        (double within, double farthest) = (0d, 0d);
        foreach ((Vector2d from, Vector2d along) in segments) {
            (double first, double last) = along.X is 0d ? (0d, 1d) : ((band.T0 - from.X) / along.X, (band.T1 - from.X) / along.X);
            (double enter, double exit) = (double.Max(0d, double.Min(first, last)), double.Min(1d, double.Max(first, last)));
            double edge = enter <= exit && (along.X is not 0d || band.IncludesParameter(from.X)) ? from.Y + along.Y * (along.Y > 0d ? exit : enter) : double.NegativeInfinity;
            (within, farthest) = (edge <= limit ? double.Max(within, edge) : within, double.Max(farthest, edge));
        }
        return (within, farthest);
    }

    private (double Length, double Angle, double Direction, double Cost) Turned(Vector2d site) {
        double length = CalloutSite.Length(site);
        double angle = Toward.Map(axis => length > 0d ? double.AcosPi(double.Clamp(site * axis / length, -1d, 1d)) : 1d).IfNone(0d);
        return (length, angle, double.Round(angle * Directions / 2d, MidpointRounding.ToEven), length + angle * length);
    }

    private Fit Scored(Vector2d site, (double Length, double Angle, double Direction, double Cost) turn, bool lead, Option<Vector2d> prior) {
        Seq<Box2d> boxes = Footprint.Boxes;
        double Overlap(Box2d box) => Footprint.Overlaps(box) ? boxes.Sum(own => own.Overlap(box)) : 0d;
        double encroached = Clear.Map(point => double.Max(0d, Margin + Footprint.Depth(point - site))).Max(0d);
        double overlapped = Reserved.Sum(box => Overlap(box.Shifted(-site)));
        double bordered = (Reserved + Occupied).Sum(box => Overlap(box.Shifted(-site).Inflated(Margin)));
        Seq<(Vector2d From, Vector2d To)> nearby = _obstacles.Query(Footprint.Extent.Inflated(Margin).Shifted(site).Enclosure);
        double crossed = nearby.Map(segment => Footprint.Crossing(segment.From - site, segment.To - site)).Max(0d);
        double close = crossed > 0d || Margin <= 0d ? 0d : nearby.Map(segment => Footprint.Crossing(segment.From - site, segment.To - site, Margin)).Max(0d);
        double crowded = close + double.Sqrt(double.Max(0d, bordered - overlapped)) + ProtectedLines
            .Map(line => Footprint.Crossing(line.From - site, line.To - site, Margin + LeaderRadius)).Max(0d);
        Seq<Vector2d> route = lead ? Lead(site) : [];
        double distance = route.Count > 2 ? double.Abs(site.X) + double.Abs(site.Y) : turn.Length;
        return new Fit(site, route, (encroached > 0d, overlapped > 0d, crossed > 0d, lead && route.IsEmpty, crowded > 0d, turn.Direction),
            encroached + double.Sqrt(overlapped) + crowded + crossed + distance + turn.Angle * turn.Length, prior.Map(at => CalloutSite.Length(at - site)).IfNone(double.PositiveInfinity));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Ranked {
    internal static Option<T> First<T, TOrder>(Seq<T> rows, Func<T, TOrder> order) where T : notnull
        => rows.Map(row => (Row: Some(row), Rank: order(row))).AsEnumerable().DefaultIfEmpty().MinBy(static row => row.Rank).Row;
}
