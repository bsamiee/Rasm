using System.Numerics;

namespace Rasm.Geometry.Statics;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Joint(Complex Intrados, Complex Extrados) {
    public Complex Span => Extrados - Intrados;

    public Complex Middle => At(0d);

    public Complex At(double eccentricity) => Intrados + Span * ((1d + eccentricity) / 2d);
}

public sealed record JointThrust {
    public Joint Joint { get; }
    public Complex Force { get; }
    public double Eccentricity { get; }
    public double Normal { get; }
    public double Shear { get; }
    public Seq<JointThrust> Faces { get; }
    internal double HalfSpan { get; }

    internal JointThrust(Joint joint, Complex force, double eccentricity, int sense, Seq<JointThrust> faces) {
        Complex span = joint.Span;
        double length = Complex.Abs(span);
        Complex contact = span / length;
        (Joint, Force, Eccentricity, Normal, Shear, HalfSpan) = (joint, force, eccentricity, sense * contact.Cross(force), contact.Dot(force), length / 2d);
        Faces = faces;
    }

    internal Seq<JointThrust> Contacts => this.Cons(Faces);
    internal bool IsCompressed => Normal is > 0d and < double.PositiveInfinity && Complex.IsFinite(At) && Complex.IsFinite(Force);

    public double RequiredFriction => Faces.IsEmpty ? Normal > 0d ? double.Abs(Shear) / Normal : double.PositiveInfinity
        : Faces.Max(static face => face.RequiredFriction);
    public double EccentricOffset => Eccentricity * HalfSpan;
    public Complex At => Joint.At(Eccentricity);
    public double EdgeClearance => HalfSpan - double.Abs(EccentricOffset);

    public JointThrust Governing() => Faces.IsEmpty ? this
        : Faces.MaxBy(static face => (face.Normal <= 0d, face.Normal <= 0d ? -face.Normal : double.Abs(face.Eccentricity))) ?? this;
}

[ValueObject<double>]
[ValidationError<Fault<GeometryReason>>]
public sealed partial class ThrustBand {
    public static readonly ThrustBand MiddleThird = Create(1d / 3d);
    public static readonly ThrustBand Ring = Create(1d);

    [MethodShape]
    public static Fin<ThrustBand> Validated(double value) => TryCreate(value, out ThrustBand? band, out Fault<GeometryReason>? fault) ? band : fault;

    static partial void ValidateFactoryArguments(ref Fault<GeometryReason>? validationError, ref double value)
        => validationError = value is > 0d and <= 1d ? null : Fault.Of(GeometryReason.OutOfRange, value);
}

public sealed record ThrustLine {
    private readonly double _tolerance;

    public Funicular Polygon { get; }

    public Seq<JointThrust> Joints { get; }

    public Seq<Seq<Complex>> Paths { get; }

    public double Thrust { get; }

    internal ThrustLine(Funicular polygon, Seq<(JointThrust Joint, int Before)> crossings, int direction, double tolerance) {
        (Polygon, Joints, Thrust, _tolerance) = (polygon, crossings.Map(static crossing => crossing.Joint).Strict(), direction * polygon.Horizontal, tolerance);
        Paths = crossings.Zip(crossings.Tail, (start, end) =>
            start.Joint.At.Cons(polygon.Vertices.Skip(start.Before + 1).Take(end.Before - start.Before)).Add(end.Joint.At)).Strict();
    }

    public double RequiredFriction => Joints.Max(static joint => joint.RequiredFriction);

    public double Eccentricity => Joints.Bind(static joint => joint.Contacts).Max(static joint => joint.Normal switch {
        > 0d => double.Abs(joint.Eccentricity),
        _ => double.PositiveInfinity,
    });

    public double SafetyFactor => Factor(Eccentricity);

    internal static double Factor(double band) => band switch {
        > 0d => 1d / band,
        _ => double.PositiveInfinity,
    };

    public bool Contains(JointThrust joint, ThrustBand band)
        => joint.Contacts.ForAll(contact => contact.Normal > 0d && (double.Abs(contact.Eccentricity) - (double)band) * contact.HalfSpan <= _tolerance);

    public Seq<(int Joint, JointThrust Thrust)> Departures(ThrustBand band)
        => Joints.Map(static (thrust, index) => (Joint: index, Thrust: thrust))
            .Filter(row => !Contains(row.Thrust, band))
            .Strict();
}

public closed record ThrustAssessment(double SafetyFactor) {
    public sealed record Compression(ThrustLine Line, ThrustBand Band, ThrustLine Least, Option<ThrustLine> Greatest, double SafetyFactor)
        : ThrustAssessment(SafetyFactor);
    public sealed record Departure(ThrustLine Trial, double SafetyFactor) : ThrustAssessment(SafetyFactor);
}
