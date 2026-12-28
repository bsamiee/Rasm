using System.Diagnostics.CodeAnalysis;
using Rasm.RhinoCommon.Documents.Compute;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Compute;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GrasshopperItemTests {
    [StringSyntax(StringSyntaxAttribute.Json)]
    private const string LegacyArcJson = """
        {"Plane":{"Origin":{"X":0,"Y":0,"Z":0},"XAxis":{"X":1,"Y":0,"Z":0},"YAxis":{"X":0,"Y":1,"Z":0}},"Radius":2.0,"Angle":1.5}
        """;

    [Fact]
    public Task GeometryItemsPreservePlanesAndDomainsAndReadLegacyArcAngles()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Plane plane = new(new Point3d(1d, 2d, 3d), Vector3d.XAxis, Vector3d.YAxis);
            Assert.Equal(plane, RoundTripped(plane));

            Circle circle = RoundTripped(new Circle(plane, 4.5d));
            Assert.Equal((4.5d, plane), (circle.Radius, circle.Plane));

            Arc arc = new(circle, new Interval(0.25d, 1.5d));
            Arc read = RoundTripped(arc);
            Assert.Equal((arc.Radius, arc.AngleDomain), (read.Radius, read.AngleDomain));

            Arc legacy = new GrasshopperItem("Rhino.Geometry.Arc", LegacyArcJson).Read<Arc>().ThrowIfFail();
            Assert.Equal((2d, 1.5d), (legacy.Radius, double.Round(legacy.Angle, 12, MidpointRounding.ToEven)));

            Rectangle3d rectangle = RoundTripped(new Rectangle3d(plane, new Interval(-1d, 2d), new Interval(-3d, 4d)));
            Assert.Equal((new Interval(-1d, 2d), new Interval(-3d, 4d)), (rectangle.X, rectangle.Y));

            Box box = RoundTripped(new Box(plane, new Interval(0d, 2d), new Interval(0d, 3d), new Interval(0d, 4d)));
            Assert.Equal((new Interval(0d, 2d), new Interval(0d, 3d), new Interval(0d, 4d)), (box.X, box.Y, box.Z));

            using LineCurve edge = new(Point3d.Origin, new Point3d(3d, 4d, 0d));
            using LineCurve sent = RoundTripped(edge);
            Assert.Equal(edge.Line, sent.Line);

            static T RoundTripped<T>(T value) where T : notnull => GrasshopperItem.Of(value).Bind(static item => item.Read<T>()).ThrowIfFail();
        }).OnMainThread);
}
