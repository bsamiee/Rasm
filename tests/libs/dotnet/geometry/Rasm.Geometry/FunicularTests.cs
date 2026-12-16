using System.Numerics;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FunicularTests {

    // --- [PARABOLA]

    [Fact]
    public void EvenLoadPolygonMeetsParabolaAtEveryPanelEdgeWithSagOfLoadOverEightThrust() {
        const double Span = 12d;
        const double Load = 3d;
        const double Thrust = 20d;
        const int Panels = 24;
        const double Panel = Span / Panels;
        Funicular polygon = Funicular.Through(
                toSeq(Enumerable.Range(0, Panels)).Map(at => new Load(new Complex((at + 0.5d) * Panel, 5d), new Complex(0d, -Load * Panel))),
                Complex.Zero, new Complex(Span, 0d), Thrust)
            .ThrowIfFail();
        Assert.Equal(Panels + 2, polygon.Vertices.Count);
        Assert.All(toSeq(Enumerable.Range(1, Panels - 1)), at =>
            Assert.Equal(Load * at * Panel * (Span - at * Panel) / (2d * Thrust), (polygon.Vertices[at].Imaginary + polygon.Vertices[at + 1].Imaginary) / 2d, 1e-11));
        Assert.Equal(Load * Span * Span / (8d * Thrust), (polygon.Vertices[Panels / 2].Imaginary + polygon.Vertices[Panels / 2 + 1].Imaginary) / 2d, 1e-11);
        Assert.Equal(Thrust, polygon.Start.Force.Real, 1e-11);
        Assert.Equal(Load * Span / 2d, polygon.Start.Force.Imaginary, 1e-11);
        Assert.Equal(-Thrust, polygon.End.Force.Real, 1e-11);
        Assert.Equal(Load * Span / 2d, polygon.End.Force.Imaginary, 1e-11);
    }

    // --- [CATENARY]

    [Fact]
    public void ChainUnderSelfWeightHangsOnCatenaryWithLinkSlopesOfArcOverParameter() {
        const double Parameter = 1.5d;
        const double Reach = 3d;
        const double Weight = 2d;
        const int Links = 600;
        double length = 2d * Parameter * double.Sinh(Reach / Parameter);
        double link = length / Links;
        Seq<double> arcs = toSeq(Enumerable.Range(0, Links)).Map(at => -length / 2d + (at + 0.5d) * link).Strict();
        Seq<Load> loads = arcs.Map(arc => Parameter * double.Asinh(arc / Parameter))
            .Map(x => new Load(new Complex(x, Parameter * double.Cosh(x / Parameter)), new Complex(0d, -Weight * link)))
            .Strict();
        Complex support = new(Reach, Parameter * double.Cosh(Reach / Parameter));
        Funicular chain = Funicular.Through(loads, new Complex(-support.Real, support.Imaginary), support, -Weight * Parameter).ThrowIfFail();
        Assert.All(toSeq(Enumerable.Range(0, Links + 1)), at => {
            Complex segment = chain.Vertices[at + 1] - chain.Vertices[at];
            Assert.Equal((-length / 2d + at * link) / Parameter, segment.Imaginary / segment.Real, 1e-9);
        });
        Assert.All(chain.Vertices.Tail.Init, vertex => Assert.Equal(Parameter * double.Cosh(vertex.Real / Parameter), vertex.Imaginary, 1e-4));
        Assert.Equal(0d, Complex.Abs(chain.Start.Force + chain.End.Force - new Complex(0d, Weight * length)), 1e-9);
    }
}
