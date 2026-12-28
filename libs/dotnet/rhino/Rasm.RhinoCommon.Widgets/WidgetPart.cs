using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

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
    public Seq<PartMotion> Motions { get; init; }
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
    public Option<Key> FocusKey { get; init; }
    public Option<Scalar> Shown { get; init; }
    public Option<WidgetPart> Group { get; init; }
    public Option<(Scalar Count, ScalarPoint Offset, Scalar Rotation)> Repeat { get; init; }
    public bool Enabled { get; init; } = true;
    public bool Output { get; init; }
    internal object Identity { get; init; } = new();
    internal Option<Guid> Viewport { get; init; }
    internal bool IsMenu { get; init; }
    internal WidgetStyleSheet StyleScope { get; init; } = WidgetStyleSheet.Empty;

    internal Seq<Bound> Fields
        => (toSeq(Primitives.OfType<Primitive.Label>().Select(static label => label.Readout)) + Readout.ToSeq()).Bind(static readout => readout.Fields);

    public static WidgetPart Anchored(Point3d at) => new() { Frame = new PartFrame.Model(new Plane(at, Vector3d.ZAxis)) };

    public static WidgetPart Crosshair(ScalarPoint at, Scalar radius)
        => new(new Primitive.Path(new ScalarPoint(-radius, 0d, 0d), new ScalarPoint(radius, 0d, 0d)),
            new Primitive.Path(new ScalarPoint(0d, -radius, 0d), new ScalarPoint(0d, radius, 0d))) { Frame = new PartFrame.Facing(at) };

    [Description("A rectangle on the screen around a place, its middle and size in points. Labels that stand on it come after it in the widget, as one drawn before it moves aside or goes")]
    public static WidgetPart Plate(ScalarPoint at, Vector2d middle, Vector2d size)
        => Plate(at, new ScalarPoint(middle.X, middle.Y, 0d), (size.X, size.Y));

    [Description("A rectangle on the screen around a place, its middle and size in points. Labels that stand on it come after it in the widget, as one drawn before it moves aside or goes")]
    public static WidgetPart Plate(ScalarPoint at, ScalarPoint middle, (Scalar Width, Scalar Height) size)
        => new(Primitive.Path.Rectangle(
            new ScalarPoint(middle.X - size.Width / 2d, middle.Y - size.Height / 2d, middle.Z),
            new ScalarPoint(middle.X + size.Width / 2d, middle.Y + size.Height / 2d, middle.Z)) with { ScreenRectangle = true }) {
            Role = WidgetRole.Readout, Frame = new PartFrame.Facing(at), Style = new WidgetStyle { Width = Some<Scalar>(0d), Reveal = WidgetReveal.Always },
        };

    public WidgetPart While(Scalar shown) => this with { Shown = Some(Shown.Map(held => held * shown).IfNone(shown)) };

    public WidgetPart In(Key occurrence) => this with {
        HoverInstance = Some(Occurrence.Map(child => child.Under(occurrence)).IfNone(occurrence)),
        FocusKey = FocusKey.Map(focus => focus.Under(occurrence)),
    };

    public static Widget operator +(WidgetPart left, Widget right) => (Widget)left + right;

    // --- [READINGS]

    [Description("1 while the part is in the state, 0 otherwise")]
    public Scalar In(WidgetStyleState state) => new Scalar.State(this, state);

    [Description("1 while the part is in one of the states, 0 otherwise, passing between the two as its style changes")]
    public Scalar Eased(params Seq<WidgetStyleState> states) => new Scalar.StateWeight(this, states);

    [Description("Length of one point of the screen where the part stands, in units of the model")]
    public Scalar PointLength() => new Scalar.PointAt(this);

    [Description("Distance of the pointer from the part, or from a place in it, in points")]
    public Scalar PointerDistance(Option<ScalarPoint> at = default) => new Scalar.Proximity(this) { At = at };

    [Description("1 while nothing in the model hides the origin of the part, 0 otherwise")]
    public Scalar Seen() => new Scalar.Seen(this);

    [Description("1 while this part stands outside the viewport and the other one inside it, 0 otherwise")]
    public Scalar GivesWayTo(WidgetPart other) => new Scalar.Taken(this, other);

    // --- [PLACEMENT]

    internal Fin<Transform> Placed(ScalarScope scope)
        => PartMotion.Placement(scope, Motions).Map(moved => moved * Frame switch {
            PartFrame.Model { Plane: var plane } => Transform.PlaneToPlane(Plane.WorldXY, plane),
            PartFrame.Sized { Plane: var plane } => Transform.PlaneToPlane(Plane.WorldXY, plane),
            PartFrame.Facing { Origin: var origin } => Transform.Translation(origin.Value(scope) - Point3d.Origin),
        });

    internal Point3d Anchor(ScalarScope scope)
        => Placed(scope).Map(moved => Anchor(scope, moved)).IfFail(Point3d.Origin);

    internal Point3d Anchor(ScalarScope scope, Transform placed)
        => placed * Primitives.Filter(static primitive => primitive is not Primitive.Geometry)
            .Bind(primitive => primitive.Positions(scope)).Head.IfNone(Point3d.Origin);

    // --- [TARGETS]

    internal Option<Key> Keyed
        => (Input is PartInput.Press press ? press.Key : None) || (Input.Held || Step).Map(static bound => bound.Key);

    private Option<Key> Occurrence => HoverInstance || Group.Bind(static group => group.HoverInstance);

    internal Option<Key> StableTarget
        => FocusKey || (Keyed || (Scroll || Fields.Head).Map(static target => target.Key))
            .Map(key => Occurrence.Map(instance => instance.Under(key)).IfNone(key)) || Occurrence;

    internal Option<Key> HoverKey
        => (Keyed || Group.Bind(static group => group.Keyed)).Map(key => Occurrence.Map(part => part.Under(key)).IfNone(key)) || Occurrence;

    internal bool SharesTarget(WidgetPart next)
        => Viewport == next.Viewport && FocusKey == next.FocusKey && StableTarget == next.StableTarget && Keyed == next.Keyed
            && (Input, next.Input) switch {
                (PartInput.Choose first, PartInput.Choose second) => first.Of.Key == second.Of.Key && first.Value.Equals(second.Value),
                (PartInput.Press first, PartInput.Press second) => (FocusKey | first.Key).IsSome || first.Run == second.Run,
                _ => ((FocusKey.IsSome || ReferenceEquals(Identity, next.Identity)) && Input.GetType() == next.Input.GetType())
                    || (Input == next.Input && Secondary == next.Secondary && Click == next.Click),
            };
}
