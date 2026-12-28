using System.ComponentModel;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rhino.DocObjects;
using Rhino.UI.Gumball;
using UnitsNet;

namespace Rasm.RhinoCommon.Widgets.Gumballs;

// --- [TYPES] ---------------------------------------------------------------------------

public enum GumballGripDirections { ControlPolygon, Tangents, Extrapolated }

[Description("""
    Directions a control point can be dragged along beside the axes of the gumball: across a surface, or along each edge of a SubD vertex, and out along the normal.
    A direction that is not to be had is unset
    """)]
public sealed record GumballDirections {
    private GumballDirections(Vector3d normal, Seq<Vector3d> along, bool compass) => (Normal, Along, IsCompass) = (normal, along, compass);

    public Vector3d Normal { get; }

    [Description("East, west, north and south of a surface, or one for each edge")]
    public Seq<Vector3d> Along { get; }

    public Seq<uint> EdgeIds { get; private init; }
    public Option<int> ActiveEdge { get; init; }

    private bool IsCompass { get; }

    public static GumballDirections Compass(Vector3d east, Vector3d west, Vector3d north, Vector3d south, Vector3d normal) => new(normal, Seq(east, west, north, south), compass: true);

    public static GumballDirections Edges(Vector3d normal, Seq<(uint Id, Vector3d Along)> edges)
        => new(normal, edges.Map(static edge => edge.Along).Strict(), compass: false) { EdgeIds = edges.Map(static edge => edge.Id).Strict() };

    public static Option<GumballDirections> Of(GripObject grip, GumballGripDirections policy = GumballGripDirections.ControlPolygon, bool wrap = false) {
        bool evaluated = grip.GetGripDirections(out Vector3d u, out Vector3d v, out Vector3d normal);
        Vector3d n = evaluated ? normal : Vector3d.Unset;
        return (policy is not GumballGripDirections.Tangents && grip.Owner?.Geometry is SubD subd ? Optional(subd.Vertices.Find(grip.SubDComponentId)) : None)
            .Filter(static vertex => vertex is not { IsSmooth: true, EdgeCount: 4, FaceCount: 4 })
            .Map(vertex => Edges(n, toSeq(vertex.Edges).Map(edge => (edge.Id,
                Visible((edge.VertexFrom.Id == vertex.Id ? edge.VertexTo : edge.VertexFrom).ControlNetPoint - vertex.ControlNetPoint))).Strict()))
            .IfNone(() => Compass(
                Toward(grip, 1, 0, evaluated ? u : Vector3d.Unset, policy, wrap), Toward(grip, -1, 0, evaluated ? -u : Vector3d.Unset, policy, wrap),
                Toward(grip, 0, 1, evaluated ? v : Vector3d.Unset, policy, wrap), Toward(grip, 0, -1, evaluated ? -v : Vector3d.Unset, policy, wrap), n))
            .Available;
    }

    public Option<Plane> At(Point3d point) {
        Seq<Vector3d> axes = Along.Add(Normal).Filter(Usable).Strict();
        return Usable(Normal)
            ? axes.Map(along => Vector3d.CrossProduct(Normal, along)).Filter(Usable)
                .Map(cross => new Plane(point, Vector3d.CrossProduct(cross, Normal), cross)).Find(static plane => plane.IsValid)
                || Conversions.Present(new Plane(point, Normal))
            : axes.Head.Bind(first => axes.Tail.Map(second => new Plane(point, first, second)).Find(static plane => plane.IsValid)
                || Conversions.Present(new Plane(point, first)));
    }

    internal Option<GumballDirections> Available => Conversions.Present(Along.Add(Normal).Exists(Usable), this);

    internal Seq<Vector3d> EdgeVectors => IsCompass ? [] : Along.Map(Visible).Strict();

    internal rhino_gumball_uvn Lowered {
        get {
            Vector3d Side(int index) => IsCompass ? Visible(Along[index]) : Vector3d.Unset;
            return new() { east = Side(0), west = Side(1), north = Side(2), south = Side(3), normal = Visible(Normal), active_edge = ActiveEdge.IfNone(-1) };
        }
    }

    private static Vector3d Toward(GripObject grip, int r, int s, Vector3d tangent, GumballGripDirections policy, bool wrap) {
        Point3d at = grip.CurrentLocation;
        Option<Vector3d> Neighbor(int dr, int ds) => Optional(grip.NeighborGrip(dr, ds, 0, wrap)).Map(next => next.CurrentLocation - at).Filter(Usable);
        return policy switch {
            GumballGripDirections.ControlPolygon => Neighbor(r, s).IfNone(Vector3d.Unset),
            GumballGripDirections.Tangents => Visible(tangent),
            GumballGripDirections.Extrapolated => (Neighbor(r, s) || Neighbor(-r, -s).Map(static along => -along)).IfNone(() => Visible(tangent)),
        };
    }

    private static bool Usable(Vector3d direction) => direction.IsValid && !direction.IsZero;

    private static Vector3d Visible(Vector3d direction) => Usable(direction) ? direction : Vector3d.Unset;
}

public enum GumballAction {
    Rest = (int)rhino_gumball_action.rest,
    Translate = (int)rhino_gumball_action.translate,
    Rotate = (int)rhino_gumball_action.rotate,
    Scale = (int)rhino_gumball_action.scale,
    Extrude = (int)rhino_gumball_action.extrude,
    Cut = (int)rhino_gumball_action.cut,
    Extend = (int)rhino_gumball_action.extend,
    Loft = (int)rhino_gumball_action.loft,
}

[Flags]
public enum GumballEdits {
    None = (int)rhino_gumball_edit_flags.none,
    Copy = (int)rhino_gumball_edit_flags.copy,
    Separate = (int)rhino_gumball_edit_flags.separate,
    Open = (int)rhino_gumball_edit_flags.open,
    BothSides = (int)rhino_gumball_edit_flags.both_sides,
    Boss = (int)rhino_gumball_edit_flags.boss,
    Split = (int)rhino_gumball_edit_flags.split,
}

[Description("What a drag of the gumball did, while it goes on as at its end")]
public sealed record GumballMove(Transform Moved, GumballFrame Frame, GumballMode Mode) {
    private const int Normal = 4;

    [Description("Which of the directions was dragged, by its place in Along, and the normal after the last of them")]
    public Option<int> Direction { get; init; }

    [Description("A command the person typed in place of a drag")]
    public Option<string> Command { get; init; }

    public bool Relocating { get; init; }
    public bool Resting => !Relocating && Action is GumballAction.Rest && Delta.IsIdentity;
    public required GumballFrame Baseline { get; init; }
    public Transform Prior { get; init; } = Transform.Identity;
    public required Transform Delta { get; init; }
    public Option<Guid> Viewport { get; init; }
    public Seq<ObjectReference> Subjects { get; init; }
    public Option<Axes> Extend { get; init; }
    public GumballAction Action { get; init; }
    public GumballEdits Edits { get; init; }
    public Option<Vector3d> Along { get; init; }

    [Description("How far the gumball went in the model, in its units, unless it turned or scaled")]
    public Option<Vector3d> Displacement { get; init; }

    public Option<Angle> Turn { get; init; }

    [Description("How much a scaling stretched along each axis of the frame")]
    public Option<Vector3d> Factors { get; init; }

    public Option<Transform> ObjectTransform => Conversions.Present(!Relocating && Action is GumballAction.Translate or GumballAction.Rotate or GumballAction.Scale, Moved);

    public Transform DeltaAt(Plane plane)
        => (Relocating, Resting, Action) switch {
            (true, _, _) or (_, true, _) => Transform.Identity,
            (_, _, GumballAction.Translate) => Delta,
            _ => Transform.PlaneToPlane(Baseline.Plane, plane) * Delta * Transform.PlaneToPlane(plane, Baseline.Plane),
        };

    [Description("The same move for each frame about its own origin, as when several objects turn each in place")]
    public Seq<(ObjectReference Subject, Transform Moved)> Transforms(Seq<GumballRequest> frames)
        => ObjectTransform.ToSeq().Bind(_ => frames.Bind(held => {
            Transform moved = DeltaAt(held.Frame.Plane) * Prior;
            return held.Subjects.Map(subject => (subject, moved));
        }));

    [Description("The transform a gumball's own rules give for going from one frame to another")]
    public static unsafe IO<Transform> Between(GumballFrame from, GumballFrame to, GumballScaleMode mode)
        => IO.lift(() => Native.Available ? Native.Value<Transform>(mode, transform => {
            rhino_gumball_frame first = GumballFrames.Lowered(from);
            rhino_gumball_frame last = GumballFrames.Lowered(to);
            return WidgetNative.rhino_gumball_frame_xform_read(&first, &last, mode, transform);
        }) : Fault.Of(RhinoReason.Unavailable, mode)).OnMainThread;

    internal static Option<Vector3d> Axis(GumballMode mode, Plane basis) => mode switch {
        GumballMode.TranslateX or GumballMode.ScaleX or GumballMode.RotateX or GumballMode.ExtrudeX or GumballMode.CutX => Some(basis.XAxis),
        GumballMode.TranslateY or GumballMode.ScaleY or GumballMode.RotateY or GumballMode.ExtrudeY or GumballMode.CutY => Some(basis.YAxis),
        GumballMode.TranslateZ or GumballMode.ScaleZ or GumballMode.RotateZ or GumballMode.ExtrudeZ or GumballMode.CutZ => Some(basis.ZAxis),
        _ => None,
    };

    [Description("With the action and the measure a drag of this kind has between two frames")]
    internal GumballMove Measured() {
        Plane start = Baseline.Plane;
        return Mode switch {
            GumballMode.None or GumballMode.Menu => this,
            >= GumballMode.TranslateXY and <= GumballMode.TranslateZX when !Delta.IsTranslation => Scaled(),
            >= GumballMode.TranslateFree and <= GumballMode.TranslateZX => Shifted(GumballAction.Translate),
            >= GumballMode.ScaleX and <= GumballMode.ScaleZX => Scaled(),
            GumballMode.RotateX => Turned(start.YAxis, Frame.Plane.YAxis, start.XAxis),
            GumballMode.RotateY => Turned(start.ZAxis, Frame.Plane.ZAxis, start.YAxis),
            GumballMode.RotateZ => Turned(start.XAxis, Frame.Plane.XAxis, start.ZAxis),
            >= GumballMode.ExtrudeX and <= GumballMode.ExtrudeZ => Shifted(GumballAction.Extrude),
            >= GumballMode.CutX and <= GumballMode.CutZ => Shifted(GumballAction.Cut),
        };

        GumballMove Shifted(GumballAction action) => this with { Action = action, Displacement = Frame.Plane.Origin - start.Origin };

        GumballMove Scaled() => this with {
            Action = GumballAction.Scale,
            Factors = new Vector3d(Delta * start.XAxis * start.XAxis, Delta * start.YAxis * start.YAxis, Delta * start.ZAxis * start.ZAxis),
        };

        GumballMove Turned(Vector3d from, Vector3d to, Vector3d normal) => this with {
            Action = GumballAction.Rotate,
            Turn = Conversions.Present(Vector3d.VectorAngle(from, to, normal)).Map(static angle => Angle.FromRadians(double.Ieee754Remainder(angle, Math.Tau))),
        };
    }

    internal static GumballMove Raised(rhino_gumball_drag move, Option<GumballDirections> directions, Seq<ObjectReference> subjects) {
        GumballAction action = (GumballAction)move.action;
        bool rests = action is GumballAction.Rest;
        bool turned = move.mode is >= GumballMode.RotateX and <= GumballMode.RotateZ;
        bool scaled = !turned && (action is GumballAction.Scale || move.mode is >= GumballMode.ScaleX and <= GumballMode.ScaleZX);
        return new(move.xform, GumballFrames.Raised(move.frame), move.mode) {
            Direction = move.direction_kind switch {
                rhino_gumball_direction_kind.none => None,
                rhino_gumball_direction_kind.compass when move.direction_slot is Normal => directions.Map(static held => held.Along.Count),
                rhino_gumball_direction_kind.compass or rhino_gumball_direction_kind.edge => move.direction_slot,
            },
            Relocating = move.relocating,
            Baseline = GumballFrames.Raised(move.baseline),
            Prior = move.prior,
            Delta = move.delta,
            Viewport = Conversions.Present(move.viewport),
            Subjects = subjects,
            Extend = GumballFrames.Extension(move.frame),
            Action = action,
            Edits = (GumballEdits)move.edits,
            Along = Conversions.Present(move.along).Filter(static along => !along.IsZero),
            Displacement = Conversions.Present(move.displacement).Filter(_ => !rests && !turned && !scaled),
            Turn = Conversions.Present(move.radians).Filter(_ => !rests && turned).Map(static radians => Angle.FromRadians(radians)),
            Factors = Conversions.Present(move.factors).Filter(_ => !rests && scaled),
        };
    }
}
