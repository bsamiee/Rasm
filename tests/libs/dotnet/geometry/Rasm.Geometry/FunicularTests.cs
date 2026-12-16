using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FunicularTests {

    // --- [LOADS]

    [Fact]
    public void AnEmptyOutlineCannotSupplyTheWeightOfAVoussoir() => Load.Region([], 1d).RequireFailure().Single<GeometryError.Cardinality<int>>();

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
    public void AnObliqueLoadBalancesForceAndMomentAcrossUnequalSupportHeights() {
        Funicular span = Funicular.Through([new(new(4, 6), new(3, -5))], Complex.Zero, new(10, 2), 7).ThrowIfFail();

        Assert.Equal(new Complex(-3, 5), span.Start.Force + span.End.Force);
        Assert.Equal(38d, 10 * span.End.Force.Imaginary - 2 * span.End.Force.Real, 1e-12);
    }

    [Fact]
    public void ALoadParallelToTheIncomingForceIdentifiesTheIndeterminateKink() {
        Fin<Funicular> line = Funicular.Through([new(new(2, 0), Complex.One)], Complex.Zero, new(5, 0), 3);

        Assert.Equal(Some(0), line.RequireFailure().Single<GeometryError.Degenerate<Complex>>().Index);
    }
}
