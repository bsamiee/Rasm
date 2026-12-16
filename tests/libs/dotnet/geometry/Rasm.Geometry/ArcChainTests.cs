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
    public void AFilletBridgesBothShouldersOfAMirroredCusp() {
        ArcChain half = ArcChain.Validated([new(new(-0.5, 0.5), new(-0.5, 0), double.Pi / 2)], 1e-12).ThrowIfFail();
        ArcChain offset = half.Mirrored(Complex.Zero, Complex.ImaginaryOne).Bind(mirror => half.Joined(mirror.Reversed())).Bind(static whole => whole.Offset(0.1, ArcCorner.Round)).ThrowIfFail();

        Expect.Close(new Complex(0, 0.6), offset.At(0.5), 1e-12, static (a, b) => Complex.Abs(a - b));
        Assert.All(offset.Arcs.Zip(offset.Arcs.Tail), static pair =>
            Expect.Close(pair.First.Tangent(1), pair.Second.Tangent(0), 1e-12, static (a, b) => Complex.Abs(a - b)));
    }
}
