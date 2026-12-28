using System.Numerics;
using CsCheck;
using MathNet.Numerics;
using Rasm.Geometry.Curves;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Statics.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RigidBlockRingTests {

    [Fact]
    public void AUnitSemicircleReachesHeymansThicknessAtCollapse() {
        const int Blocks = 180;
        const double Sweep = double.Pi / Blocks;
        Seq<double> angles = toSeq(Generate.LinearSpaced(Blocks + 1, double.Pi, 0d));
        Func<double, Fin<RigidBlockRing>> ring = thickness => {
            double inner = 1 - thickness / 2;
            double outer = 1 + thickness / 2;
            double centroid = (1 + thickness * thickness / 12) * double.Sin(Sweep / 2) / (Sweep / 2);
            return RigidBlockRing.Validated(
                angles.Map(angle => new Joint(Complex.FromPolarCoordinates(inner, angle), Complex.FromPolarCoordinates(outer, angle))),
                angles.Zip(angles.Tail, (first, next) => Seq(new Load(Complex.FromPolarCoordinates(centroid, (first + next) / 2), new(0, -Sweep * thickness)))),
                1e-9);
        };

        double limit = RigidBlockRing.Critical(ring, ParameterSpan.Validated(0.09, 0.13).ThrowIfFail(), ThrustBand.Ring, 1e-7, TestContext.Current.CancellationToken).ThrowIfFail();

        Assert.Equal(0.1075, limit, 0.0015);

        CancellationToken token = TestContext.Current.CancellationToken;
        RigidBlockRing thin = ring(0.99d * limit).ThrowIfFail();
        ThrustLine closest = thin.Closest(token: token).ThrowIfFail();
        double farthest = closest.Joints.Max(static joint => double.Abs(joint.Eccentricity));
        Assert.Equal(1d / thin.Assess([], token: token).ThrowIfFail().SafetyFactor, farthest, 5e-6);
        Assert.NotEmpty(closest.Departures(ThrustBand.Ring));
        Assert.All(closest.Joints, static joint => Assert.True(joint.Normal > 0d));
    }

    [Fact]
    public void TheCrownMomentBoundsHorizontalThrustByTheTwoExtremeRisesOfTheMiddleThird() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Gen.Int[1, 10].Select(Gen.Int[2, 10], Gen.Int[1, 20]).Sample((run, rise, weight) => {
            RigidBlockRing ring = RigidBlockRing.Validated(
                [new(new(0d, -1d), new(0d, 1d)), new(new(run, rise - 1d), new(run, rise + 1d)), new(new(2d * run, -1d), new(2d * run, 1d))],
                [[new(new(run / 2d, 0d), new(0d, -weight))], [new(new(3d * run / 2d, 0d), new(0d, -weight))]], 1e-9).ThrowIfFail();
            double crownMoment = (double)weight * run / 2d;

            (Option<ThrustLine> least, Option<ThrustLine> greatest) = ring.Range(ThrustBand.MiddleThird, token).ThrowIfFail();

            Assert.Equal(crownMoment / (rise + 2d / 3d), least.ToFin().ThrowIfFail().Thrust, 1e-8);
            Assert.Equal(crownMoment / (rise - 2d / 3d), greatest.ToFin().ThrowIfFail().Thrust, 1e-8);
        }, iter: 32, threads: 1);
    }

    [Fact]
    public void ABedBesideARaisedKeystoneIsReadWhereBothBlocksMeet() {
        static Joint Upright(double at, double top) => new(new(at, -1d), new(at, top));
        static Block Boxed(double from, double top) => new(Upright(from, top), Upright(from + 1d, top),
            ArcPolygon.Rectangle(from, -1d, from + 1d, top));
        RigidBlockRing ring = RigidBlockRing.Of([Boxed(0d, 1d), Boxed(1d, 2d), Boxed(2d, 1d)], 1d, 1e-9).ThrowIfFail();

        ThrustLine least = ring.Range(token: TestContext.Current.CancellationToken).ThrowIfFail().Least.ToFin().ThrowIfFail();

        Assert.Equal(1.25d, least.Thrust, 1e-8);
        Assert.Equal(Seq(Upright(0d, 1d), Upright(1d, 1d), Upright(2d, 1d), Upright(3d, 1d)), least.Joints.Map(static joint => joint.Joint));
        Assert.Equal(Upright(1d, 1d), least.Joints[1].Governing().Joint);
    }

    [Fact]
    public void AnInvertedArchHasOnlyALineOutsideItAndOneHungFromLevelBedsHasNone() {
        CancellationToken token = TestContext.Current.CancellationToken;
        RigidBlockRing inverted = RigidBlockRing.Validated(
            [new(new(0, -1), new(0, 1)), new(new(2, -4), new(2, -2)), new(new(4, -1), new(4, 1))],
            [[new(new(1, -1), -Complex.ImaginaryOne)], [new(new(3, -1), -Complex.ImaginaryOne)]], 1e-9).ThrowIfFail();

        Expect.FailedReason(inverted.Range(token: token), StaticsReason.Unstable);
        ThrustLine closest = inverted.Closest(token: token).ThrowIfFail();
        Assert.Equal(3d / 2d, closest.Eccentricity, 1e-5);
        Assert.Equal(2d / 3d, closest.SafetyFactor, 1e-5);
        Assert.NotEmpty(closest.Departures(ThrustBand.Ring));
        Assert.All(closest.Joints, static joint => Assert.True(joint.Normal > 0d));

        RigidBlockRing hung = RigidBlockRing.Validated(
            [new(new(-0.9d, 0d), new(-1.1d, 0d)), new(new(0d, -0.9d), new(0d, -1.1d)), new(new(0.9d, 0d), new(1.1d, 0d))],
            [[new(new(-0.7d, -0.7d), -Complex.ImaginaryOne)], [new(new(0.7d, -0.7d), -Complex.ImaginaryOne)]], 1e-9).ThrowIfFail();
        Expect.FailedReason(hung.Closest(token: token), StaticsReason.Unstable);
    }

    [Fact]
    public void ALiveLoadPastItsCapacityLeavesNoCompressiveLineWhereALighterOneStillStands() {
        CancellationToken token = TestContext.Current.CancellationToken;
        const int Blocks = 24;
        const double Thickness = 0.2d;
        Seq<double> angles = toSeq(Generate.LinearSpaced(Blocks + 1, double.Pi, 0d));
        Seq<Joint> joints = angles.Map(static angle => new Joint(Complex.FromPolarCoordinates(1d - Thickness / 2d, angle), Complex.FromPolarCoordinates(1d + Thickness / 2d, angle)));
        Seq<Seq<Load>> weights = angles.Zip(angles.Tail, static (first, next) => Seq(new Load(Complex.FromPolarCoordinates(1d, (first + next) / 2d), new(0d, -Thickness * (first - next)))));
        Seq<Seq<Load>> live = angles.Zip(angles.Tail, static (first, next) => (first + next) / 2d).Map(static (middle, index) => index == Blocks / 4
            ? Seq(new Load(Complex.FromPolarCoordinates(1d + Thickness / 2d, middle), -Complex.ImaginaryOne))
            : Seq<Load>());
        Func<double, Fin<RigidBlockRing>> loaded = factor => RigidBlockRing.Validated(joints,
            weights.Zip(live, (dead, added) => dead + added.Map(load => load with { Force = load.Force * factor })), 1e-9);

        (double factor, ThrustLine collapse) = RigidBlockRing.Validated(joints, weights, 1e-9).Bind(ring => ring.Capacity(live, token: token)).ThrowIfFail().ToFin().ThrowIfFail();

        Assert.True(factor > 0d);
        Assert.Empty(collapse.Departures(ThrustBand.Ring));
        Assert.True(loaded(0.99d * factor).Bind(ring => ring.Range(token: token)).ThrowIfFail().Least.IsSome);
        Expect.FailedReason(loaded(1.01d * factor).Bind(ring => ring.Range(token: token)), StaticsReason.Unstable);
    }

    [Fact]
    public void AStandingRingCarriesEveryMultipleOfItsOwnWeight() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Seq<Seq<Load>> weights = [[new(new(1d, 1.5d), -Complex.ImaginaryOne)], [new(new(3d, 1.5d), -Complex.ImaginaryOne)]];
        RigidBlockRing ring = RigidBlockRing.Validated([new(new(0d, -1d), new(0d, 1d)), new(new(2d, 2d), new(2d, 4d)), new(new(4d, -1d), new(4d, 1d))], weights, 1e-9).ThrowIfFail();

        Assert.True(ring.Capacity(weights, token: token).ThrowIfFail().IsNone);
        Expect.FailedReason(ring.Capacity(weights.Tail, token: token), GeometryReason.Count);
    }

    [Theory]
    [InlineData(0.5d, 2d)]
    [InlineData(8d, 0.25d)]
    public void UprightJointsNeedThrustUntilFrictionHoldsTheEndShear(double friction, double least) {
        RigidBlockRing lintel = RigidBlockRing.Validated(
            [new(new(0d, -1d), new(0d, 1d)), new(new(1d, -1d), new(1d, 1d)), new(new(2d, -1d), new(2d, 1d))],
            [[new(new(0.5d, 0d), -Complex.ImaginaryOne)], [new(new(1.5d, 0d), -Complex.ImaginaryOne)]], 1e-9, friction: friction).ThrowIfFail();

        Assert.Equal(least, lintel.Range(token: TestContext.Current.CancellationToken).ThrowIfFail().Least.ToFin().ThrowIfFail().Thrust, 1e-8);
    }

    [Fact]
    public void TheCrownJointOfAPointedRingReachesTheApexOfItsOffset() {
        const double Depth = 0.2d;
        Fin<Seq<Block>> cut = ArcChain.Validated([new(new(0.5d, 0d), new(-0.5d, 0d), -double.Pi / 3d)], 1e-12)
            .Bind(static half => half.Symmetric(Complex.Zero, Complex.ImaginaryOne))
            .Bind(static intrados => ParametricCurve.Spline.Arcs(intrados))
            .Bind(static edge => Block.Cut(edge, [0d, 0.25d, 0.5d, 0.75d, 1d], Depth, 1e-4));

        Joint crown = cut.ThrowIfFail()[1].End;

        Expect.Close(new Complex(0d, double.Sqrt(0.75d)), crown.Intrados, 1e-9);
        Expect.Close(new Complex(0d, double.Sqrt((1d + Depth) * (1d + Depth) - 0.25d)), crown.Extrados, 1e-6);
    }

    [Fact]
    public void ACourseThatLeansInPastItsBedIsHeldByTheRingItCloses() {
        Seq<Joint> beds = [new(new(1d, 0d), new(2d, 0d)), new(new(0d, 2d), new(1d, 2d))];
        Complex center = new(0.5d, 1d);
        RigidBlockRing course = RigidBlockRing.Validated(beds, [[new(center, -Complex.ImaginaryOne)]], 1e-9, hoops: [new(center, 3d)]).ThrowIfFail();

        (Option<ThrustLine> least, Option<ThrustLine> greatest) = course.Range(token: TestContext.Current.CancellationToken).ThrowIfFail();

        Assert.Equal(0.5d, least.ToFin().ThrowIfFail().Thrust, 1e-8);
        Assert.Equal(1.5d, greatest.ToFin().ThrowIfFail().Thrust, 1e-8);
        Assert.Equal(beds[0], Assert.Single(least.ToFin().ThrowIfFail().Joints).Joint);
    }

    [Fact]
    public void ADomeStandsOnEachCourseAsItIsLaidUnlessItsShellIsTooThinToClose() {
        CancellationToken token = TestContext.Current.CancellationToken;
        const int Courses = 18;
        ParametricCurve meridian = ArcChain.Validated([new(Complex.Zero, new(-1d, 0d), -double.Pi / 2d)], 1e-12).Bind(static chain => ParametricCurve.Spline.Arcs(chain)).ThrowIfFail();

        Assert.All(Enumerable.Range(1, Courses), laid => Assert.True(Raised(0.1d, laid).ThrowIfFail().Least.IsSome));
        Expect.FailedReason(Raised(0.02d, Courses), StaticsReason.Unstable);

        Fin<(Option<ThrustLine> Least, Option<ThrustLine> Greatest)> Raised(double depth, int laid)
            => Block.Cut(meridian, toSeq(Generate.LinearSpaced(Courses + 1, 0d, 0.95d)), depth, 1e-4)
                .Bind(blocks => RigidBlockRing.Of(blocks.Take(laid).Strict(), 1d, 1e-9, dome: true)).Bind(ring => ring.Range(token: token));
    }

    [Fact]
    public void ACancelledSectionCalculationCannotBeReportedAsAnUnstableArch() {
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        ParameterSpan span = ParameterSpan.Validated(0.1, 0.2).ThrowIfFail();
        Fin<double> limit = RigidBlockRing.Critical(_ => {
            stop.Cancel();
            return RigidBlockRing.Validated([new(new(0, -1), new(0, 1)), new(new(2, -1), new(2, 1))],
                [[new(new(1, 0), -Complex.ImaginaryOne)]], 1e-9);
        }, span, ThrustBand.Ring, 1e-6, stop.Token);

        Assert.True(limit.RequireFailure().Is(Errors.Cancelled));
    }
}
