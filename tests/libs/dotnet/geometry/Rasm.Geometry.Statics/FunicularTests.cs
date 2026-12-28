using System.Numerics;
using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Statics.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FunicularTests {

    // --- [LOADS]

    private static ArcPolygon Straight(Seq<Complex> corners) => new(corners.Map(static corner => new ArcVertex(corner)));

    [Fact]
    public void AnOutlineWithoutAreaOrOneThatCrossesItselfCannotSupplyTheWeightOfAVoussoir() {
        Expect.FailedReason(Load.Region(Straight([new(1, 2), new(4, 6)]), 1d), GeometryReason.OutOfRange);
        Expect.FailedReason(Load.Region(Straight([new(0, 0), new(4, 0), new(0, 2), new(3, 3)]), 1d), GeometryReason.Shape);
    }

    [Fact]
    public void ARoundSideAndASliceOfADomeAreWeighedAsTheyStand() {
        Load half = Load.Region(new([new(new(7d, 5d)), new(new(11d, 5d), 1d)]), 1d).ThrowIfFail();
        Load slice = Load.Region(ArcPolygon.Rectangle(-2d, 0d, -1d, 1d), 1d, revolved: true).ThrowIfFail();

        Assert.Equal(-2d * double.Pi, half.Force.Imaginary, 1e-12);
        Expect.Close(new Complex(9d, 5d + 8d / (3d * double.Pi)), half.At, 1e-12);
        Assert.Equal(-1.5d, slice.Force.Imaginary, 1e-12);
        Expect.Close(new Complex(-14d / 9d, 0.5d), slice.At, 1e-12);
        Expect.FailedReason(Load.Region(ArcPolygon.Rectangle(-1d, 0d, 1d, 1d), 1d, revolved: true), GeometryReason.OutOfRange);
    }

    [Fact]
    public void ReversingATriangularVoussoirLeavesItsWeightAtTheIntersectionOfItsMedians()
        => Gen.Int[1, 100].Select(Gen.Int[1, 100], Gen.Bool).Sample(static (width, height, reverse) => {
            Seq<Complex> triangle = [new(-4, 5), new(-4 + width, 5), new(-4, 5 + height)];
            Load load = Load.Region(Straight(reverse ? triangle.Rev() : triangle), 2d).ThrowIfFail();

            Assert.Equal(new Complex(0, -(double)width * height), load.Force);
            Expect.Close(new Complex(-4 + width / 3d, 5 + height / 3d), load.At, 1e-12);
        });

    [Fact]
    public void FillRestsOnTheHigherOfTwoOverlappingBlocksAndStopsWhereASurfaceMeetsItsCrest() {
        Seq<Seq<Complex>> surfaces = [[new(0, 0), new(2, 0)], [new(4, 1), new(1, 1)], [new(4, 3), new(6, 3)]];

        Seq<Seq<Load>> loads = Load.Fill(surfaces, [(0d, 2d, 0.5d), (6d, 2d, 0.5d)], 10d).ThrowIfFail();

        Load low = Assert.Single(loads[0]);
        Load high = Assert.Single(loads[1]);
        Assert.Empty(loads[2]);
        Expect.Close(new Complex(0.5, 1), low.At, 1e-12);
        Expect.Close(new Complex(0, -10), low.Force, 1e-12);
        Expect.Close(new Complex(2.5, 1.5), high.At, 1e-12);
        Expect.Close(new Complex(0, -15), high.Force, 1e-12);
    }

    // --- [EQUILIBRIUM]

    [Fact]
    public void EachThrustSegmentRunsAlongItsForceAndBendsOnlyOnTheLineOfActionOfALoad()
        => Gen.Double[1d, 9d].Select(Gen.Double[-2d, 2d], Gen.Double[-1d, 1d], Gen.Double[-10d, -4d], static (x, y, push, weight) => new Load(new(x, y), new(push, weight)))
            .Array[1, 5].Select(Gen.Double[-1d, 1d], Gen.Double[100d, 200d]).Sample(static (applied, rise, thrust) => {
                static double Offline(Complex point, Complex through, Complex direction) => double.Abs((Complex.Conjugate(point - through) * direction).Imaginary) / Complex.Abs(direction);
                Seq<Load> loads = toSeq(applied);

                Funicular polygon = Funicular.Through(loads, Complex.Zero, new(10d, rise), thrust).ThrowIfFail();

                Assert.Equal(thrust, polygon.Horizontal, 1e-12);
                Assert.All(loads.Map(static (load, index) => (Load: load, Index: index)), row => {
                    Expect.Close(row.Load.Force, polygon.Forces[row.Index + 1] - polygon.Forces[row.Index], 1e-9);
                    Assert.Equal(0d, Offline(polygon.Vertices[row.Index + 1], row.Load.At, row.Load.Force), 1e-9);
                });
                Assert.All(polygon.Forces.Map(static (force, index) => (Force: force, Index: index)), row =>
                    Assert.Equal(0d, Offline(polygon.Vertices[row.Index + 1], polygon.Vertices[row.Index], row.Force), 1e-9));
            });

    [Fact]
    public void ALoadParallelToTheIncomingForceIdentifiesTheIndeterminateKink() {
        Fin<Funicular> line = Funicular.Through([new(new(2, 0), Complex.One)], Complex.Zero, new(5, 0), 3);

        Assert.Equal(Some(0), Expect.FailedReason(line, GeometryReason.Degenerate).Index);
    }
}
