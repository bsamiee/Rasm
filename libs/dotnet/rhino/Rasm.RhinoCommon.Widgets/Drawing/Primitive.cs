using System.ComponentModel;
using Metal;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class RulerSide {
    public static readonly RulerSide Left = new(rhino_ruler_flags.left);
    public static readonly RulerSide Right = new(rhino_ruler_flags.right);
    public static readonly RulerSide Both = new(Left.Flags | Right.Flags);

    internal rhino_ruler_flags Flags { get; }
}

[Description("Where the ticks of a ruler lie")]
public sealed record RulerFacing {
    private RulerFacing(rhino_ruler_flags flags, Plane plane) => (Flags, Plane) = (flags, plane);

    [Description("Across the track as the eye sees it")]
    public static RulerFacing View { get; } = new(rhino_ruler_flags.none, Plane.WorldXY);

    [Description("Across the track, in the plane it bends in")]
    public static RulerFacing Normal { get; } = new(rhino_ruler_flags.faces_normal, Plane.WorldXY);

    public static RulerFacing In(Plane plane) => new(rhino_ruler_flags.faces_plane, plane);

    internal rhino_ruler_flags Flags { get; }
    internal Plane Plane { get; }

    [Description("Lines over a strip of a stated plane in place of ticks. The strip is measured from the track, the width of the lines in points, and they show within a reach of the pointer in points")]
    public Option<(Interval Across, double MinorWidth, double MajorReach, double MinorReach)> Grid { get; init; }
}

[Description("One place a label may take, in points from where it belongs, y up. Of the places that are free, the one with the least cost is taken")]
public sealed record LabelPlace(Vector2d Offset) {
    private static readonly Seq<double> s_rings = [11d, 20d, 32d, 48d, 68d, 92d, 122d, 156d, 196d];

    public double Cost { get; init; }
    public TextHorizontalAlignment Horizontal { get; init; } = TextHorizontalAlignment.Center;
    public TextVerticalAlignment Vertical { get; init; } = TextVerticalAlignment.Middle;

    public static Seq<LabelPlace> On { get; } = [new(Vector2d.Zero)];

    public static Seq<LabelPlace> Beside { get; } = s_rings.Bind(static ring => Around(ring, 0.16d * ring)).Strict();

    public static Seq<LabelPlace> Near { get; } = (On + Around(6d, 1d)).Strict();

    private static Seq<LabelPlace> Around(double away, double cost)
        => [
            new(new Vector2d(away, 0d)) { Cost = cost, Horizontal = TextHorizontalAlignment.Left },
            new(new Vector2d(-away, 0d)) { Cost = cost + 1d, Horizontal = TextHorizontalAlignment.Right },
            new(new Vector2d(0d, away)) { Cost = cost + 2d, Vertical = TextVerticalAlignment.Bottom },
            new(new Vector2d(0d, -away)) { Cost = cost + 3d, Vertical = TextVerticalAlignment.Top },
        ];
}

public sealed record WidgetMaterial(bool Lit) {
    public static readonly WidgetMaterial Shaded = new(Lit: true);
    public static readonly WidgetMaterial Unlit = new(Lit: false);

    public Fraction Gloss { get; init; }
}

[Description("Where a magnifier over the model looks from")]
public sealed record InsetCamera {
    private InsetCamera() { }

    [Description("With the camera of its viewport")]
    public static InsetCamera Live { get; } = new();

    [Description("With the camera of its viewport, zoomed out until the edge is in sight. Below the least zoom nothing is drawn")]
    public static InsetCamera Fitted(ScalarPoint edge, Scalar minimum) => new() { Fit = Some((edge, minimum)) };

    [Description("Straight at the plane, where the zoom is points to a unit of the model")]
    public static InsetCamera Planar(Plane plane) => new() { Oriented = Some(plane) };

    internal Option<Plane> Oriented { get; init; }
    internal Option<(ScalarPoint Edge, Scalar Minimum)> Fit { get; init; }
}

public closed record Primitive {
    public sealed record Geometry(GeometryBase Value) : Primitive {
        public Option<Gradient> Fill { get; init; }
        public Option<string> Texture { get; init; }
        public Option<WidgetMaterial> Material { get; init; }
        public Option<GrasshopperDisplayMaterial> Pattern { get; init; }
        internal rhino_geometry_display Display { get; init; }
        internal double FeatureAngle { get; init; }

        internal bool HasFaces => Value is Brep or Extrusion or Surface or Mesh or SubD;

        public Option<Geometry> InLayers(bool wires, bool faces)
            => (Display, wires, faces) switch {
                (rhino_geometry_display.faces, _, true) => this,
                (rhino_geometry_display.faces, _, false) => None,
                (rhino_geometry_display.@default, true, true) => this,
                (rhino_geometry_display.@default, false, true) when HasFaces => this with { Display = rhino_geometry_display.faces },
                (rhino_geometry_display.@default, true, false) when HasFaces || Value is Curve or Hatch => this with { Display = rhino_geometry_display.edges },
                (_, true, _) => this,
                _ => None,
            };
    }

    public sealed record Built(object Identity, Func<Conditions, IO<Seq<GeometryBase>>> Make) : Primitive {
        public Quality Quality { get; init; } = Quality.Draft;
        public bool RequiredForPresentation { get; init; } = true;
        public Func<GeometryBase, Option<Primitive>> Project { get; init; } = static geometry => new Geometry(geometry);
    }

    public sealed record Sector(Plane Plane, Scalar Inner, Scalar Outer, Scalar From, Scalar To) : Primitive {
        public Sector(Plane plane, Scalar radius, Scalar from, Scalar to) : this(plane, radius, radius, from, to) { }

        public Option<ScalarPoint> Origin { get; init; }
        public DimensionStyle.ArrowType Start { get; init; }
        public DimensionStyle.ArrowType End { get; init; }
        public Option<Gradient> Fill { get; init; }
        public Option<(double Pitch, double Angle)> Hatch { get; init; }

        internal Seq<Curve> Boundaries(ScalarScope scope, double tolerance = RhinoMath.ZeroTolerance) {
            (Arc outer, Arc inner, bool stroke) = SweptArcs(scope);
            return (outer.IsValid, stroke, outer.IsCircle) switch {
                (false, _, _) => [],
                (true, false, false) => Wedge(outer, inner, tolerance),
                _ => (inner.IsValid ? Seq(outer, inner) : Seq(outer)).Map<Curve>(static arc => new ArcCurve(arc)).Strict(),
            };
        }

        internal (Arc Outer, Arc Inner, bool Stroke) SweptArcs(ScalarScope scope) {
            (double first, double last) = (From.Value(scope), To.Value(scope));
            (double inner, double outer) = (Inner.Value(scope), Outer.Value(scope));
            double start = double.Ieee754Remainder(first, double.Tau);
            double sweep = double.Abs(last - first);
            double span = sweep >= double.Tau || Scalar.Equal(sweep, double.Tau) ? double.Tau : sweep;
            Interval angles = first > last ? new Interval(start - span, start) : new Interval(start, start + span);
            Plane plane = Plane with { Origin = Origin.Map(origin => origin.Value(scope)).IfNone(Plane.Origin) };
            bool stroke = Scalar.Equal(outer, inner);
            Arc rim = RhinoMath.IsValidDouble(first) && RhinoMath.IsValidDouble(last) && RhinoMath.IsValidDouble(inner) && RhinoMath.IsValidDouble(outer)
                ? new Arc(new Circle(plane, double.Max(inner, outer)), angles) : default;
            if (stroke && first > last) rim.Reverse();
            double radius = double.Min(inner, outer);
            return (rim, !stroke && radius > 0d ? rim with { Radius = radius } : default, stroke);
        }

        private static Seq<Curve> Wedge(Arc outer, Arc inner, double tolerance) {
            using PolyCurve boundary = new();
            bool annular = inner.IsValid;
            if (annular) inner.Reverse();
            return boundary.Append(outer)
                && boundary.Append(new Line(outer.EndPoint, annular ? inner.StartPoint : outer.Center))
                && (!annular || boundary.Append(inner))
                && boundary.Append(new Line(boundary.PointAtEnd, outer.StartPoint))
                && boundary.MakeClosed(tolerance)
                ? Optional(boundary.DuplicateCurve()).ToSeq() : [];
        }
    }

    public sealed record Path(params Seq<ScalarPoint> Through) : Primitive {
        public int Degree { get; init; } = 1;
        public bool Interpolated { get; init; }
        public bool Closed { get; init; }
        internal bool ScreenRectangle { get; init; }
        public DimensionStyle.ArrowType Start { get; init; }
        public DimensionStyle.ArrowType End { get; init; }
        public Option<Gradient> Fill { get; init; }
        public Option<(double Pitch, double Angle)> Hatch { get; init; }

        internal Curve? CurveThrough(Seq<Point3d> points) {
            bool joined = Closed && points is [var first, .., var last] && first == last;
            Seq<Point3d> controls = joined ? points.Init : points;
            int degree = int.Min(Degree, Closed && controls.Count >= 3 ? controls.Count : controls.Count - 1);
            return (degree, Interpolated) switch {
                _ when controls.Count < 2 => null,
                ( <= 1, _) => new PolylineCurve(Closed && !joined ? points.Add(points[0]) : points),
                (_, true) => Curve.CreateInterpolatedCurve(controls, Closed && degree > 3 && int.IsEvenInteger(degree) ? degree - 1 : degree,
                    Closed ? CurveKnotStyle.UniformPeriodic : CurveKnotStyle.Uniform),
                (_, false) => NurbsCurve.Create(Closed, degree, controls),
            };
        }

        internal Option<(Seq<double> Values, (Scalar From, Scalar To) Across, (Scalar From, Scalar To) Along)> Sampled { get; init; }

        internal Seq<Point3d> PointsAt(ScalarScope scope)
            => Sampled.Map(held => {
                (double left, double bottom) = (held.Across.From.Value(scope), held.Along.From.Value(scope));
                (double width, double height) = (held.Across.To.Value(scope) - left, held.Along.To.Value(scope) - bottom);
                return held.Values.Map((value, index) => new Point3d(left + width * index / (held.Values.Count - 1d), bottom + height * value, 0d));
            }).IfNone(() => Through.Map(point => point.Value(scope))).Strict();

        internal Curve? CurveAt(ScalarScope scope) => CurveThrough(PointsAt(scope));

        [Description("A line through evenly spaced values, as a small chart draws them. The value 0 lies at the start of the second span and 1 at its end")]
        public static Path Of(Seq<double> values, (Scalar From, Scalar To) across, (Scalar From, Scalar To) along)
            => values switch {
                [] => new(),
                [var value] => new(new ScalarPoint(across.From, along.From + (along.To - along.From) * value, 0d)),
                _ => new() { Sampled = Some((values, across, along)) },
            };

        public static Path Between(Seq<(Point3d Start, Point3d End)> stations, Scalar progress)
            => new(stations.Map(pair => ((ScalarPoint)pair.Start).Toward(pair.End, progress)).Strict());

        public static Path Rectangle(ScalarPoint from, ScalarPoint to)
            => new(from, new ScalarPoint(to.X, from.Y, from.Z), to, new ScalarPoint(from.X, to.Y, to.Z)) { Closed = true };
    }

    public sealed record Ruler(Track Track, Seq<Graduation> Graduations) : Primitive {
        public Option<Gradient> Stroke { get; init; }
        public Option<(Scalar From, Scalar To)> Drawn { get; init; }
        public bool Cells { get; init; }
        internal Option<(double Reach, double Length, double Strength)> Proximity { get; init; }

        public Ruler Near(double reach, double length, double strength) => this with { Proximity = (reach, length, strength) };

        public Option<Bound> SnapTo { get; init; }
        public bool AlignedLabels { get; init; }
        public bool Labeled { get; init; } = true;
        public bool Ends { get; init; } = true;
        public double Spacing { get; init; } = 44d;
        public double TickSpacing { get; init; } = 7d;
        public double Major { get; init; } = 8d;
        public double Medium { get; init; } = 6d;
        public double Minor { get; init; } = 4d;
        public RulerFacing Facing { get; init; } = RulerFacing.View;
        public RulerSide Side { get; init; } = RulerSide.Left;
    }

    [Description("A box, plane, ellipsoid or cylinder that reaches from -1 to 1 along each axis before its transform")]
    public sealed record Shape : Primitive {
        private Shape(rhino_shape_kind kind, Transform unit, rhino_shape_flags flags = rhino_shape_flags.none) => (Kind, Unit, Flags) = (kind, unit, flags);

        internal rhino_shape_kind Kind { get; }
        internal Transform Unit { get; }
        internal rhino_shape_flags Flags { get; }

        public static Shape Box(Transform unit) => new(rhino_shape_kind.box, unit);

        [Description("A plane, with an arrow along its normal, against it or both")]
        public static Shape Plane(Transform unit, bool forward = false, bool backward = false)
            => new(rhino_shape_kind.plane, unit, (forward ? rhino_shape_flags.normal_forward : rhino_shape_flags.none) | (backward ? rhino_shape_flags.normal_backward : rhino_shape_flags.none));

        public static Shape Ellipsoid(Transform unit) => new(rhino_shape_kind.ellipsoid, unit);

        public static Shape Cylinder(Transform unit, bool capped = false) => new(rhino_shape_kind.cylinder, unit, capped ? rhino_shape_flags.capped : rhino_shape_flags.none);

        public bool IsSolid => Kind is not rhino_shape_kind.plane;
        public bool IsCurved => Kind is rhino_shape_kind.ellipsoid or rhino_shape_kind.cylinder;

        [Description("Part of an ellipsoid or cylinder that is drawn, in radians around its axis and up from its middle")]
        public Option<(Interval Around, Interval Up)> Sweep { get; init; }
        public (int Latitudes, int Longitudes) Lines { get; init; } = (5, 5);

        [Description("Draws one of every so many lines of a sweep stronger, and none at 0")]
        public (int Latitudes, int Longitudes) Stronger { get; init; }
    }

    [Description("Text at a place of the model. Where labels would cover each other, the one with the higher priority and then the nearer one stays, and the other takes its next place or goes")]
    public sealed record Label(Readout Readout, ScalarPoint At) : Primitive {
        public Seq<LabelPlace> Places { get; init; } = LabelPlace.On;
        [Description("Curve the letters bend along")]
        public Option<Track> Track { get; init; }
        [Description("Direction the text turns with")]
        public Option<Vector3d> Along { get; init; }
        public int Priority { get; init; }
        [Description("Cost past which the label is left out, that of its place and of the lines it would cover together")]
        public double Most { get; init; } = double.PositiveInfinity;
        [Description("Draws a line to where the label belongs")]
        public bool Leads { get; init; }
    }

    public sealed record Field(Plane Plane, (Interval X, Interval Y) Bounds, IMTLFunction Program, params Seq<Scalar> Scalars) : Primitive;

    public sealed record Burst(uint Seed, uint Count, TimeSpan Span) : Primitive {
        public ScalarPoint At { get; init; } = ScalarPoint.Origin;
    }

    public closed record Inset(ScalarPoint Center, Scalar Zoom, Scalar Radius) : Primitive {
        public sealed record Model(ScalarPoint Center, Scalar Zoom, Scalar Radius) : Inset(Center, Zoom, Radius) {
            public Option<Guid> Viewport { get; init; }
            public InsetCamera Camera { get; init; } = InsetCamera.Live;
            public Option<Guid> Mode { get; init; }
            public Seq<Guid> Objects { get; init; }
            public Seq<GeometryBase> PreviewGeometry { get; init; }
            public bool Selection { get; init; }
            [Description("Further objects and geometry in a display mode or a color of their own")]
            public Seq<(Seq<Guid> Objects, Seq<GeometryBase> PreviewGeometry, Option<Guid> Mode, Option<ColorBinding> Ink)> Layers { get; init; }
            public Seq<Plane> Sections { get; init; }
            public Option<DisplayImage.Pixels> Annotations { get; init; }
            [Description("How the scale line is written: a length, a number or a number in steps, in units of the document by default")]
            public ReadoutFormat Format { get; init; } = Scale.Length.Notation;
        }

        public sealed record Pixels(ScalarPoint Center, Scalar Zoom, Scalar Radius, DisplayImage.Pixels Picture, UnitPoint Sample) : Inset(Center, Zoom, Radius);

        public sealed record Texture(ScalarPoint Center, Scalar Zoom, Scalar Radius, IMTLTexture Surface, UnitPoint Sample) : Inset(Center, Zoom, Radius) {
            public SKAlphaType Alpha { get; init; } = SKAlphaType.Unpremul;
        }

        public Option<ScalarPoint> Anchor { get; init; }
        public Seq<LabelPlace> Places { get; init; }

        public Option<SKFilterMode> Filter { get; init; }

        public Option<Curve> Clip { get; init; }
    }

    public sealed record Painting(View View, ScalarPoint At, Scalar Width) : Primitive {
        public bool Interactive { get; init; } = true;
    }

    public sealed record Image(DisplayImage Of, ScalarPoint At, Scalar Width, Scalar Height) : Primitive;

    public sealed record Object(Guid Id) : Primitive;

    public sealed record Grip(ScalarPoint At) : Primitive {
        public Option<GripUserInterfaceObjectShape> Marker { get; init; }
        public double Rotation { get; init; }
        public Option<float> Radius { get; init; }
        public Option<float> Stroke { get; init; }
        public Option<string> Dot { get; init; }

        internal Option<PointStyle> Point
            => Marker.Map(static shape => shape switch {
                GripUserInterfaceObjectShape.Circle => PointStyle.RoundControlPoint,
                GripUserInterfaceObjectShape.Square => PointStyle.ControlPoint,
                GripUserInterfaceObjectShape.Triangle => PointStyle.Triangle,
                GripUserInterfaceObjectShape.X => PointStyle.X,
            });
    }

    internal Seq<DisplayImage> Images
        => this switch {
            Image { Of: var image } => [image],
            Inset.Pixels { Picture: var image } => [image],
            Inset.Model { Annotations: var image } => image.Map<DisplayImage>(static drawn => drawn).ToSeq(),
            Geometry or Built or Sector or Path or Ruler or Shape or Label or Field or Burst or Inset.Texture or Painting or Object or Grip or CameraPicture => [],
        };

    internal T WithOutline<T>(ScalarScope scope, double tolerance, Func<Seq<Curve>, T> use, T absent) {
        return this switch {
            Path path => Drawn(path),
            Sector sector => Swept(sector.Boundaries(scope, tolerance)),
            Geometry or Built or Ruler or Shape or Label or Field or Burst or Inset or Painting or Image or Object or Grip or CameraPicture => absent,
        };

        T Drawn(Path path) {
            using Curve? curve = path.CurveAt(scope);
            return curve is null ? absent : use([curve]);
        }

        T Swept(Seq<Curve> loops) {
            try {
                return loops.IsEmpty ? absent : use(loops);
            } finally {
                loops.Iter(static curve => curve.Dispose());
            }
        }
    }

    internal static bool Contains(Seq<Curve> boundary, Point3d point, Plane plane, double tolerance) {
        Seq<PointContainment> containment = boundary.Map(curve => curve.Contains(point, plane, tolerance)).Strict();
        return containment.Exists(static side => side is PointContainment.Coincident)
            || int.IsOddInteger(containment.Count(static side => side is PointContainment.Inside));
    }

    internal Seq<Point3d> Positions(ScalarScope scope)
        => this switch {
            Path path => PathPositions(path, scope),
            Sector sector => Swept(sector.SweptArcs(scope).Outer),
            Label { At: var at } => [at.Value(scope)],
            Field surface => new Rectangle3d(surface.Plane, surface.Bounds.X, surface.Bounds.Y) is { IsValid: true } rectangle ? toSeq(rectangle.ToPolyline()) : [],
            Burst burst => [burst.At.Value(scope)],
            Inset inset => [inset.Anchor.IfNone(inset.Center).Value(scope)],
            Painting { At: var at } => [at.Value(scope)],
            Image { At: var at } => [at.Value(scope)],
            Grip { At: var at } => [at.Value(scope)],
            Geometry { Value: var geometry } => Bounded(geometry, None),
            Ruler { Track.Shape: var shape } => shape switch {
                TrackShape.Geometry { Curve: var curve } => Bounded(curve, curve is { Disposed: false, IsValid: true } ? Some(curve.PointAtStart) : None),
                TrackShape.Path { Value: var path } => PathPositions(path, scope),
                TrackShape.Circular { Arc: var arc } => Swept(arc),
                TrackShape.Stationed { Stations: var stations } => stations.Map(static station => station.Point),
            },
            Built or Shape or Object or CameraPicture => [],
        };

    private static Seq<Point3d> PathPositions(Path path, ScalarScope scope) {
        Seq<Point3d> points = path.PointsAt(scope);
        using Curve? curve = path.Degree > 1 ? path.CurveThrough(points) : null;
        return curve is null ? points : Bounded(curve, points.Head, accurate: true);
    }

    private static Seq<Point3d> Bounded(GeometryBase geometry, Option<Point3d> lead, bool accurate = false)
        => geometry is { Disposed: false } && geometry.GetBoundingBox(accurate) is { IsValid: true } box
            ? lead.Filter(static point => point.IsValid).ToSeq() + toSeq(box.GetCorners())
            : [];

    private static Seq<Point3d> Swept(Arc arc)
        => arc.IsValid && arc.BoundingBox() is { IsValid: true } box
            ? arc.Center.Cons(toSeq(box.GetCorners()))
            : [];
}
