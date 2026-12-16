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

    // --- [OFFSETS]

    [Fact]
    public void TheSignOfTheOffsetSelectsTheSideOfTheDirectedArc()
        => Gen.Double[-0.9, 0.9].Select(Gen.OneOf(-1d, 1d)).Sample(static (distance, sense) => {
            ArcChain chain = ArcChain.Validated([new(Complex.Zero, Complex.One, sense * double.Pi / 2)], 1e-9).ThrowIfFail();
            ArcChain moved = chain.Offset(distance, ArcCorner.Round).ThrowIfFail();

            Assert.Equal(1 - sense * distance, moved.Start.Real, 1e-12);
        });

    [Fact]
    public void ARoundedMirroredCuspPassesOutsideBothOffsetShoulders() {
        ArcChain half = ArcChain.Validated([new(new(-0.5, 0.5), new(-0.5, 0), double.Pi / 2)], 1e-12).ThrowIfFail();
        ArcChain offset = half.Mirrored(Complex.Zero, Complex.ImaginaryOne).Bind(mirror => half.Joined(mirror.Reversed()))
            .Bind(static whole => whole.Offset(0.1, ArcCorner.Round)).ThrowIfFail();

        Expect.Close(new Complex(0, 0.6), offset.At(0.5).Point, 1e-12, static (a, b) => Complex.Abs(a - b));
    }

    [Fact]
    public void AnInwardOffsetOfAConcaveCuspTrimsToTheInnerCrossing() {
        ArcChain half = ArcChain.Validated([new(new(-0.5, 0.5), new(-0.5, 0), double.Pi / 2)], 1e-12).ThrowIfFail();
        ArcChain offset = half.Mirrored(Complex.Zero, Complex.ImaginaryOne).Bind(mirror => half.Joined(mirror.Reversed()))
            .Bind(static whole => whole.Offset(-0.1, ArcCorner.Round)).ThrowIfFail();

        Assert.Equal(2, offset.Arcs.Count);
        Expect.Close(new Complex(0, 0.5 - double.Sqrt(0.6 * 0.6 - 0.5 * 0.5)), offset.At(0.5).Point, 1e-12, static (a, b) => Complex.Abs(a - b));
    }

    [Fact]
    public void CurvatureCornersRoundHollowCuspsAndExtendConvexPoints() {
        ArcChain hollow = ArcChain.Validated([new(new(-0.5, 0.5), new(-0.5, 0), double.Pi / 2)], 1e-12)
            .Bind(half => half.Mirrored(Complex.Zero, Complex.ImaginaryOne).Bind(mirror => half.Joined(mirror.Reversed()))).ThrowIfFail();
        ArcChain convex = ArcChain.Validated([new(new(0.5, 0), new(-0.5, 0), -double.Pi / 3)], 1e-12)
            .Bind(half => half.Mirrored(Complex.Zero, Complex.ImaginaryOne).Bind(mirror => half.Joined(mirror.Reversed()))).ThrowIfFail();

        ArcChain hollowBack = hollow.Offset(0.1, ArcCorner.ByCurvature).ThrowIfFail();
        ArcChain convexBack = convex.Offset(0.1, ArcCorner.ByCurvature).ThrowIfFail();

        Assert.Equal(3, hollowBack.Arcs.Count);
        Expect.Close(new Complex(0, 0.6), hollowBack.At(0.5).Point, 1e-12, static (a, b) => Complex.Abs(a - b));
        Assert.Equal(2, convexBack.Arcs.Count);
        Expect.Close(new Complex(0, double.Sqrt(1.1 * 1.1 - 0.5 * 0.5)), convexBack.At(0.5).Point, 1e-12, static (a, b) => Complex.Abs(a - b));
    }

    [Fact]
    public void ADegenerateCircleProducesNoCrossings() {
        PlanarCircle collapsed = new(Complex.Zero, 0d);
        Assert.Empty(collapsed.Crossings(Complex.Zero, Complex.One, 1e-9));
        Assert.Empty(collapsed.Crossings(new PlanarCircle(Complex.One, 1d), 1e-9));
    }
}
