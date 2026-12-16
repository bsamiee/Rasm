using Rasm.RhinoCommon.Input;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public closed record PartFrame {
    public sealed record Model(Plane Plane) : PartFrame;

    public sealed record Sized(Plane Plane) : PartFrame;

    public sealed record Facing(ScalarPoint Origin) : PartFrame;
}

public closed record PartInput {
    public sealed record Passive : PartInput;

    public sealed record Press(StateEdit Run) : PartInput;

    public sealed record Choose(Bound Of, double Value) : PartInput;

    public sealed record Hold(Drag Drag) : PartInput;

    public sealed record Enclose(params Seq<(ScalarPoint At, Bound<bool> Flag)> Members) : PartInput;

    public sealed record Carry(StateEdit Drop, ObjectType Onto) : PartInput;

    internal Option<Bound> Held
        => this switch {
            Choose { Of: var bound } => Some(bound),
            Hold { Drag.Motions: var motions } => motions.Last.Map(static motion => motion.By),
            Passive or Press or Enclose or Carry => None,
        };
}

public sealed record WidgetPart(params Seq<Primitive> Primitives) {
    private static readonly PartFrame s_world = new PartFrame.Model(Plane.WorldXY);
    private static readonly PartInput s_passive = new PartInput.Passive();

    public WidgetRole Role { get; init; } = WidgetRole.Trace;
    public Option<uint> Series { get; init; }
    public WidgetStyle Style { get; init; } = WidgetStyle.Empty;
    public PartFrame Frame { get; init; } = s_world;
    public Seq<Motion> Motions { get; init; }
    public PartInput Input { get; init; } = s_passive;
    public Option<StateEdit> Secondary { get; init; }
    public Option<StateEdit> Click { get; init; }
    public Option<int> Rank { get; init; }
    public Option<Bound> Step { get; init; }
    public Option<Bound> Scroll { get; init; }
    public Option<Readout> Readout { get; init; }
    public Option<string> Tooltip { get; init; }
    public Option<Scalar> Shown { get; init; }
    public Option<WidgetPart> Group { get; init; }
    public Option<(Scalar Count, ScalarPoint Offset, Scalar Rotation)> Repeat { get; init; }
    public bool Enabled { get; init; } = true;
    internal object Identity { get; } = new();

    public static WidgetPart Anchored(Point3d at) => new() { Frame = new PartFrame.Model(new Plane(at, Vector3d.ZAxis)) };

    public Scalar In(WidgetStyleState state) => new Scalar.State(this).Is((int)state.Lowered);

    public static Widget operator +(WidgetPart left, Widget right) => (Widget)left + right;

    // --- [PLACEMENT]

    internal Fin<Transform> Placed(ScalarScope scope)
        => Motions.FoldM(Transform.Identity, (outer, motion) => motion.Placed(scope).Map(inner => outer * inner)).As().Map(moved => Frame switch {
            PartFrame.Model { Plane: var plane } => moved * Transform.PlaneToPlane(Plane.WorldXY, plane),
            PartFrame.Sized { Plane: var plane } => moved * Transform.PlaneToPlane(Plane.WorldXY, plane),
            PartFrame.Facing { Origin: var origin } => moved * Transform.Translation(origin.Value(scope) - Point3d.Origin),
        });

    internal Point3d Anchor(ScalarScope scope)
        => Placed(scope).Map(moved => moved * Primitives.Filter(static primitive => primitive is not Primitive.Geometry).Bind(static primitive => primitive.Positions).Head.Map(place => place.Value(scope)).IfNone(Point3d.Origin)).IfFail(Point3d.Origin);

    internal Option<PointRequest> Held(ScalarScope scope, PickMoment on, Func<IO<Unit>, IO<Unit>> together)
        => Input is PartInput.Hold { Drag: var drag } ? Some(new PointRequest {
            Guide = drag.Guide with { Constraint = drag.Guide.Constraint || drag.Path(scope, Anchor(scope)) },
            Base = Some(drag.Base.Map(place => place.Value(scope)).IfNone(Anchor(scope))),
            Distance = drag.Distance,
            On = on,
            SnapPoints = drag.SnapPoints,
            ConstructionPoints = drag.ConstructionPoints,
            Handlers = [PointHandler.MouseMove(move => together(Moved(scope, move.Point, EditPhase.Preview)))],
        }) : None;

    internal IO<Unit> Moved(ScalarScope scope, Point3d to, EditPhase phase)
        => Input switch {
            PartInput.Hold { Drag: var drag } => IO.lift(drag.Written(scope, Anchor(scope), to, phase)).Bind(static writes => writes.Traverse(static write => write).As()).Map(static _ => unit),
            PartInput.Passive or PartInput.Press or PartInput.Choose or PartInput.Enclose or PartInput.Carry => unitIO,
        };

    internal Option<Key> Keyed => (Input.Held || Step).Map(static bound => bound.Key);
}
