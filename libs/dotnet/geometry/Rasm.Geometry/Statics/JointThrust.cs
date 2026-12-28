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
