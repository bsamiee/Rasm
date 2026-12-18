using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FunicularTests {

    // --- [LOADS]

    [Fact]
    public void AClosedOutlineOfTwoPointsCannotSupplyTheWeightOfAVoussoir()
        => Load.Region([new(1, 2), new(4, 6), new(1, 2)], 1d).RequireFailure().Single<GeometryError.Cardinality<int>>();

    [Fact]
    public void AFiniteAreaAndDensityCannotAuthorizeAnInfiniteForce()
        => Load.Weight(double.MaxValue, Complex.Zero, 2).RequireFailure().Single<GeometryError.Range<(double, Complex, double)>>();

    [Fact]
    public void ReversingATriangularVoussoirLeavesItsWeightAtTheIntersectionOfItsMedians()
        => Gen.Int[1, 100].Select(Gen.Int[1, 100], Gen.Bool).Sample(static (width, height, reverse) => {
            Seq<Complex> triangle = [new(-4, 5), new(-4 + width, 5), new(-4, 5 + height)];
            Load load = Load.Region(reverse ? triangle.Rev() : triangle, 2d).ThrowIfFail();

            Assert.Equal(new Complex(0, -width * height), load.Force);
            Expect.Close(new Complex(-4 + width / 3d, 5 + height / 3d), load.At, 1e-12, static (a, b) => Complex.Abs(a - b));
        });

    // --- [EQUILIBRIUM]

    [Fact]
    public void UniformPanelLoadsMeetTheParabolicThrustLineAtEveryPanelBoundary()
        => Gen.Int[2, 32].Select(Gen.Int[1, 30], Gen.Int[1, 50]).Sample(static (panels, load, thrust) => {
            Seq<Load> forces = toSeq(Enumerable.Range(0, panels)).Map(at => new Load(new(at + 0.5, 7), new(0, -load)));
            Funicular polygon = Funicular.Through(forces, Complex.Zero, new(panels, 0), thrust).ThrowIfFail();

            Assert.All(Enumerable.Range(1, panels - 1), at =>
                Assert.Equal(load * at * (panels - at) / (2d * thrust), (polygon.Vertices[at].Imaginary + polygon.Vertices[at + 1].Imaginary) / 2, 1e-10));
        });

    [Fact]
    public void EachThrustSegmentRunsAlongItsForceAndBendsOnlyOnTheLineOfActionOfALoad()
        => Gen.Double[1d, 9d].Select(Gen.Double[-2d, 2d], Gen.Double[-1d, 1d], Gen.Double[-10d, -4d], static (x, y, push, weight) => new Load(new(x, y), new(push, weight)))
            .Array[1, 5].Select(Gen.Double[-1d, 1d], Gen.Double[100d, 200d]).Sample(static (applied, rise, thrust) => {
                static double Offline(Complex point, Complex through, Complex direction)
                    => double.Abs((Complex.Conjugate(point - through) * direction).Imaginary) / Complex.Abs(direction);
                Seq<Load> loads = toSeq(applied);

                Funicular polygon = Funicular.Through(loads, Complex.Zero, new(10d, rise), thrust).ThrowIfFail();

                Assert.Equal(thrust, polygon.Horizontal, 1e-12);
                Assert.All(loads.Map(static (load, index) => (Load: load, Index: index)), row => {
                    Expect.Close(row.Load.Force, polygon.Forces[row.Index + 1] - polygon.Forces[row.Index], 1e-9, static (a, b) => Complex.Abs(a - b));
                    Assert.Equal(0d, Offline(polygon.Vertices[row.Index + 1], row.Load.At, row.Load.Force), 1e-9);
                });
                Assert.All(polygon.Forces.Map(static (force, index) => (Force: force, Index: index)), row =>
                    Assert.Equal(0d, Offline(polygon.Vertices[row.Index + 1], polygon.Vertices[row.Index], row.Force), 1e-9));
            });

    [Fact]
    public void ALoadParallelToTheIncomingForceIdentifiesTheIndeterminateKink() {
        Fin<Funicular> line = Funicular.Through([new(new(2, 0), Complex.One)], Complex.Zero, new(5, 0), 3);

        Assert.Equal(Some(0), line.RequireFailure().Single<GeometryError.Degenerate<Complex>>().Index);
    }
}
