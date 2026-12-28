using System.Numerics;
using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests.Statics;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FunicularTests {

    // --- [LOADS]

    private static ArcPolygon Straight(Seq<Complex> corners) => new(corners.Map(static corner => new ArcVertex(corner)));

    [Fact]
    public void AnOutlineOfTwoPointsCannotSupplyTheWeightOfAVoussoir()
        => Expect.FailedReason(Load.Region(Straight([new(1, 2), new(4, 6)]), 1d), GeometryReason.OutOfRange);

    [Fact]
    public void AFiniteAreaAndDensityCannotAuthorizeAnInfiniteForce() => Expect.FailedReason(Load.Weight(double.MaxValue, Complex.Zero, 2), GeometryReason.OutOfRange);

    [Fact]
    public void ReversingATriangularVoussoirLeavesItsWeightAtTheIntersectionOfItsMedians()
        => Gen.Int[1, 100].Select(Gen.Int[1, 100], Gen.Bool).Sample(static (width, height, reverse) => {
            Seq<Complex> triangle = [new(-4, 5), new(-4 + width, 5), new(-4, 5 + height)];
            Load load = Load.Region(Straight(reverse ? triangle.Rev() : triangle), 2d).ThrowIfFail();

            Assert.Equal(new Complex(0, -(double)width * height), load.Force);
            Expect.Close(new Complex(-4 + width / 3d, 5 + height / 3d), load.At, 1e-12);
        });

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
