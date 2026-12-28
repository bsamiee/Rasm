using Rasm.Geometry.Statics;
using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests.Statics;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FunicularTests {

    // --- [LOADS]

    [Fact]
    public void AClosedOutlineOfTwoPointsCannotSupplyTheWeightOfAVoussoir() => Expect.FailedReason(Load.Region([new(1, 2), new(4, 6), new(1, 2)], 1d), GeometryReason.Count);

    [Fact]
    public void AFiniteAreaAndDensityCannotAuthorizeAnInfiniteForce() => Expect.FailedReason(Load.Weight(double.MaxValue, Complex.Zero, 2), GeometryReason.OutOfRange);

    [Fact]
    public void ReversingATriangularVoussoirLeavesItsWeightAtTheIntersectionOfItsMedians()
        => Gen.Int[1, 100].Select(Gen.Int[1, 100], Gen.Bool).Sample(static (width, height, reverse) => {
            Seq<Complex> triangle = [new(-4, 5), new(-4 + width, 5), new(-4, 5 + height)];
            Load load = Load.Region(reverse ? triangle.Rev() : triangle, 2d).ThrowIfFail();

            Assert.Equal(new Complex(0, -(double)width * height), load.Force);
            Expect.Close(new Complex(-4 + width / 3d, 5 + height / 3d), load.At, 1e-12);
        });

    [Fact]
    public void FillRestsOnTheHigherOfTwoOverlappingBlocksAndStopsWhereASurfaceMeetsItsCrest() {
        Seq<Seq<Complex>> surfaces = [[new(0, 0), new(2, 0)], [new(4, 1), new(1, 1)], [new(4, 3), new(6, 3)]];

        Seq<Option<Load>> loads = Load.Fill(surfaces, [(0d, 2d, 0.5d), (6d, 2d, 0.5d)], 10d).ThrowIfFail();

        Load low = loads[0].ToFin().ThrowIfFail();
        Load high = loads[1].ToFin().ThrowIfFail();
        Assert.True(loads[2].IsNone);
        Expect.Close(new Complex(0.5, 1), low.At, 1e-12);
        Expect.Close(new Complex(0, -10), low.Force, 1e-12);
        Expect.Close(new Complex(2.5, 1.5), high.At, 1e-12);
        Expect.Close(new Complex(0, -15), high.Force, 1e-12);
    }

    // --- [EQUILIBRIUM]

    [Fact]
    public void UniformPanelLoadsMeetTheParabolicThrustLineAtEveryPanelBoundary()
        => Gen.Int[2, 32].Select(Gen.Int[1, 30], Gen.Int[1, 50]).Sample(static (panels, load, thrust) => {
            Seq<Load> forces = toSeq(Enumerable.Range(0, panels)).Map(at => new Load(new(at + 0.5, 7), new(0, -load)));
            Funicular polygon = Funicular.Through(forces, Complex.Zero, new(panels, 0), thrust).ThrowIfFail();

            Assert.All(Enumerable.Range(1, panels - 1), at =>
                Assert.Equal((double)load * at * (panels - at) / (2d * thrust), (polygon.Vertices[at].Imaginary + polygon.Vertices[at + 1].Imaginary) / 2, 1e-10));
        });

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
