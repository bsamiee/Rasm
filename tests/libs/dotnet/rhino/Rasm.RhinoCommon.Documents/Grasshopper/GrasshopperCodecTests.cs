using System.Diagnostics.CodeAnalysis;
using Rasm.RhinoCommon.Documents.Grasshopper;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GrasshopperCodecTests {
    [StringSyntax(StringSyntaxAttribute.Json)]
    private const string LegacyArcJson = """
        {"Plane":{"Origin":{"X":0,"Y":0,"Z":0},"XAxis":{"X":1,"Y":0,"Z":0},"YAxis":{"X":0,"Y":1,"Z":0}},"Radius":2.0,"Angle":1.5}
        """;

    [Fact]
    public Task NativeGeometryCodecsPreservePlanesAndDomainsAndReadLegacyArcAngles()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Plane plane = new(new Point3d(1d, 2d, 3d), Vector3d.XAxis, Vector3d.YAxis);
            Assert.Equal(plane, GrasshopperCodecs.Plane.Encode(plane).Bind(GrasshopperCodecs.Plane.Decode));

            Circle circle = new(plane, 4.5d);
            Assert.Equal((4.5d, plane),
                GrasshopperCodecs.Circle.Encode(circle).Bind(GrasshopperCodecs.Circle.Decode).Map(static decoded => (decoded.Radius, decoded.Plane)));

            Arc arc = new(circle, new Interval(0.25d, 1.5d));
            Assert.Equal((arc.Radius, arc.AngleDomain),
                GrasshopperCodecs.Arc.Encode(arc).Bind(GrasshopperCodecs.Arc.Decode).Map(static decoded => (decoded.Radius, decoded.AngleDomain)));

            Assert.Equal((2d, 1.5d),
                GrasshopperCodecs.Arc.Decode(LegacyArcJson).Map(static decoded => (decoded.Radius, double.Round(decoded.Angle, 12, MidpointRounding.ToEven))));

            Rectangle3d rectangle = new(plane, new Interval(-1d, 2d), new Interval(-3d, 4d));
            Assert.Equal((rectangle.X, rectangle.Y),
                GrasshopperCodecs.Rectangle.Encode(rectangle).Bind(GrasshopperCodecs.Rectangle.Decode).Map(static decoded => (decoded.X, decoded.Y)));

            Box box = new(plane, new Interval(0d, 2d), new Interval(0d, 3d), new Interval(0d, 4d));
            Assert.Equal((box.X, box.Y, box.Z),
                GrasshopperCodecs.Box.Encode(box).Bind(GrasshopperCodecs.Box.Decode).Map(static decoded => (decoded.X, decoded.Y, decoded.Z)));
        }).OnMainThread);
}
