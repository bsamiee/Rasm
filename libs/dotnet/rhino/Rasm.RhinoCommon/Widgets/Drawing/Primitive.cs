using Metal;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rhino.DocObjects;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record InsetLayer(Seq<Guid> Objects) {
    public Seq<GeometryBase> PreviewGeometry { get; init; }
    public Option<Guid> Mode { get; init; }
    public Option<ColorBinding> Ink { get; init; }
}

public sealed record Sweep(Interval Horizontal, Interval Vertical) {
    public int Latitudes { get; init; } = 5;
    public int Longitudes { get; init; } = 5;
    public Option<int> LatitudeHighlight { get; init; }
    public Option<int> LongitudeHighlight { get; init; }
}

public closed record WidgetShape {
    public sealed record Box : WidgetShape;

    public sealed record Plane : WidgetShape {
        public bool Forward { get; init; }
        public bool Backward { get; init; }
    }

    public sealed record Ellipsoid : WidgetShape;

    public sealed record Cylinder : WidgetShape {
        public bool Capped { get; init; }
    }

    internal rhino_shape Lowered
        => this switch {
            Box => new rhino_shape { kind = rhino_shape_kind.box },
            Plane { Forward: var forward, Backward: var backward } => new rhino_shape {
                kind = rhino_shape_kind.plane,
                flags = (forward ? rhino_shape_flags.normal_forward : rhino_shape_flags.none) | (backward ? rhino_shape_flags.normal_backward : rhino_shape_flags.none),
            },
            Ellipsoid => new rhino_shape { kind = rhino_shape_kind.ellipsoid },
            Cylinder { Capped: var capped } => new rhino_shape { kind = rhino_shape_kind.cylinder, flags = capped ? rhino_shape_flags.capped : rhino_shape_flags.none },
        };
}

[SmartEnum]
public sealed partial class RulerSide {
    public static readonly RulerSide Left = new(rhino_ruler_flags.left);
    public static readonly RulerSide Right = new(rhino_ruler_flags.right);
    public static readonly RulerSide Both = new(Left.Flags | Right.Flags);

    internal rhino_ruler_flags Flags { get; }
}

public closed record RulerFacing {
    public sealed record View : RulerFacing;

    public sealed record Normal : RulerFacing;

    public sealed record In(Plane Plane) : RulerFacing {
        public Option<(Interval Across, double MinorWidth, double MajorReach, double MinorReach)> Grid { get; init; }
    }
}

public sealed record DirectionMark(Vector3d Along) {
    public Option<float> Length { get; init; }
    public Option<GripUserInterfaceObjectShape> Arrow { get; init; }
    public Option<float> ArrowRadius { get; init; }
    public bool OneWay { get; init; }
    public bool PointShown { get; init; } = true;
}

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

public closed record InsetCamera {
    public sealed record Live : InsetCamera;

    public sealed record Fitted(ScalarPoint Edge, Scalar Minimum) : InsetCamera;

    public sealed record Planar(Plane Plane) : InsetCamera;

    internal Option<Plane> Oriented
        => this switch {
            Planar { Plane: var plane } => Some(plane),
            Live or Fitted => None,
        };

    internal Option<(ScalarPoint Edge, Scalar Minimum)> Fit
        => this switch {
            Fitted { Edge: var edge, Minimum: var minimum } => Some((edge, minimum)),
            Live or Planar => None,
        };
}

public closed record Primitive {
    public sealed record Geometry(GeometryBase Value) : Primitive {
        public Option<Gradient> Fill { get; init; }
        public Option<string> Texture { get; init; }
        public Option<WidgetMaterial> Material { get; init; }
        internal rhino_geometry_display Display { get; init; }
        internal double FeatureAngle { get; init; }
    }

    public sealed record Built(object Identity, Func<Conditions, IO<Seq<GeometryBase>>> Make) : Primitive;

    public sealed record Sector(Plane Plane, Scalar Inner, Scalar Outer, Scalar From, Scalar To) : Primitive {
        public Sector(Plane plane, Scalar radius, Scalar from, Scalar to) : this(plane, radius, radius, from, to) { }

        public Option<ScalarPoint> Origin { get; init; }
        public DimensionStyle.ArrowType Start { get; init; }
        public DimensionStyle.ArrowType End { get; init; }
        public Option<Gradient> Fill { get; init; }
        public Option<(double Pitch, double Angle)> Hatch { get; init; }

        internal Arc Swept(ScalarScope scope)
            => new(new Circle(Plane with { Origin = Origin.Map(origin => origin.Value(scope)).IfNone(Plane.Origin) }, Outer.Value(scope)),
                new Interval(From.Value(scope), To.Value(scope)));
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
            int degree = int.Min(Degree, Closed ? controls.Count : points.Count - 1);
            return this switch {
                _ when points.Count < 2 => null,
                { Degree: <= 1 } => new PolylineCurve(Closed && !joined ? points.Add(points[0]) : points),
                { Interpolated: true } => Curve.CreateInterpolatedCurve(controls, degree, Closed ? CurveKnotStyle.UniformPeriodic : CurveKnotStyle.Uniform),
                _ => NurbsCurve.Create(Closed, degree, controls),
            };
        }

        public static Path Between(Seq<(Point3d Start, Point3d End)> stations, Scalar progress)
            => new(stations.Map(pair => ((ScalarPoint)pair.Start).Toward(pair.End, progress)).Strict());

        public static Path Rectangle(ScalarPoint from, ScalarPoint to)
            => new(from, new ScalarPoint(to.X, from.Y, from.Z), to, new ScalarPoint(from.X, to.Y, to.Z)) { Closed = true };
    }

    public sealed record Samples(Seq<double> Values, (Scalar From, Scalar To) Across, (Scalar From, Scalar To) Along) : Primitive;

    public sealed record Ruler(Rail Rail, Seq<Graduation> Graduations) : Primitive {
        private static readonly RulerFacing s_view = new RulerFacing.View();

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
        public RulerFacing Facing { get; init; } = s_view;
        public RulerSide Side { get; init; } = RulerSide.Left;
    }

    public sealed record Shape(WidgetShape Form, Transform Unit) : Primitive {
        public Option<Sweep> Sweep { get; init; }
    }

    public sealed record Label(Readout Readout, ScalarPoint At) : Primitive {
        public Seq<LabelPlace> Places { get; init; } = LabelPlace.On;
        public Option<Rail> Rail { get; init; }
        public Option<Vector3d> Along { get; init; }
        public int Priority { get; init; }
        public double Most { get; init; } = double.PositiveInfinity;
        public bool Leads { get; init; }
    }

    public sealed record Field(Plane Plane, (Interval X, Interval Y) Bounds, IMTLFunction Program, params Seq<Scalar> Scalars) : Primitive;

    public sealed record Burst(uint Seed, uint Count, TimeSpan Span) : Primitive {
        public ScalarPoint At { get; init; } = ScalarPoint.Origin;
    }

    public closed record Inset(ScalarPoint Center, Scalar Zoom, Scalar Radius) : Primitive {
        public Option<ScalarPoint> Anchor { get; init; }
        public Seq<LabelPlace> Places { get; init; }

        public Option<SKFilterMode> Filter { get; init; }

        public Option<Curve> Clip { get; init; }

        public sealed record Model(ScalarPoint Center, Scalar Zoom, Scalar Radius) : Inset(Center, Zoom, Radius) {
            private static readonly InsetCamera s_live = new InsetCamera.Live();

            public Option<Guid> Viewport { get; init; }
            public InsetCamera Camera { get; init; } = s_live;
            public Option<Guid> Mode { get; init; }
            public Seq<Guid> Objects { get; init; }
            public Seq<GeometryBase> PreviewGeometry { get; init; }
            public bool Selection { get; init; }
            public Seq<InsetLayer> Layers { get; init; }
            public Seq<Plane> Sections { get; init; }
            public Option<DisplayImage.Pixels> Annotations { get; init; }
        }

        public sealed record Pixels(ScalarPoint Center, Scalar Zoom, Scalar Radius, DisplayImage.Pixels Picture, UnitPoint Sample) : Inset(Center, Zoom, Radius);

        public sealed record Texture(ScalarPoint Center, Scalar Zoom, Scalar Radius, IMTLTexture Surface, UnitPoint Sample) : Inset(Center, Zoom, Radius) {
            public AlphaConvention Alpha { get; init; } = AlphaConvention.Straight;
        }
    }

    public sealed record Painting(Rasm.Skia.View View, ScalarPoint At, Scalar Width) : Primitive;

    public sealed record Image(DisplayImage Of, ScalarPoint At, Scalar Width, Scalar Height) : Primitive;

    public sealed record Object(Guid Id) : Primitive;

    public sealed record Grip(ScalarPoint At) : Primitive {
        public Option<GripUserInterfaceObjectShape> Marker { get; init; }
        public double Rotation { get; init; }
        public Option<float> Radius { get; init; }
        public Option<float> Stroke { get; init; }
        public Option<DirectionMark> Direction { get; init; }
        public Option<string> Dot { get; init; }

        internal Option<Rhino.Display.PointStyle> Point
            => Marker.Map(static shape => shape switch {
                GripUserInterfaceObjectShape.Circle => Rhino.Display.PointStyle.RoundControlPoint,
                GripUserInterfaceObjectShape.Square => Rhino.Display.PointStyle.ControlPoint,
                GripUserInterfaceObjectShape.Triangle => Rhino.Display.PointStyle.Triangle,
                GripUserInterfaceObjectShape.X => Rhino.Display.PointStyle.X,
            });
    }

    // --- [POSITIONS]

    internal Seq<Point3d> Positions(ScalarScope scope)
        => this switch {
            Path { Through: var through } => through.Map(place => place.Value(scope)),
            Sector sector => Swept(sector.Swept(scope)),
            Label { At: var at } => [at.Value(scope)],
            Field surface => new Rectangle3d(surface.Plane, surface.Bounds.X, surface.Bounds.Y) is { IsValid: true } rectangle ? toSeq(rectangle.ToPolyline()) : [],
            Burst burst => [burst.At.Value(scope)],
            Inset inset => [inset.Anchor.IfNone(inset.Center).Value(scope)],
            Painting { At: var at } => [at.Value(scope)],
            Image { At: var at } => [at.Value(scope)],
            Grip { At: var at } => [at.Value(scope)],
            Geometry { Value: var geometry } => Bounded(geometry, None),
            Ruler { Rail.Shape: var shape } => shape switch {
                RailShape.Geometry { Curve: var curve } => Bounded(curve, curve is { Disposed: false, IsValid: true } ? Some(curve.PointAtStart) : None),
                RailShape.Path { Value: var path } => path.Through.Map(place => place.Value(scope)),
                RailShape.Circular { Arc: var arc } => Swept(arc),
                RailShape.Stationed { Stations: var stations } => stations.Map(static station => station.Point),
            },
            Built or Samples or Shape or Object or CameraPicture => [],
        };

    private static Seq<Point3d> Bounded(GeometryBase geometry, Option<Point3d> lead)
        => geometry is { Disposed: false } && geometry.GetBoundingBox(accurate: false) is { IsValid: true } box
            ? lead.Filter(static point => point.IsValid).ToSeq() + toSeq(box.GetCorners())
            : [];

    private static Seq<Point3d> Swept(Arc arc)
        => arc.IsValid && arc.BoundingBox() is { IsValid: true } box
            ? arc.Center.Cons(toSeq(box.GetCorners()))
            : [];
}
