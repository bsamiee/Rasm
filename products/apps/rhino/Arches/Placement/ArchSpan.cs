using Rasm.Masonry.Arches;
using Rhino;

namespace Arches.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RingProportions(ArchRing Share) {
    public Option<double> Deepest { get; init; }

    private double LeastCrown { get; init; }

    public static RingProportions Of(ArchType type)
        => type.HasSkewback
            ? new(new ArchRing(0.1, 0.25)) { Deepest = Some(0.8), LeastCrown = 0.22 }
            : new(new ArchRing(1d / 12d, 0.25)) { Deepest = Some(0.8) };

    public ArchRing Sized(double span, double metres)
        => Share with {
            Crown = double.Max(Share.Crown * span, LeastCrown / metres),
            Joint = Share.Joint / metres,
            Step = Share.Step / metres,
            Depth = Deepest.Map(deepest => double.Min(Share.Depth * span, deepest / metres)).IfNone(Share.Depth * span),
        };

    public RingProportions Taking(ArchType type) {
        RingProportions next = Of(type);
        return this with { Share = Share with { Crown = next.Share.Crown }, LeastCrown = next.LeastCrown };
    }

    public RingProportions Remembered(ArchRing ring, double span, double metres, bool walled, bool typed) {
        ArchRing share = ring with { Crown = ring.Crown / span, Joint = ring.Joint * metres, Step = ring.Step * metres, Depth = ring.Depth / span };
        return walled || (!typed && Deepest.IsSome && ring.Depth.Equals(Sized(span, metres).Depth))
            ? this with { Share = share with { Depth = Share.Depth }, LeastCrown = 0d }
            : new(share);
    }
}

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchSpan {
    public Point3d Start { get; }
    public Point3d End { get; }
    public Vector3d Normal { get; }

    public static Fin<ArchSpan> Validated(Point3d start, Point3d end, Vector3d normal) => TryCreate(start, end, normal, out ArchSpan? span, out Fault<ArchReason>? fault) ? span : fault;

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
        => Turning.ToFin(Fault.Of(ArchReason.Degenerate, angle))
            .Bind(turning => Validated(Start, End, Vector3d.CrossProduct(Frame.XAxis, turning.XAxis * double.Cos(angle) + turning.YAxis * double.Sin(angle))));

    public Point3d At(double share) => new Line(Start, End).PointAt(share);

    public Plane Plan(double still) => new(At(still), Level(Frame.XAxis).IsTiny() ? Normal : Vector3d.ZAxis);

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
