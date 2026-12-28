using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rhino.DocObjects;
using Rhino.UI.Gumball;
using UnitsNet;

namespace Rasm.RhinoCommon.Input.Gumballs;

// --- [TYPES] ---------------------------------------------------------------------------

public enum GumballGripDirections { ControlPolygon, Tangents, Extrapolated }

public enum GumballCompassDirection { East, West, North, South, Normal }

public closed record GumballDirections {
    public sealed record Compass(Vector3d East, Vector3d West, Vector3d North, Vector3d South, Vector3d Normal) : GumballDirections;

    public sealed record Edges(Vector3d Normal, Seq<Vector3d> Along) : GumballDirections {
        public Seq<uint> EdgeIds { get; init; }
        public Option<int> ActiveEdge { get; init; }
    }

    public abstract Vector3d Normal { get; init; }

    public static Option<GumballDirections> Of(GripObject grip, GumballGripDirections policy = GumballGripDirections.ControlPolygon, bool wrap = false) {
        bool evaluated = grip.GetGripDirections(out Vector3d u, out Vector3d v, out Vector3d normal);
        Vector3d n = evaluated ? normal : Vector3d.Unset;
        return (policy is not GumballGripDirections.Tangents && grip.Owner?.Geometry is SubD subd ? Optional(subd.Vertices.Find(grip.SubDComponentId)) : None)
            .Filter(static vertex => vertex is not { IsSmooth: true, EdgeCount: 4, FaceCount: 4 })
            .Map<GumballDirections>(vertex => {
                Seq<SubDEdge> edges = toSeq(vertex.Edges).Strict();
                return new Edges(n, edges.Map(edge => Visible((edge.VertexFrom.Id == vertex.Id ? edge.VertexTo : edge.VertexFrom).ControlNetPoint - vertex.ControlNetPoint)).Strict()) {
                    EdgeIds = edges.Map(static edge => edge.Id).Strict(),
                };
            })
            .IfNone(() => new Compass(
                Toward(grip, 1, 0, evaluated ? u : Vector3d.Unset, policy, wrap), Toward(grip, -1, 0, evaluated ? -u : Vector3d.Unset, policy, wrap),
                Toward(grip, 0, 1, evaluated ? v : Vector3d.Unset, policy, wrap), Toward(grip, 0, -1, evaluated ? -v : Vector3d.Unset, policy, wrap), n))
            .Available;
    }

    public Option<Plane> At(Point3d point) {
        Seq<Vector3d> axes = Axes.Filter(Usable).Strict();
        return Usable(Normal)
            ? axes.Map(along => Vector3d.CrossProduct(Normal, along)).Filter(Usable)
                .Map(cross => new Plane(point, Vector3d.CrossProduct(cross, Normal), cross)).Find(static plane => plane.IsValid)
                || Conversions.Present(new Plane(point, Normal))
            : axes.Head.Bind(first => axes.Tail.Map(second => new Plane(point, first, second)).Find(static plane => plane.IsValid)
                || Conversions.Present(new Plane(point, first)));
    }

    internal Option<GumballDirections> Available => Conversions.Present(Axes.Exists(Usable), this);

    internal Seq<Vector3d> EdgeVectors => this is Edges edges ? edges.Along.Map(Visible).Strict() : [];

    internal rhino_gumball_uvn Lowered => this switch {
        Compass held => new() {
            east = Visible(held.East), west = Visible(held.West), north = Visible(held.North), south = Visible(held.South), normal = Visible(held.Normal), active_edge = -1,
        },
        Edges held => new() {
            east = Vector3d.Unset, west = Vector3d.Unset, north = Vector3d.Unset, south = Vector3d.Unset, normal = Visible(held.Normal), active_edge = held.ActiveEdge.IfNone(-1),
        },
    };

    private Seq<Vector3d> Axes => this switch {
        Compass held => Seq(held.East, held.West, held.North, held.South, held.Normal),
        Edges held => held.Along.Add(held.Normal),
    };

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

public closed record GumballPick {
    public sealed record Handle(GumballMode Mode) : GumballPick;

    public sealed record Direction(int Slot, Vector3d Along) : GumballPick {
        public Option<GumballCompassDirection> Compass { get; init; }
        public Option<uint> EdgeId { get; init; }
    }
}

public closed record GumballMeasurement {
    public sealed record Displacement(Vector3d World) : GumballMeasurement;

    public sealed record Turn(Angle Angle) : GumballMeasurement;

    public sealed record Ratios(Vector3d Factors) : GumballMeasurement;
}

public sealed record GumballMove(Transform Moved, GumballFrame Frame, GumballPick By) {
    public Option<string> Command { get; init; }
    public bool Relocating { get; init; }
    public bool Resting => !Relocating && Action is GumballAction.Rest && Delta.IsIdentity;
    public required GumballFrame Baseline { get; init; }
    public Transform Prior { get; init; } = Transform.Identity;
    public required Transform Delta { get; init; }
    public Option<Guid> Viewport { get; init; }
    public Seq<GumballSubject> Subjects { get; init; }
    public Option<Axes> Extend { get; init; }
    public GumballAction Action { get; init; }
    public GumballEdits Edits { get; init; }
    public Option<Vector3d> Along { get; init; }
    public Option<GumballMeasurement> Measurement { get; init; }

    public Option<Transform> ObjectTransform => Conversions.Present(!Relocating && Action is GumballAction.Translate or GumballAction.Rotate or GumballAction.Scale, Moved);

    public Transform DeltaAt(Plane plane)
        => (Relocating, Resting, Action) switch {
            (true, _, _) or (_, true, _) => Transform.Identity,
            (_, _, GumballAction.Translate) => Delta,
            _ => Transform.PlaneToPlane(Baseline.Plane, plane) * Delta * Transform.PlaneToPlane(plane, Baseline.Plane),
        };

    public Seq<(GumballSubject Subject, Transform Moved)> Transforms(Seq<GumballPlacedFrame> frames)
        => ObjectTransform.ToSeq().Bind(_ => frames.Bind(held => {
            Transform moved = DeltaAt(held.Frame.Plane) * Prior;
            return held.Subjects.Map(subject => (subject, moved));
        }));

    internal static Option<Vector3d> Axis(GumballMode mode, Plane basis) => mode switch {
        GumballMode.TranslateX or GumballMode.ScaleX or GumballMode.RotateX or GumballMode.ExtrudeX or GumballMode.CutX => Some(basis.XAxis),
        GumballMode.TranslateY or GumballMode.ScaleY or GumballMode.RotateY or GumballMode.ExtrudeY or GumballMode.CutY => Some(basis.YAxis),
        GumballMode.TranslateZ or GumballMode.ScaleZ or GumballMode.RotateZ or GumballMode.ExtrudeZ or GumballMode.CutZ => Some(basis.ZAxis),
        _ => None,
    };

    internal static (GumballAction Action, Option<GumballMeasurement> Measurement) Measure(GumballMode mode, Plane baseline, Plane accepted, Transform delta)
        => mode switch {
            GumballMode.None or GumballMode.Menu => (GumballAction.Rest, None),
            >= GumballMode.TranslateXY and <= GumballMode.TranslateZX when !delta.IsTranslation => MeasuredScale(baseline, delta),
            >= GumballMode.TranslateFree and <= GumballMode.TranslateZX => (GumballAction.Translate, new GumballMeasurement.Displacement(accepted.Origin - baseline.Origin)),
            >= GumballMode.ScaleX and <= GumballMode.ScaleZX => MeasuredScale(baseline, delta),
            GumballMode.RotateX => MeasuredTurn(baseline.YAxis, accepted.YAxis, baseline.XAxis),
            GumballMode.RotateY => MeasuredTurn(baseline.ZAxis, accepted.ZAxis, baseline.YAxis),
            GumballMode.RotateZ => MeasuredTurn(baseline.XAxis, accepted.XAxis, baseline.ZAxis),
            >= GumballMode.ExtrudeX and <= GumballMode.ExtrudeZ => (GumballAction.Extrude, new GumballMeasurement.Displacement(accepted.Origin - baseline.Origin)),
            >= GumballMode.CutX and <= GumballMode.CutZ => (GumballAction.Cut, new GumballMeasurement.Displacement(accepted.Origin - baseline.Origin)),
        };

    private static (GumballAction, Option<GumballMeasurement>) MeasuredScale(Plane basis, Transform delta)
        => (GumballAction.Scale, new GumballMeasurement.Ratios(new(delta * basis.XAxis * basis.XAxis,
            delta * basis.YAxis * basis.YAxis, delta * basis.ZAxis * basis.ZAxis)));

    private static (GumballAction, Option<GumballMeasurement>) MeasuredTurn(Vector3d from, Vector3d to, Vector3d normal)
        => (GumballAction.Rotate, Conversions.Present(Vector3d.VectorAngle(from, to, normal))
            .Map<GumballMeasurement>(static angle => new GumballMeasurement.Turn(Angle.FromRadians(double.Ieee754Remainder(angle, Math.Tau)))));

    internal static GumballMove Raised(rhino_gumball_drag move, Option<GumballDirections> directions, Seq<GumballSubject> subjects) {
        GumballAction action = (GumballAction)move.action;
        GumballPick pick = move.direction_kind switch {
            rhino_gumball_direction_kind.none => new GumballPick.Handle(move.mode),
            rhino_gumball_direction_kind.compass => new GumballPick.Direction(move.direction_slot, move.along) { Compass = Some((GumballCompassDirection)move.direction_slot) },
            rhino_gumball_direction_kind.edge => new GumballPick.Direction(move.direction_slot, move.along) {
                EdgeId = directions.Bind(held => held is GumballDirections.Edges edges && move.direction_slot >= 0 && move.direction_slot < edges.EdgeIds.Count
                    ? Some(edges.EdgeIds[move.direction_slot]) : None),
            },
        };
        return new(move.xform, GumballFrames.Raised(move.frame), pick) {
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
            Measurement = (action, move.mode) switch {
                (GumballAction.Rest, _) => None,
                (_, >= GumballMode.RotateX and <= GumballMode.RotateZ) => Conversions.Present(move.radians).Map<GumballMeasurement>(static radians => new GumballMeasurement.Turn(Angle.FromRadians(radians))),
                (GumballAction.Scale, _) or (_, >= GumballMode.ScaleX and <= GumballMode.ScaleZX) => Conversions.Present(move.factors).Map<GumballMeasurement>(static factors => new GumballMeasurement.Ratios(factors)),
                _ => Conversions.Present(move.displacement).Map<GumballMeasurement>(static displacement => new GumballMeasurement.Displacement(displacement)),
            },
        };
    }
}
