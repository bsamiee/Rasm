using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry.Paths;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EllipticalArc(
    Complex Center,
    [property: Description("Half axis at angle 0")] Complex AxisX,
    [property: Description("Half axis a quarter turn on")] Complex AxisY,
    [property: Description("Radians from the first half axis toward the second")] double Start,
    [property: Description("Radians the arc turns through, negative from the second half axis toward the first")] double Sweep) {
    internal Seq<double> Turns
        => Seq(double.Atan2(AxisY.Real, AxisX.Real), double.Atan2(AxisY.Imaginary, AxisX.Imaginary))
            .Bind(static angle => Seq(angle, angle + double.Pi))
            .Map(angle => Euclid.Modulus((angle - Start) * double.Sign(Sweep), double.Tau) / double.Abs(Sweep))
            .Filter(static share => share is > 0d and < 1d);

    public Complex At(double share) {
        (double sine, double cosine) = double.SinCos(Start + Sweep * share);
        return Center + cosine * AxisX + sine * AxisY;
    }

    internal Complex Slope(double share) {
        (double sine, double cosine) = double.SinCos(Start + Sweep * share);
        return Sweep * (cosine * AxisY - sine * AxisX);
    }

    internal Seq<VectorSegment> Cubics(Complex end, double tolerance) {
        double radius = double.Max(Complex.Abs(AxisX), Complex.Abs(AxisY));
        double quarters = double.Abs(Sweep) / (double.Pi / 2d);
        double stray = 2d / 27d / double.Pow(double.Cos(double.Pi / 8d), 2d) * radius / double.MaxNumber(tolerance, radius * Precision.DoublePrecision);
        int count = int.Max(1, (int)double.Ceiling(double.Max(quarters - 1e-9d, quarters * double.Pi / 8d * double.RootN(stray, 6))));
        double handle = 4d / 3d * double.Tan(Sweep / count / 4d) / Sweep;
        return toSeq(Enumerable.Range(0, count)).Map<VectorSegment>(index => {
            (double from, double to) = ((double)index / count, (index + 1d) / count);
            Complex last = index == count - 1 ? end : At(to);
            return new VectorSegment.Cubic(At(from) + handle * Slope(from), last - handle * Slope(to), last);
        }).Strict();
    }
}
