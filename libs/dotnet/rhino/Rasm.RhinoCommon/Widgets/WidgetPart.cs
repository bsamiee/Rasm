using Rasm.RhinoCommon.Input;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Styling;
using Rhino;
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

    public sealed record Press(StateEdit Run) : PartInput {
        public Option<Key> Key { get; init; }
    }

    public sealed record Choose(Bound Of, double Value) : PartInput;

    public sealed record Hold(Drag Drag) : PartInput {
        public Option<(WidgetPart NegativeY, WidgetPart PositiveY)> Transverse { get; init; }
    }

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
    public WidgetStyle ReadoutStyle { get; init; } = WidgetStyle.Empty;
    public Option<string> Tooltip { get; init; }

    public Option<Key> HoverInstance { get; init; }
    public Option<Scalar> Shown { get; init; }
    public Option<WidgetPart> Group { get; init; }
    public Option<(Scalar Count, ScalarPoint Offset, Scalar Rotation)> Repeat { get; init; }
    public bool Enabled { get; init; } = true;
    internal object Identity { get; init; } = new();
    internal Option<Guid> Viewport { get; init; }

    internal Seq<Bound> Fields
        => (Primitives.Choose(static primitive => Optional(primitive as Primitive.Label)).Map(static label => label.Readout) + Readout.ToSeq())
            .Bind(static readout => readout.Runs.Choose(static run => Optional(run as ReadoutRun.Field)).Map(static bound => bound.Of));

    public static WidgetPart Anchored(Point3d at) => new() { Frame = new PartFrame.Model(new Plane(at, Vector3d.ZAxis)) };

    public static WidgetPart Crosshair(ScalarPoint at, Scalar radius)
        => new(new Primitive.Path(new ScalarPoint(-radius, 0d, 0d), new ScalarPoint(radius, 0d, 0d)),
            new Primitive.Path(new ScalarPoint(0d, -radius, 0d), new ScalarPoint(0d, radius, 0d))) { Frame = new PartFrame.Facing(at) };

    public WidgetPart While(Scalar shown) => this with { Shown = Some(Shown.Map(held => held * shown).IfNone(shown)) };

    public Scalar In(WidgetStyleState state) => new Scalar.State(this) { Test = Some(state) };

    public static Widget operator +(WidgetPart left, Widget right) => (Widget)left + right;

    // --- [PLACEMENT]

    internal Fin<Transform> Placed(ScalarScope scope)
        => Motions.FoldM(Transform.Identity, (outer, motion) => motion.Placed(scope).Map(inner => outer * inner)).As().Map(moved => Frame switch {
            PartFrame.Model { Plane: var plane } => moved * Transform.PlaneToPlane(Plane.WorldXY, plane),
            PartFrame.Sized { Plane: var plane } => moved * Transform.PlaneToPlane(Plane.WorldXY, plane),
            PartFrame.Facing { Origin: var origin } => moved * Transform.Translation(origin.Value(scope) - Point3d.Origin),
        });

    internal Point3d Anchor(ScalarScope scope)
        => Placed(scope).Map(moved => Anchor(scope, moved)).IfFail(Point3d.Origin);

    internal Point3d Anchor(ScalarScope scope, Transform placed)
        => placed * Primitives.Filter(static primitive => primitive is not Primitive.Geometry)
            .Bind(primitive => primitive.Positions(scope)).Head.IfNone(Point3d.Origin);

    internal IO<Option<(PointRequest Request, Func<PointPick, IO<Unit>> Commit)>> Held(RhinoDoc doc, ScalarScope scope, PickMoment moment,
        Func<IO<Unit>, IO<Unit>> together, Option<SolvedTheme> theme = default)
        => Input switch {
            PartInput.Hold { Drag: var drag } => drag.Requested(doc, scope, Anchor(scope), moment, together, theme).Map(Some),
            PartInput.Passive or PartInput.Press or PartInput.Choose or PartInput.Enclose or PartInput.Carry =>
                IO.pure(Option<(PointRequest, Func<PointPick, IO<Unit>>)>.None),
        };

    internal IO<Unit> Moved(ScalarScope scope, Point3d to, EditPhase phase)
        => Input switch {
            PartInput.Hold { Drag: var drag } => drag.Moved(scope, Anchor(scope), to, phase),
            PartInput.Passive or PartInput.Press or PartInput.Choose or PartInput.Enclose or PartInput.Carry => unitIO,
        };

    internal Option<Key> Keyed
        => (Input is PartInput.Press press ? press.Key : None) || (Input.Held || Step).Map(static bound => bound.Key);

    internal Option<Key> HoverKey {
        get {
            Option<Key> instance = HoverInstance | Group.Bind(static group => group.HoverInstance);
            return (Keyed | Group.Bind(static group => group.Keyed)).Map(key => instance.Map(part => part.Under(key)).IfNone(key)) | instance;
        }
    }

    internal bool SharesTarget(WidgetPart next)
        => HoverKey == next.HoverKey && ((Input, next.Input) switch {
            (PartInput.Choose first, PartInput.Choose second) => first.Of.Key == second.Of.Key && first.Value.Equals(second.Value),
            (PartInput.Press first, PartInput.Press second) => first.Key.IsSome || second.Key.IsSome ? first.Key == second.Key : first.Run == second.Run,
            _ => ReferenceEquals(Identity, next.Identity) || (Input == next.Input && Secondary == next.Secondary && Click == next.Click),
        });
}
