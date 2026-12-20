using Rhino;

namespace Arches.Modeling.Placement;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchSpan {
    public Point3d Start { get; }
    public Point3d End { get; }
    public Vector3d Normal { get; }

    public double Length => Start.DistanceTo(End);

    [IgnoreMember]
    public Plane Frame => field.IsValid ? field : field = Framed(Start, End, Normal);

    private static Vector3d Level(Vector3d along) => Vector3d.CrossProduct(Vector3d.ZAxis, along);

    public Option<Plane> Turning
        => Level(Frame.XAxis) switch {
            var level when !level.IsTiny() => Some(new Plane(Frame.Origin, level, Vector3d.CrossProduct(Frame.XAxis, level))),
            _ => None,
        };

    public Option<double> Tilt => Turning.Map(turning => double.Atan2(Frame.YAxis * turning.YAxis, Frame.YAxis * turning.XAxis));

    public Fin<ArchSpan> Tilted(double angle)
        => Turning.ToFin(Fault.Of(ArchReason.Degenerate, angle))
            .Bind(turning => Validated(Start, End, Vector3d.CrossProduct(Frame.XAxis, turning.XAxis * double.Cos(angle) + turning.YAxis * double.Sin(angle))));

    // --- [PLAN]

    public Point3d At(double share) => new Line(Start, End).PointAt(share);

    public Plane Plan(double still) => new(At(still), Level(Frame.XAxis).IsTiny() ? Normal : Vector3d.ZAxis);

    public double Heading => HeadingIn(Plan(0d));

    internal double HeadingIn(Plane plane) => double.Atan2(Frame.XAxis * plane.YAxis, Frame.XAxis * plane.XAxis);

    public Fin<ArchSpan> Reaching(double length, double still = 0.5)
        => Fault.Unless(length > RhinoMath.ZeroTolerance && double.IsFinite(length) && double.IsFinite(still), ArchReason.Degenerate, (length, still))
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

    public ArchSpan Reversed => Create(End, Start, -Normal);

    internal Fin<ArchSpan> Along(Line bay) {
        Vector3d direction = bay.UnitTangent;
        Vector3d level = Level(direction);
        Vector3d transported = Transform.Rotation(Frame.XAxis, direction, Point3d.Origin) * Normal;
        return Validated(bay.From, bay.To, transported).Bind(span =>
            Tilt.Filter(_ => !level.IsTiny()).Match(span.Tilted, () => span));
    }

    public static Fin<ArchSpan> Validated(Point3d start, Point3d end, Vector3d normal) => TryCreate(start, end, normal, out ArchSpan? span, out Fault<ArchReason>? fault) ? span : fault;

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref Point3d start, ref Point3d end, ref Vector3d normal)
        => (validationError, normal) = Framed(start, end, normal) switch {
            { IsValid: true } frame => (null, frame.ZAxis),
            _ => (Fault.Of(ArchReason.Degenerate, (start, end, normal)), normal),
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
