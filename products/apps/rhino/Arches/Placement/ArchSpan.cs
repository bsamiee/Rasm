using System.ComponentModel;
using Arches.Walls;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Units;
using Rhino;
using Rhino.DocObjects;

namespace Arches.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Where an arch stands: its two feet and the side it faces. Ground picked by a person, a line, the face of a wall and a row each lead to one")]
[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchSpan {
    public Point3d Start { get; }
    public Point3d End { get; }
    public Vector3d Normal { get; }

    public static Fin<ArchSpan> Validated(Point3d start, Point3d end, Vector3d normal) => TryCreate(start, end, normal, out ArchSpan? span, out Fault<ArchReason>? fault) ? span : fault;

    internal static ArchSpan Unit { get; } = Create(Point3d.Origin, new Point3d(1d, 0d, 0d), -Vector3d.YAxis);

    public double Length => Start.DistanceTo(End);

    [IgnoreMember]
    public Plane Frame => field.IsValid ? field : field = Framed(Start, End, Normal);

    public Option<Plane> Turning
        => Level(Frame.XAxis) switch {
            var level when !level.IsTiny() => Some(new Plane(Frame.Origin, level, Vector3d.CrossProduct(Frame.XAxis, level))),
            _ => None,
        };

    public Option<double> Tilt => Turning.Map(turning => double.Atan2(Frame.YAxis * turning.YAxis, Frame.YAxis * turning.XAxis));

    public double Heading => HeadingIn(Plan(0d));

    public ArchSpan Reversed => Create(End, Start, -Normal);

    private static Vector3d Level(Vector3d along) => Vector3d.CrossProduct(Vector3d.ZAxis, along);

    public Fin<ArchSpan> Tilted(double angle)
        => Turning.ToFin(Fault.Of(ArchReason.FeetMeet, angle))
            .Bind(turning => Validated(Start, End, Vector3d.CrossProduct(Frame.XAxis, turning.XAxis * double.Cos(angle) + turning.YAxis * double.Sin(angle))));

    public Point3d At(double share) => new Line(Start, End).PointAt(share);

    public double DistanceTo(Point3d at) => new Line(Start, End).DistanceTo(at, limitToFiniteSegment: true);

    public Plane Plan(double still) => new(At(still), Level(Frame.XAxis).IsTiny() ? Normal : Vector3d.ZAxis);

    internal double HeadingIn(Plane plane) => double.Atan2(Frame.XAxis * plane.YAxis, Frame.XAxis * plane.XAxis);

    public Fin<ArchSpan> Reaching(double length, double still = 0.5)
        => Fault.Unless(length > RhinoMath.ZeroTolerance && double.IsFinite(length) && double.IsFinite(still), ArchReason.FeetMeet, (length, still))
            .Bind(_ => Across(length, still));

    internal Fin<ArchSpan> Across(double distance, double still) {
        Point3d anchor = At(still);
        Vector3d reach = Frame.XAxis * distance;
        return Validated(anchor - reach * still, anchor + reach * (1d - still), distance < 0d ? -Normal : Normal);
    }

    public Fin<ArchSpan> Headed(double heading, double still) => Headed(heading, still, Plan(still));

    internal Fin<ArchSpan> Headed(double heading, double still, Plane plane) {
        Transform turn = Transform.Rotation(heading - HeadingIn(plane), plane.ZAxis, At(still));
        return Validated(turn * Start, turn * End, turn * Normal);
    }

    internal Fin<ArchSpan> Along(Line bay) {
        Vector3d direction = bay.UnitTangent;
        Vector3d level = Level(direction);
        Vector3d transported = Transform.Rotation(Frame.XAxis, direction, Point3d.Origin) * Normal;
        return Validated(bay.From, bay.To, transported).Bind(span =>
            Tilt.Filter(_ => !level.IsTiny()).Match(span.Tilted, () => span));
    }

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref Point3d start, ref Point3d end, ref Vector3d normal)
        => (validationError, normal) = Framed(start, end, normal) switch {
            { IsValid: true } frame => (null, frame.ZAxis),
            _ => (Fault.Of(ArchReason.FeetMeet, (start, end, normal)), normal),
        };

    private static Plane Framed(Point3d start, Point3d end, Vector3d normal) {
        Vector3d span = end - start;
        double length = span.Length;
        double normalLength = normal.Length;
        Vector3d up = Vector3d.CrossProduct(normal, span);
        double upLength = up.Length;
        return start.IsValid && end.IsValid && normal.IsValid
            && length > RhinoMath.ZeroTolerance && double.IsFinite(length)
            && normalLength > RhinoMath.ZeroTolerance && double.IsFinite(normalLength)
            && upLength > RhinoMath.ZeroTolerance * length * normalLength && double.IsFinite(upLength)
                ? new Plane(new Line(start, end).PointAt(0.5), span, up)
                : Plane.Unset;
    }
}

[Description("What a person picked to stand an arch on: a point, the view it was picked in, and the face and wall under it")]
internal sealed record ArchGround(Point3d Point, ViewFrame View, Option<(Point3d At, Plane Frame)> Face) {
    public Seq<Placed<double>> Courses { get; init; }
    public Option<(ObjectRevision Revision, double Depth)> Wall { get; init; }

    private const ObjectType Surfaces = ObjectType.Surface | ObjectType.Brep | ObjectType.Extrusion | ObjectType.Mesh | ObjectType.SubD;

    public static Fin<ArchGround> Of(PointPick pick, Option<ViewFrame> coordinates = default)
        => from view in (pick.View || coordinates).ToFin(Fault.Of(RhinoReason.Missing, nameof(PointPick.View)))
           from model in Fault.Unless(view.Space == Space.Model, ArchReason.ModelViewport, view.Viewport)
           from point in Fault.Ensure(pick.Resolved, static at => at.IsValid, ArchReason.FeetMeet)
           select Resolved(point, view, pick.Face) with {
               Wall = pick.Face.Bind(ArchWall.At),
               Courses = pick.Face.Map(static hit => ArchWall.CoursesOf(hit.Object)).IfNone([]),
           };

    public static ArchGround Resolved(Point3d point, ViewFrame view, Option<FaceHit> face)
        => new(point, view, face.Filter(Surface).Map(static hit => (hit.At, hit.Plane.IfNone(hit.Frame))));

    public static ViewFrame Coordinates => new(Guid.Empty, Plane.WorldXY) { Direction = -Vector3d.ZAxis };

    private Vector3d Right => Vector3d.CrossProduct(View.Direction, Vector3d.ZAxis);

    public bool FromAbove => double.Abs(View.Direction.Z) > Right.Length;
    public Plane Construction => View.ConstructionPlane;

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Facing
        => Face.Map(static hit => hit.Frame).Match(Some: On, None: () => FromAbove ? On(Construction) : Upright);

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Upright {
        get {
            Vector3d along = Unit(Right, Unit(new Vector3d(Construction.XAxis.X, Construction.XAxis.Y, 0d), Vector3d.XAxis));
            return (along, Vector3d.CrossProduct(along, Vector3d.ZAxis), Some(View.Direction));
        }
    }

    internal Fin<ArchSpan> Baseline(Line line, ArchPlane placement) {
        (Vector3d along, Vector3d normal, _) = placement.Laid(this);
        Vector3d direction = line.UnitTangent;
        Vector3d preferred = placement == ArchPlane.Vertical ? Vector3d.CrossProduct(direction, Vector3d.ZAxis) : normal;
        return ArchSpan.Validated(line.From, line.To, preferred).BindFail(_ => ArchSpan.Validated(line.From, line.To, placement == ArchPlane.Vertical
            ? normal : Vector3d.CrossProduct(direction, Vector3d.CrossProduct(normal, along))));
    }

    internal static bool Surface(FaceHit hit) => (hit.Object.ObjectType & Surfaces) is not ObjectType.None;

    public Point3d At(ArchPlane plane) => plane == ArchPlane.Facing ? Face.Map(static hit => hit.At).IfNone(Point) : Point;

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) On(Plane plane) {
        Vector3d normal = View.Direction * plane.Normal > 0d ? -plane.Normal : plane.Normal;
        Vector3d level = Vector3d.CrossProduct(Vector3d.ZAxis, normal);
        return (Unit(level, Unit(Right - normal * (Right * normal), plane.XAxis)), normal, Some(View.Direction));
    }

    private static Vector3d Unit(Vector3d along, Vector3d fallback) => along.IsTiny() ? fallback : along / along.Length;
}

[SmartEnum]
internal sealed partial class ArchPlane {
    public static readonly ArchPlane Facing = new(static ground => ground.Facing);
    public static readonly ArchPlane Vertical = new(static ground => ground.Upright);
    public static readonly ArchPlane CPlane = new(static ground => (ground.Construction.XAxis, ground.Construction.ZAxis, None));

    [UseDelegateFromConstructor]
    public partial (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Laid(ArchGround ground);
}
