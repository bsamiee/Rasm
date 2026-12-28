using System.Diagnostics.CodeAnalysis;
using Rasm.RhinoCommon.Documents.Compute;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Compute;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GrasshopperItemTests {
    [StringSyntax(StringSyntaxAttribute.Json)]
    private const string Frame = """{"Origin":{"X":1,"Y":2,"Z":3},"XAxis":{"X":0,"Y":1,"Z":0},"YAxis":{"X":0,"Y":0,"Z":1},"ZAxis":{"X":1,"Y":0,"Z":0}}""";

    [Fact]
    public Task ShapesOnAPlaneAreSentAndReadUnderTheNamesRhinoGivesTheirParts()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Plane plane = new(new Point3d(1d, 2d, 3d), Vector3d.YAxis, Vector3d.ZAxis);
            Circle circle = new(plane, 4.5d);
            Sent(plane, "Rhino.Geometry.Plane", Frame);
            Sent(circle, "Rhino.Geometry.Circle", $$$"""{"Plane":{{{Frame}}},"Radius":4.5}""");
            Sent(new Arc(circle, new Interval(0.25d, 1.5d)), "Rhino.Geometry.Arc", $$$"""{"Plane":{{{Frame}}},"Radius":4.5,"AngleDomain":{"T0":0.25,"T1":1.5},"Angle":1.25}""");
            Sent(new Rectangle3d(plane, new Interval(-1d, 2d), new Interval(-3d, 4d)), "Rhino.Geometry.Rectangle3d",
                $$$"""{"Plane":{{{Frame}}},"X":{"T0":-1,"T1":2},"Y":{"T0":-3,"T1":4}}""");
            Sent(new Box(plane, new Interval(0d, 2d), new Interval(0d, 3d), new Interval(0d, 4d)), "Rhino.Geometry.Box",
                $$$"""{"Plane":{{{Frame}}},"X":{"T0":0,"T1":2},"Y":{"T0":0,"T1":3},"Z":{"T0":0,"T1":4}}""");

            Arc older = new GrasshopperItem("Rhino.Geometry.Arc", $$$"""{"Plane":{{{Frame}}},"Radius":2.0,"Angle":1.5}""").Read<Arc>().ThrowIfFail();
            Assert.Equal(2d, older.Radius);
            Assert.Equal(1.5d, older.Angle, 1e-12d);

            static void Sent<T>(T value, string type, [StringSyntax(StringSyntaxAttribute.Json)] string data) where T : notnull {
                Assert.Equal(new GrasshopperItem(type, data), GrasshopperItem.Of(value).ThrowIfFail());
                Assert.Equal(value, new GrasshopperItem(type, data).Read<T>().ThrowIfFail());
            }
        }).OnMainThread);

    [Fact]
    public Task ACurveIsSentAndReadInTheArchiveRhinoItselfWrites()
        => RhinoHost.RunAsync(IO.lift(static () => {
            using LineCurve edge = new(Point3d.Origin, new Point3d(3d, 4d, 0d));
            GrasshopperItem item = GrasshopperItem.Of(edge).ThrowIfFail();
            using LineCurve received = Assert.IsType<LineCurve>(CommonObject.FromJSON(item.Data));
            using LineCurve read = new GrasshopperItem("Rhino.Geometry.LineCurve", Assert.IsType<string>(edge.ToJSON(options: null))).Read<LineCurve>().ThrowIfFail();

            Assert.Equal(("Rhino.Geometry.LineCurve", edge.Line, edge.Line), (item.Type, received.Line, read.Line));
        }).OnMainThread);
}
