using System.Numerics;
using CsCheck;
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
        CancellationToken token = TestContext.Current.CancellationToken;
        Gen.Int[1, 10].Select(Gen.Int[2, 10], Gen.Int[1, 20]).Sample((run, rise, weight) => {
            MasonryRing ring = MasonryRing.Validated(
                [new(new(0d, -1d), new(0d, 1d)), new(new(run, rise - 1d), new(run, rise + 1d)), new(new(2d * run, -1d), new(2d * run, 1d))],
                [[new(new(run / 2d, 0d), new(0d, -weight))], [new(new(3d * run / 2d, 0d), new(0d, -weight))]], 1e-9).ThrowIfFail();
            double crownMoment = weight * run / 2d;

            (Option<ThrustLine> least, Option<ThrustLine> greatest) = ring.Range(token, ThrustBand.MiddleThird).ThrowIfFail();

            Assert.Equal(crownMoment / (rise + 2d / 3d), least.ToFin().ThrowIfFail().Thrust, 1e-8);
            Assert.Equal(crownMoment / (rise - 2d / 3d), greatest.ToFin().ThrowIfFail().Thrust, 1e-8);
        }, iter: 32, threads: 1);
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
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        ParameterSpan span = ParameterSpan.Validated(0.1, 0.2).ThrowIfFail();
        Fin<double> limit = MasonryRing.Critical(_ => {
            stop.Cancel();
            return MasonryRing.Validated([new(new(0, -1), new(0, 1)), new(new(2, -1), new(2, 1))],
                [[new(new(1, 0), -Complex.ImaginaryOne)]], 1e-9);
        }, span, ThrustBand.Ring, 1e-6, stop.Token);

        Assert.True(limit.RequireFailure().Is(Errors.Cancelled));
    }
}
