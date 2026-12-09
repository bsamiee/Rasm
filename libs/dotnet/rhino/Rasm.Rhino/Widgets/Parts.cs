using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.Rhino.Display;
using Rasm.Rhino.UI.Numeric;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.Rhino.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

// --- [READOUTS]

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ReadoutRun {
    public sealed record Text(string Content) : ReadoutRun;

    public sealed record Value(Scalar Of, ValueFormat Format) : ReadoutRun;

    public sealed record Displacement : ReadoutRun;
}

[InterpolatedStringHandler]
public sealed class Readout {
    private static readonly ValueFormat s_plain = new ValueFormat.Number();

    public Readout(int _, int __) => Runs = [];

    public Readout(params Seq<ReadoutRun> runs) => Runs = runs;

    public Seq<ReadoutRun> Runs { get; private set; }

    public static implicit operator Readout(string text) => new(new ReadoutRun.Text(text));

    public static implicit operator Readout(Property value) => new(Valued(value));

    public void AppendLiteral(string text) => Runs = Runs.Add(new ReadoutRun.Text(text));

    public void AppendFormatted<TProperty>(TProperty value) where TProperty : Property => Runs += Valued(value);

    public void AppendFormatted(Scalar value) => Runs = Runs.Add(new ReadoutRun.Value(value, FormatOf(value).IfNone(s_plain)));

    private static readonly ReadoutRun s_separator = new ReadoutRun.Text(", ");

    private static Seq<ReadoutRun> Valued(Property value) =>
        value.Measure.Components.Map((component, index) => (Run: (ReadoutRun)new ReadoutRun.Value(value[index], component.Format), First: index is 0))
            .Bind(static held => held.First ? Seq(held.Run) : Seq(s_separator, held.Run));

    private static Option<ValueFormat> FormatOf(Scalar scalar) =>
        scalar.Switch(
            constant: static _ => Option<ValueFormat>.None,
            read: static held => Some(held.Of.Measure.Components[held.At].Format),
            placed: static _ => None,
            state: static _ => None,
            applied: static held => FormatOf(held.Left) | FormatOf(held.Right),
            uniform: static _ => None);
}

// --- [MOTIONS]

[SmartEnum]
public sealed partial class Axes {
    public static readonly Axes X = new(1u);
    public static readonly Axes Y = new(2u);
    public static readonly Axes XY = new(3u);
    public static readonly Axes Z = new(4u);
    public static readonly Axes ZX = new(5u);
    public static readonly Axes YZ = new(6u);
    public static readonly Axes XYZ = new(7u);

    internal uint Mask { get; }
}

public sealed record Rail(Either<Curve, Primitive.Path> Shape, Scalar From, Scalar To) {
    public NumberScale Scale { get; init; } = NumberScale.Linear;
    public bool ByLength { get; init; } = true;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Motion {
    public abstract Property By { get; init; }
    public Seq<(Scalar From, Scalar To)> Spans { get; init; }
    public Option<Place> Origin { get; init; }

    public sealed record Translate(Property By, Plane Plane, Axes Axes) : Motion;

    public sealed record Rotate(Property By, Plane Plane) : Motion {
        public Axes Axes { get; init; } = Axes.Z;
    }

    public sealed record Scale(Property By, Plane Plane, Axes Axes) : Motion;

    public sealed record Along(Property By, Rail Rail) : Motion {
        public bool FollowsTangent { get; init; }
    }

    public Motion Times(Scalar factor) =>
        this with { Spans = By.Measure.Components.Map(component => (factor * component.Range.Low, factor * component.Range.High)) };
}

// --- [DRAGS]

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record DragConstraint {
    public sealed record OnLine(Line Line) : DragConstraint;

    public sealed record OnArc(Arc Arc) : DragConstraint;

    public sealed record OnCircle(Circle Circle) : DragConstraint;

    public sealed record OnPlane(Plane Plane) : DragConstraint;

    public sealed record OnSphere(Sphere Sphere) : DragConstraint;

    public sealed record OnCylinder(Cylinder Cylinder) : DragConstraint;

    public sealed record OnGeometry(GeometryBase Geometry) : DragConstraint {
        public int WireDensity { get; init; } = -1;
        public int Face { get; init; } = -1;
        public double Offset { get; init; }
    }

    public sealed record OnConstructionPlane(bool ThroughBase) : DragConstraint {
        public bool ProjectsSnaps { get; init; }
    }

    public sealed record OnTargetPlane : DragConstraint;

    public sealed record OnVirtualPlane(Plane Plane) : DragConstraint;
}

public sealed record DragPermits {
    public bool ObjectSnap { get; init; } = true;
    public bool Ortho { get; init; } = true;
    public bool TrackingLine { get; init; } = true;
    public bool From { get; init; }
    public bool Tab { get; init; }
    public bool CurveMarks { get; init; }
    public bool OffObject { get; init; }
    public int Elevator { get; init; }
}

public sealed record Drag(params Seq<Motion> Motions) {
    public Option<DragConstraint> Constraint { get; init; }
    public Option<Place> Base { get; init; }
    public Option<ObjRef> BaseObject { get; init; }
    public Option<double> Distance { get; init; }
    public Seq<(Scalar Low, Scalar High)> Limits { get; init; }
    public Seq<(Scalar When, Property Of)> Joins { get; init; }
    public Seq<Scalar> Snaps { get; init; }
    public Seq<Point3d> SnapPoints { get; init; }
    public Seq<Point3d> ConstructionPoints { get; init; }
    public Seq<Guid> Previews { get; init; }
    public Option<Property> Pressure { get; init; }
    public DragPermits Permits { get; init; } = new();

    public static implicit operator Drag(Motion motion) => new(motion);
}

// --- [PRIMITIVES]

public sealed record Graduation(double Step, int Divisions, ValueFormat Format) {
    public Seq<Scalar> Marks { get; init; }
}

public sealed record Sweep(Interval Horizontal, Interval Vertical) {
    public int Latitudes { get; init; } = 5;
    public int Longitudes { get; init; } = 5;
    public Option<int> LatitudeHighlight { get; init; }
    public Option<int> LongitudeHighlight { get; init; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record WidgetShape {
    public sealed record Box : WidgetShape;

    public sealed record Plane : WidgetShape {
        public bool Forward { get; init; }
        public bool Backward { get; init; }
    }

    public sealed record Ellipsoid : WidgetShape;

    public sealed record Cylinder : WidgetShape {
        public bool Capped { get; init; }
    }

    internal rasm_rhino_shape_kind Kind =>
        Switch(
            box: static _ => rasm_rhino_shape_kind.box,
            plane: static _ => rasm_rhino_shape_kind.plane,
            ellipsoid: static _ => rasm_rhino_shape_kind.ellipsoid,
            cylinder: static _ => rasm_rhino_shape_kind.cylinder);

    internal rasm_rhino_shape_flags Flags =>
        Switch(
            box: static _ => default,
            plane: static held => (held.Forward ? rasm_rhino_shape_flags.normal_forward : default) | (held.Backward ? rasm_rhino_shape_flags.normal_backward : default),
            ellipsoid: static _ => default,
            cylinder: static held => held.Capped ? rasm_rhino_shape_flags.capped : default);
}

[SmartEnum]
public sealed partial class RulerSide {
    public static readonly RulerSide Left = new(rasm_rhino_ruler_flags.left);
    public static readonly RulerSide Right = new(rasm_rhino_ruler_flags.right);
    public static readonly RulerSide Both = new(rasm_rhino_ruler_flags.left | rasm_rhino_ruler_flags.right);

    internal rasm_rhino_ruler_flags Flags { get; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RulerFacing {
    public sealed record View : RulerFacing;

    public sealed record Normal : RulerFacing;

    public sealed record In(Plane Plane) : RulerFacing;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Primitive {
    public sealed record Geometry(GeometryBase Value) : Primitive {
        public Option<Gradient> Fill { get; init; }
        public Option<string> Texture { get; init; }
    }

    public sealed record Built(IO<GeometryBase> Build) : Primitive;

    public sealed record Sector(Plane Plane, Scalar Inner, Scalar Outer, Scalar From, Scalar To) : Primitive {
        public Option<Place> Origin { get; init; }
        public DimensionStyle.ArrowType Start { get; init; } = DimensionStyle.ArrowType.None;
        public DimensionStyle.ArrowType End { get; init; } = DimensionStyle.ArrowType.None;
        public Option<Gradient> Fill { get; init; }
    }

    public sealed record Path(params Seq<Place> Through) : Primitive {
        public int Degree { get; init; } = 1;
        public bool Interpolated { get; init; }
        public bool Closed { get; init; }
        public DimensionStyle.ArrowType Start { get; init; } = DimensionStyle.ArrowType.None;
        public DimensionStyle.ArrowType End { get; init; } = DimensionStyle.ArrowType.None;
        public Option<Gradient> Fill { get; init; }
    }

    public sealed record Samples(Seq<double> Values, (Scalar From, Scalar To) Across, (Scalar From, Scalar To) Along) : Primitive;

    public sealed record Ruler(Rail Rail, Seq<Graduation> Graduations) : Primitive {
        public Option<(Scalar From, Scalar To)> Drawn { get; init; }
        public bool Snaps { get; init; }
        public bool AlignedLabels { get; init; }
        public bool Labeled { get; init; } = true;
        public double Spacing { get; init; } = 100d;
        public double Major { get; init; } = 12d;
        public double Medium { get; init; } = 9d;
        public double Minor { get; init; } = 7d;
        public RulerFacing Facing { get; init; } = new RulerFacing.View();
        public RulerSide Side { get; init; } = RulerSide.Left;
    }

    public sealed record Shape(WidgetShape Form, Transform Unit) : Primitive {
        public Option<Sweep> Sweep { get; init; }
    }

    public sealed record Label(Readout Readout, Place At) : Primitive {
        public Vector2d Offset { get; init; }
        public TextHorizontalAlignment Horizontal { get; init; } = TextHorizontalAlignment.Center;
        public TextVerticalAlignment Vertical { get; init; } = TextVerticalAlignment.Middle;
        public Option<Vector3d> Along { get; init; }
        public int Priority { get; init; }
    }

    public sealed record Image(DisplayImage Of, Place At, Scalar Width, Scalar Height) : Primitive;

    public sealed record Object(Guid Id) : Primitive;
}

// --- [PARTS]

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PartFrame {
    public sealed record Model(Plane Plane) : PartFrame;

    public sealed record Sized(Plane Plane) : PartFrame;

    public sealed record Facing(Place Origin) : PartFrame;

    public sealed record Screen : PartFrame {
        public Option<ViewportInfo> Projection { get; init; }
    }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PartInput {
    public sealed record Passive : PartInput;

    public sealed record Press(StateEdit Run) : PartInput;

    public sealed record Choose(Property Of, double Value) : PartInput;

    public sealed record Hold(Drag Drag) : PartInput;

    public sealed record Enclose(params Seq<(Place At, Property Flag)> Members) : PartInput;

    public sealed record Carry(StateEdit Drop, ObjectType Onto) : PartInput;
}

public sealed record Part(params Seq<Primitive> Primitives) {
    public WidgetRole Role { get; init; } = WidgetRole.Trace;
    public Option<uint> Series { get; init; }
    public WidgetStyle Style { get; init; } = WidgetStyle.Empty;
    public PartFrame Frame { get; init; } = new PartFrame.Model(Plane.WorldXY);
    public Seq<Motion> Motions { get; init; }
    public PartInput Input { get; init; } = new PartInput.Passive();
    public Option<StateEdit> Secondary { get; init; }
    public Option<Property> Step { get; init; }
    public Option<Readout> Readout { get; init; }
    public Option<string> Tooltip { get; init; }
    public Option<Scalar> Shown { get; init; }
    public Option<Part> Group { get; init; }
    public Option<(Scalar Count, Place Offset, Scalar Rotation)> Repeat { get; init; }
    public bool Enabled { get; init; } = true;

    public Scalar In(WidgetStyleState state) => new Scalar.State(this).Is((int)state.Lowered);

    public static Widget operator +(Part left, Part right) => (Widget)left + right;
}

// --- [PANELS]

public sealed record CellSize(Scalar Width, Scalar Height) {
    public Primitive.Path Outline(Scalar from, Scalar to) =>
        new(new Place(from, 0d, 0d), new Place(to, 0d, 0d), new Place(to, Height, 0d), new Place(from, Height, 0d)) { Closed = true };
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PanelField {
    public sealed record Drawn(Func<CellSize, Widget> Of) : PanelField;

    public sealed record Entry(string Text, StateEdit Commit) : PanelField {
        public Option<string> Placeholder { get; init; }
    }

    public sealed record List(Property Of) : PanelField;
}

public sealed record PanelRow(params Seq<PanelField> Fields) {
    public Option<string> Caption { get; init; }
    public WidgetRole Role { get; init; } = WidgetRole.Field;
    public Option<Scalar> Shown { get; init; }
}

public sealed record PanelPlacement(ControlHorizontalAlignment Horizontal, ControlVerticalAlignment Vertical) {
    public static readonly PanelPlacement TopRight = new(ControlHorizontalAlignment.Right, ControlVerticalAlignment.Top);

    public SizeF Inset { get; init; } = new(12f, 12f);
    public Option<Place> Tracked { get; init; }
    public Option<StateEdit> Dismissed { get; init; }
    public bool FillsWidth { get; init; }
    public bool AtPointer { get; init; }
}

public sealed record Panel(params Seq<PanelRow> Rows) {
    public PanelPlacement Placement { get; init; } = PanelPlacement.TopRight;
    public float Width { get; init; } = 260f;
    public WidgetRole Role { get; init; } = WidgetRole.Panel;
}

// --- [WIDGETS]

public sealed record Widget(Seq<Part> Parts) : Monoid<Widget> {
    public Option<Property<Plane>> Frame { get; init; }
    public Seq<Panel> Panels { get; init; }
    public HashMap<(KeyboardKey Key, ModifierKey Modifier), StateEdit> Pressed { get; init; }
    public WidgetStyleSheet StyleSheet { get; init; } = WidgetStyleSheet.Empty;

    public static Widget Empty { get; } = new([]);

    public static implicit operator Widget(Part part) => new([part]);

    public static implicit operator Widget(Panel panel) => new([]) { Panels = [panel] };

    public static Widget operator +(Widget left, Widget right) => left.Combine(right);

    public Widget Combine(Widget other) =>
        new(Parts + other.Parts) {
            Frame = Frame | other.Frame,
            Panels = Panels + other.Panels,
            Pressed = Pressed.Union(other.Pressed, Merge: static (_, _, over) => over),
            StyleSheet = StyleSheet.Combine(other.StyleSheet),
        };

    public Widget Styled(WidgetStyleSheet sheet) => this with { StyleSheet = StyleSheet.Combine(sheet) };

    public Widget Under(params Seq<Motion> parents) => this with { Parts = Parts.Map(part => part with { Motions = parents + part.Motions }) };
}
