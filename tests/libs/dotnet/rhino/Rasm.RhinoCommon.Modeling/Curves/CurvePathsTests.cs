using Rasm.Geometry.Paths;
using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CurvePathsTests {
    [Theory]
    [InlineData(1)]
    [InlineData(-1)]
    public async Task AnOutlineKeepsItsLinesAndTurnsItsArcWithTheFrame(int up) {
        using PolyCurve outline = new();
        Assert.True(outline.Append(new Line(new Point3d(0, 0, 0), new Point3d(4, 0, 0))));
        Assert.True(outline.Append(new Arc(new Point3d(4, 0, 0), new Point3d(5, 1, 0), new Point3d(4, 2, 0))));
        Assert.True(outline.Append(new Line(new Point3d(4, 2, 0), new Point3d(0, 2, 0))));
        Assert.True(outline.Append(new Line(new Point3d(0, 2, 0), new Point3d(0, 0, 0))));

        VectorSubpath path = await RhinoHost.RunAsync(outline.Subpath(ModelGrid.Model, new Plane(Point3d.Origin, Vector3d.XAxis, up * Vector3d.YAxis)));

        Assert.True(path.Closed);
        Assert.Equal(path.Start, path.Segments[^1].End);
        Assert.Equal<Type>([typeof(VectorSegment.Line), typeof(VectorSegment.Arc), typeof(VectorSegment.Arc), typeof(VectorSegment.Line), typeof(VectorSegment.Line)], path.Segments.Map(static segment => segment.GetType()));
        VectorSegment.Arc turned = Assert.IsType<VectorSegment.Arc>(path.Segments[2]);
        Assert.Equal(up > 0, turned.Sweep);
        Assert.Equal(1d, turned.RadiusX, ModelGrid.Model.Absolute);
        Assert.Equal(2d * up, turned.End.Imaginary, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ACircleIsArcsThatGoTheWayItWasDrawn() {
        using ArcCurve circle = new(new Circle(new Plane(new Point3d(3, 0, 0), -Vector3d.ZAxis), 2d));

        VectorSubpath path = await RhinoHost.RunAsync(circle.Subpath(ModelGrid.Model, Plane.WorldXY));

        Assert.All(path.Segments, static segment => Assert.False(Assert.IsType<VectorSegment.Arc>(segment).Sweep));
        Assert.Equal(4d * double.Pi, new VectorPath(path).Length, 1e-6d);
    }
}
