using System.Numerics;
using MathNet.Numerics;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MasonryRingTests {

    // --- [LIMITS]

    [Fact]
    public void AUnitSemicircleReachesHeymansThicknessAtCollapse() {
        const int Blocks = 180;
        double sweep = double.Pi / Blocks;
        Seq<double> angles = toSeq(Generate.LinearSpaced(Blocks + 1, double.Pi, 0d));
        Func<double, Fin<MasonryRing>> ring = thickness => {
            double inner = 1 - thickness / 2;
            double outer = 1 + thickness / 2;
            double centroid = (1 + thickness * thickness / 12) * double.Sin(sweep / 2) / (sweep / 2);
            return MasonryRing.Validated(
                angles.Map(angle => new Joint(Complex.FromPolarCoordinates(inner, angle), Complex.FromPolarCoordinates(outer, angle))),
                angles.Zip(angles.Tail, (first, next) => Seq(new Load(Complex.FromPolarCoordinates(centroid, (first + next) / 2), new(0, -sweep * thickness)))),
                1e-9);
        };

        double limit = MasonryRing.Critical(ring, ParameterSpan.Validated(0.09, 0.13).ThrowIfFail(), ThrustBand.Ring, 1e-7, TestContext.Current.CancellationToken).ThrowIfFail();

        Assert.Equal(0.1075, limit, 0.0015);
    }

    [Fact]
    public void TheCrownMomentBoundsHorizontalThrustByTheTwoExtremeRisesOfTheMiddleThird() {
        MasonryRing ring = MasonryRing.Validated(
            [new(new(0, -1), new(0, 1)), new(new(2, 1), new(2, 3)), new(new(4, -1), new(4, 1))],
            [[new(new(1, 1), -Complex.ImaginaryOne)], [new(new(3, 1), -Complex.ImaginaryOne)]], 1e-9).ThrowIfFail();

        (Option<ThrustLine> least, Option<ThrustLine> greatest) = ring.Range(TestContext.Current.CancellationToken, ThrustBand.MiddleThird).ThrowIfFail();

        Assert.Equal(3d / 8, least.ToFin().ThrowIfFail().Thrust, 1e-8);
        Assert.Equal(3d / 4, greatest.ToFin().ThrowIfFail().Thrust, 1e-8);
    }

    [Fact]
    public void AnInvertedArchCannotCarryDownwardLoadsInCompression() {
        MasonryRing inverted = MasonryRing.Validated(
            [new(new(0, -1), new(0, 1)), new(new(2, -3), new(2, -1)), new(new(4, -1), new(4, 1))],
            [[new(new(1, -1), -Complex.ImaginaryOne)], [new(new(3, -1), -Complex.ImaginaryOne)]], 1e-9).ThrowIfFail();

        inverted.Range(TestContext.Current.CancellationToken, ThrustBand.Ring).RequireFailure().Single<GeometryError.Unstable<int>>();
    }

    [Fact]
    public void ACancelledSectionCalculationCannotBeReportedAsAnUnstableArch() {
        ParameterSpan span = ParameterSpan.Validated(0.1, 0.2).ThrowIfFail();

        Fin<double> limit = MasonryRing.Critical(static _ => Errors.Cancelled, span, ThrustBand.Ring, 1e-6, TestContext.Current.CancellationToken);

        Assert.True(limit.RequireFailure().Is(Errors.Cancelled));
    }

    // --- [CATENARY]

    [Fact]
    public void CatenaryRingCarriesItsOwnWeightAlongItsCenterLine() {
        const double Parameter = 1d;
        const double Thickness = 0.04d;
        const int Blocks = 300;
        double length = 2d * Parameter * double.Sinh(1.5d / Parameter);
        Seq<double> arcs = toSeq(Generate.LinearSpaced(Blocks + 1, -length / 2d, length / 2d));
        Func<double, Complex> center = arc => new Complex(Parameter * double.Asinh(arc / Parameter), -double.Sqrt(Parameter * Parameter + arc * arc));
        Func<double, Complex> normal = arc => new Complex(arc, Parameter) / double.Sqrt(Parameter * Parameter + arc * arc);
        Func<double, double> curvature = arc => Parameter / (Parameter * Parameter + arc * arc);
        MasonryRing ring = MasonryRing.Validated(
                arcs.Map(arc => new Joint(center(arc) - normal(arc) * (Thickness / 2d), center(arc) + normal(arc) * (Thickness / 2d))),
                arcs.Zip(arcs.Tail, (first, next) => Seq(Load.Weight(Thickness * (next - first), new Complex(
                        Integrate.GaussKronrod(arc => (center(arc) + normal(arc) * (curvature(arc) * Thickness * Thickness / 12d)).Real, first, next),
                        Integrate.GaussKronrod(arc => (center(arc) + normal(arc) * (curvature(arc) * Thickness * Thickness / 12d)).Imaginary, first, next)) / (next - first), 1d).ThrowIfFail())),
                1e-9)
            .ThrowIfFail();
        ThrustLine line = ring.Thrust(Thickness * Parameter, 0d, 0d).ThrowIfFail();
        Assert.All(line.Joints, static joint => Assert.InRange(joint.Eccentricity, -0.02d, 0.02d));
        Assert.All(line.Joints, static joint => Assert.True(joint.Normal > 0d));
    }
}
