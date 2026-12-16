using System.Numerics;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MasonryRingTests {

    // --- [HEYMAN]

    [Fact]
    public void SemicircleHoldsDownToHeymanLeastThicknessWithRuptureJointsNearFiftyFourDegrees() {
        const int Blocks = 180;
        CancellationToken token = TestContext.Current.CancellationToken;
        double least = Brent.FindRoot(thickness => Semicircle(thickness, Blocks, Seq<Load>(), at: 0).SafetyFactor(token).ThrowIfFail() - 1d, 0.09d, 0.13d, 1e-7);
        Assert.Equal(0.1075d, least, 0.0015d);
        Expect.FailedReason(Semicircle(least * 0.97d, Blocks, Seq<Load>(), at: 0).Range(token, ThrustBand.Ring), GeometryReason.Unstable);
        ThrustLine limit = Semicircle(least * 1.0001d, Blocks, Seq<Load>(), at: 0).Range(token, ThrustBand.Ring).ThrowIfFail().Least.ToFin().ThrowIfFail();
        int rupture = limit.Joints.Take(Blocks / 2).Map(static (joint, index) => (joint.Eccentricity, Index: index)).MinBy(static row => row.Eccentricity).Index;
        Assert.Equal(54.5d, 90d - 180d * rupture / Blocks, 2d);
        Assert.Equal(1d, limit.Joints[Blocks / 2].Eccentricity, 1e-3);
        Assert.Equal(1d, limit.Joints[0].Eccentricity, 1e-3);
    }

    // --- [CATENARY]

    [Fact]
    public void CatenaryRingCarriesItsOwnWeightAlongItsCenterLine() {
        const double Parameter = 1d;
        const double Thickness = 0.04d;
        const int Blocks = 300;
        CancellationToken token = TestContext.Current.CancellationToken;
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
        Assert.True(ring.SafetyFactor(token).ThrowIfFail() > 30d);
    }

    // --- [LOPSIDED]

    [Fact]
    public void LopsidedPointLoadBoundsThrustAtLinesTouchingTheRingAndBalancingEverySpringing() {
        const int Blocks = 48;
        const double Thickness = 0.15d;
        CancellationToken token = TestContext.Current.CancellationToken;
        Load point = new(Complex.FromPolarCoordinates(1d + Thickness / 2d, double.Pi * (Blocks - 10.5d) / Blocks), new Complex(0d, -0.6d * double.Pi * Thickness));
        MasonryRing ring = Semicircle(Thickness, Blocks, Seq(point), at: 10);
        Expect.FailedReason(ring.Range(token), GeometryReason.Unstable);
        (Option<ThrustLine> lower, Option<ThrustLine> upper) = ring.Range(token, ThrustBand.Ring).ThrowIfFail();
        (ThrustLine least, ThrustLine greatest) = (lower.ToFin().ThrowIfFail(), upper.ToFin().ThrowIfFail());
        Seq<Load> loads = ring.Blocks.Flatten().Strict();
        Assert.True(least.Thrust > 0d && least.Thrust < greatest.Thrust);
        Assert.All(Seq(least, greatest), line => {
            Assert.Empty(line.Departures(ThrustBand.Ring));
            Assert.Equal(0d, Complex.Abs(line.Polygon.Start.Force + line.Polygon.End.Force + loads.Fold(Complex.Zero, static (sum, load) => sum + load.Force)), 1e-9);
            Assert.Equal(0d, Moment(line.Polygon.Start.At, line.Polygon.Start.Force) + Moment(line.Polygon.End.At, line.Polygon.End.Force) + loads.Sum(static load => Moment(load.At, load.Force)), 1e-9);
            Assert.True(line.Joints.Filter(static joint => double.Abs(joint.Eccentricity) > 1d - 1e-6).Count >= 3);
        });
        Seq<double> grid = toSeq(Generate.LinearSpaced(41, -1d, 1d));
        Assert.All(Seq(least.Thrust * 0.995d, greatest.Thrust * 1.005d), thrust =>
            Assert.All(grid.Bind(start => grid.Map(end => (Start: start, End: end))), row =>
                Assert.NotEmpty(ring.Thrust(thrust, row.Start, row.End).ThrowIfFail().Departures(ThrustBand.Ring))));
    }

    // --- [RINGS]

    private static double Moment(Complex at, Complex force) => (Complex.Conjugate(at) * force).Imaginary;

    private static MasonryRing Semicircle(double thickness, int blocks, Seq<Load> added, int at) {
        (double inner, double outer, double sweep) = (1d - thickness / 2d, 1d + thickness / 2d, double.Pi / blocks);
        double reach = 2d / 3d * (outer * outer * outer - inner * inner * inner) / (outer * outer - inner * inner) * double.Sin(sweep / 2d) / (sweep / 2d);
        Seq<double> angles = toSeq(Generate.LinearSpaced(blocks + 1, double.Pi, 0d));
        return MasonryRing.Validated(
                angles.Map(angle => new Joint(Complex.FromPolarCoordinates(inner, angle), Complex.FromPolarCoordinates(outer, angle))),
                angles.Zip(angles.Tail, (first, next) => Load.Weight(sweep * thickness, Complex.FromPolarCoordinates(reach, (first + next) / 2d), 1d).ThrowIfFail())
                    .Map((weight, index) => index == at ? weight.Cons(added) : Seq(weight)),
                1e-9)
            .ThrowIfFail();
    }
}
