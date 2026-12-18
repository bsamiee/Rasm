using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ArcChainTests {

    // --- [JOINTS]

    [Fact]
    public void ADisconnectedArcIdentifiesTheFirstStationAfterTheGap() {
        CircularArc first = new(Complex.Zero, Complex.One, double.Pi / 2);
        CircularArc second = new(Complex.One, new(0, 1.001), -double.Pi / 2);

        Assert.Equal(Some(1), ArcChain.Validated([first, second], 1e-6).RequireFailure().Single<GeometryError.Shape<(CircularArc, CircularArc)>>().Index);
    }

    [Fact]
    public void AnEndpointOffTheSpecifiedCircleCannotBeSilentlyProjectedOntoIt()
        => ArcChain.About(Complex.One, [new ArcTurn.To(Complex.Zero, new(0, 2))], 1e-9).RequireFailure().Single<GeometryError.Shape<(Complex, ArcTurn.To)>>();

    [Fact]
    public void AShallowArcResolvesSagittaBelowOneUnitOfRadiusPrecision() {
        const double Rise = 1e-8;
        Complex center = new(0d, Rise / 2d - 0.125d / Rise);
        ArcChain chain = ArcChain.About(-0.5d, [new ArcTurn.To(center, new(0d, Rise))], 1e-10).ThrowIfFail();

        Assert.Equal(Rise, chain.End.Imaginary, 1e-18);
        ArcChain.About(-0.5d, [new ArcTurn.To(center, new(0d, Rise + 5e-10))], 1e-10)
            .RequireFailure().Single<GeometryError.Shape<(Complex, ArcTurn.To)>>();
    }

    [Fact]
    public void ALineThroughASharedJointIntersectsTheArchOnlyOnce() {
        ArcChain chain = ArcChain.Validated([
            new(Complex.Zero, Complex.One, double.Pi / 2),
            new(new(0, -1), Complex.ImaginaryOne, double.Pi / 2),
        ], 1e-9).ThrowIfFail();

        Assert.Equal(1d / 3d, Assert.Single(chain.Crossings(Complex.Zero, Complex.ImaginaryOne)), 1e-12);
    }

    [Fact]
    public void CompoundAndReverseTurnsSweepUntilTheNextCentreLiesOnTheirRadius()
        => Assert.All(Seq<(ArcTurn Turn, Complex Next, Complex End, double Sweep)>(
            (new ArcTurn.Tangent(new(0, -1)), new(1, -1), new(1, -4), double.Pi / 2),
            (new ArcTurn.Reversed(new(0, 3)), new(5, 3), new(5, 0), -3 * double.Pi / 2)), static row => {
                ArcChain chain = ArcChain.About(Complex.One, [new ArcTurn.To(Complex.Zero, Complex.ImaginaryOne), row.Turn, new ArcTurn.To(row.Next, row.End)], 1e-9).ThrowIfFail();

                Assert.Equal(row.Sweep, chain.Arcs[1].Sweep, 1e-12);
                Expect.Close(row.End, chain.End, 1e-12, static (a, b) => Complex.Abs(a - b));
            });

    [Fact]
    public void ACircleThroughTwoPointsIsCentredWhereTheGivenLineMeetsTheirBisector() {
        PlanarCircle circle = PlanarCircle.Centered(Complex.Zero, new(4, 0), new(-5, 3), Complex.One).ThrowIfFail();

        Expect.Close(new Complex(2, 3), circle.Center, 1e-12, static (a, b) => Complex.Abs(a - b));
        Assert.Equal(double.Sqrt(13), circle.Radius, 1e-12);
    }

    // --- [OFFSETS]

    [Fact]
    public void AnOffsetMovesEachEndAlongTheLeftNormalOfTheDirectedArc()
        => Gen.Double[-5d, 5d].Select(Gen.Double[-5d, 5d], static (x, y) => new Complex(x, y))
            .Select(Gen.Double[0.5d, 5d], Gen.Double[0d, double.Tau], Gen.Double[0.2d, 3d], Gen.OneOf(-1d, 1d), Gen.Double[-0.9d, 0.9d])
            .Sample(static (center, radius, angle, sweep, sense, fraction) => {
                ArcChain chain = ArcChain.Validated([new(center, center + Complex.FromPolarCoordinates(radius, angle), sense * sweep)], 1e-9).ThrowIfFail();
                double distance = fraction * radius;

                ArcChain moved = chain.Offset(distance, ArcCorner.Round).ThrowIfFail();

                Assert.All(Seq((Moved: moved.Start, Path: chain.At(0d)), (Moved: moved.End, Path: chain.At(1d))), end =>
                    Expect.Close(end.Path.Point + Complex.ImaginaryOne * end.Path.Tangent * distance, end.Moved, 1e-9, static (a, b) => Complex.Abs(a - b)));
            });

    [Fact]
    public void EachCornerRuleRoundsOrExtendsTheOffsetCuspOfAPointedPair() {
        static ArcChain Pointed(CircularArc half)
            => ArcChain.Validated([half], 1e-12).Bind(single => single.Mirrored(Complex.Zero, Complex.ImaginaryOne).Bind(mirror => single.Joined(mirror.Reversed()))).ThrowIfFail();
        ArcChain hollow = Pointed(new(new(-0.5, 0.5), new(-0.5, 0), double.Pi / 2));
        ArcChain convex = Pointed(new(new(0.5, 0), new(-0.5, 0), -double.Pi / 3));

        Assert.All(Seq<(ArcChain Chain, ArcCorner Corner, double Distance, int Arcs, Complex Apex)>(
            (hollow, ArcCorner.Round, 0.1, 3, new(0, 0.6)),
            (hollow, ArcCorner.ByCurvature, 0.1, 3, new(0, 0.6)),
            (hollow, ArcCorner.Round, -0.1, 2, new(0, 0.5 - double.Sqrt(0.6 * 0.6 - 0.5 * 0.5))),
            (convex, ArcCorner.Round, 0.1, 3, new(0, double.Sqrt(0.75) + 0.1)),
            (convex, ArcCorner.ByCurvature, 0.1, 2, new(0, double.Sqrt(1.1 * 1.1 - 0.5 * 0.5))),
            (convex, ArcCorner.Extended, 0.1, 2, new(0, double.Sqrt(1.1 * 1.1 - 0.5 * 0.5)))), static row => {
                ArcChain offset = row.Chain.Offset(row.Distance, row.Corner).ThrowIfFail();

                Assert.Equal(row.Arcs, offset.Arcs.Count);
                Expect.Close(row.Apex, offset.At(0.5).Point, 1e-12, static (a, b) => Complex.Abs(a - b));
            });
    }
}
