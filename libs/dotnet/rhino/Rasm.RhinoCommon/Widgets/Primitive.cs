using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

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

    internal rasm_rhino_shape Lowered
        => this switch {
            Box => new rasm_rhino_shape { kind = rasm_rhino_shape_kind.box },
            Plane { Forward: var forward, Backward: var backward } => new rasm_rhino_shape {
                kind = rasm_rhino_shape_kind.plane,
                flags = (forward ? rasm_rhino_shape_flags.normal_forward : rasm_rhino_shape_flags.none) | (backward ? rasm_rhino_shape_flags.normal_backward : rasm_rhino_shape_flags.none),
            },
            Ellipsoid => new rasm_rhino_shape { kind = rasm_rhino_shape_kind.ellipsoid },
            Cylinder { Capped: var capped } => new rasm_rhino_shape { kind = rasm_rhino_shape_kind.cylinder, flags = capped ? rasm_rhino_shape_flags.capped : rasm_rhino_shape_flags.none },
        };
}

[SmartEnum]
public sealed partial class RulerSide {
    public static readonly RulerSide Left = new(rasm_rhino_ruler_flags.left);
    public static readonly RulerSide Right = new(rasm_rhino_ruler_flags.right);
    public static readonly RulerSide Both = new(Left.Flags | Right.Flags);

    internal rasm_rhino_ruler_flags Flags { get; }
}

public closed record RulerFacing {
    public sealed record View : RulerFacing;

    public sealed record Normal : RulerFacing;

    public sealed record In(Plane Plane) : RulerFacing;
}

public sealed record DirectionMark(Vector3d Along) {
    public Option<float> Length { get; init; }
    public Option<GripUserInterfaceObjectShape> Arrow { get; init; }
    public Option<float> ArrowRadius { get; init; }
    public bool OneWay { get; init; }
    public bool PointShown { get; init; } = true;
}

public closed record Primitive {
    public sealed record Geometry(GeometryBase Value) : Primitive {
        public Option<Gradient> Fill { get; init; }
        public Option<string> Texture { get; init; }
    }

    public sealed record Built(object Identity, Func<Conditions, IO<Seq<GeometryBase>>> Make) : Primitive;

    public sealed record Sector(Plane Plane, Scalar Inner, Scalar Outer, Scalar From, Scalar To) : Primitive {
        public Sector(Plane plane, Scalar radius, Scalar from, Scalar to) : this(plane, radius, radius, from, to) { }

        public Option<ScalarPoint> Origin { get; init; }
        public DimensionStyle.ArrowType Start { get; init; }
        public DimensionStyle.ArrowType End { get; init; }
        public Option<Gradient> Fill { get; init; }
    }

    public sealed record Path(params Seq<ScalarPoint> Through) : Primitive {
        public int Degree { get; init; } = 1;
        public bool Interpolated { get; init; }
        public bool Closed { get; init; }
        public DimensionStyle.ArrowType Start { get; init; }
        public DimensionStyle.ArrowType End { get; init; }
        public Option<Gradient> Fill { get; init; }
    }

    public sealed record Samples(Seq<double> Values, (Scalar From, Scalar To) Across, (Scalar From, Scalar To) Along) : Primitive;

    public sealed record Ruler(Rail Rail, Seq<Graduation> Graduations) : Primitive {
        private static readonly RulerFacing s_view = new RulerFacing.View();

        public Option<(Scalar From, Scalar To)> Drawn { get; init; }
        public bool Snaps { get; init; }
        public bool AlignedLabels { get; init; }
        public bool Labeled { get; init; } = true;
        public double Spacing { get; init; } = 100d;
        public double Major { get; init; } = 12d;
        public double Medium { get; init; } = 9d;
        public double Minor { get; init; } = 7d;
        public RulerFacing Facing { get; init; } = s_view;
        public RulerSide Side { get; init; } = RulerSide.Left;
    }

    public sealed record Shape(WidgetShape Form, Transform Unit) : Primitive {
        public Option<Sweep> Sweep { get; init; }
    }

    public sealed record Label(Readout Readout, ScalarPoint At) : Primitive {
        public Vector2d Offset { get; init; }
        public TextHorizontalAlignment Horizontal { get; init; } = TextHorizontalAlignment.Center;
        public TextVerticalAlignment Vertical { get; init; } = TextVerticalAlignment.Middle;
        public Option<Vector3d> Along { get; init; }
        public int Priority { get; init; }
    }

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

    // --- [PLACES]

    internal Seq<ScalarPoint> Places
        => this switch {
            Path { Through: var through } => through,
            Sector { Plane: var plane, Outer: var outer, From: var from, To: var to, Origin: var origin }
                => Seq(origin.IfNone(plane.Origin), ScalarPoint.Polar(plane, outer, from), ScalarPoint.Polar(plane, outer, to)),
            Label { At: var at } => [at],
            Image { At: var at } => [at],
            Grip { At: var at } => [at],
            Geometry { Value: var geometry } => geometry.GetBoundingBox(accurate: false) switch {
                { IsValid: true } box => Seq<ScalarPoint>(box.Min, box.Max),
                _ => [],
            },
            Ruler { Rail.Shape: var shape } => shape.Match(Left: static curve => Seq<ScalarPoint>(curve.PointAtStart, curve.PointAtEnd), Right: static path => path.Through),
            Built or Samples or Shape or Object or CameraPicture => [],
        };
}
