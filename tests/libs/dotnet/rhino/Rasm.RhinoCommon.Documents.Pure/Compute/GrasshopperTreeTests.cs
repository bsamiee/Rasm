using System.Diagnostics.CodeAnalysis;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Compute;
using Rasm.Testing;
using Rhino;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Compute;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GrasshopperTreeTests {

    // --- [PATHS]

    [Theory]
    [InlineData("{0;3}", new[] { 0, 3 })]
    [InlineData("{ 0; 3; }", new[] { 0, 3 })]
    [InlineData("0;1;2", new[] { 0, 1, 2 })]
    public void APathIsReadInEveryFormServersWrite(string path, int[] expected)
        => Assert.Equal([toSeq(expected)], Branched(path).Bind(static tree => tree.Branches<int>()).ThrowIfFail().Map(static branch => branch.Path));

    [Theory]
    [InlineData("{-1}")]
    [InlineData("{0;abc}")]
    public void AMalformedOrNegativePathIsRefused(string path) => _ = Expect.FailedReason(Branched(path), RhinoReason.Unqualified);

    [Fact]
    public void ARepeatedBranchIsRefused()
        => _ = Expect.FailedReason(GrasshopperTree.OfBranches([(Seq(0, 1), Seq(Some(1))), (Seq(0, 1), Seq(Some(2)))]).Wire("points", 7, static _ => unit), RhinoReason.Repeated);

    [Fact]
    public void EveryUnreadableItemNamesItsBranchAndPlace() {
        GrasshopperItem corrupt = new("Rhino.Geometry.Point3d", "not-json");

        Error failure = GrasshopperTree.OfBranches([(Seq(0), Seq(Some(corrupt))), (Seq(0, 1), Seq(Option<GrasshopperItem>.None, Some(corrupt)))]).Values<Point3d>().RequireFailure();

        Assert.Equal([("{0}", 0), ("{0;1}", 1)], failure.Failures<Fault<RhinoReason>>()
            .Map(static fault => Assert.IsType<(string Path, int Index, Type Read)>(fault.Subject)).Map(static place => (place.Path, place.Index)));
    }

    // --- [ITEMS]

    [Fact]
    public void ValuesAreSentAndReadUnderTheNamesRhinoGivesTheirPartsWithoutRhino() {
        Plane plane = new() { Origin = new Point3d(1d, 2d, 3d), XAxis = Vector3d.YAxis, YAxis = Vector3d.ZAxis, ZAxis = Vector3d.XAxis };
        const string PlaneJson = """{"Origin":{"X":1,"Y":2,"Z":3},"XAxis":{"X":0,"Y":1,"Z":0},"YAxis":{"X":0,"Y":0,"Z":1},"ZAxis":{"X":1,"Y":0,"Z":0}}""";

        Sent(value: true, "System.Boolean", "true");
        Sent(3.5d, "System.Double", "3.5");
        Sent("wall", "System.String", "\"wall\"");
        Sent(new Point3d(1.25d, -2.5d, 3.75d), "Rhino.Geometry.Point3d", """{"X":1.25,"Y":-2.5,"Z":3.75}""");
        Sent(new Line(new Point3d(0d, 0d, 0d), new Point3d(1d, 2d, 3d)), "Rhino.Geometry.Line", """{"From":{"X":0,"Y":0,"Z":0},"To":{"X":1,"Y":2,"Z":3}}""");
        Sent(new Interval(-5d, 10d), "Rhino.Geometry.Interval", """{"T0":-5,"T1":10}""");
        Sent(new MeshFace(0, 1, 2, 3), "Rhino.Geometry.MeshFace", """{"A":0,"B":1,"C":2,"D":3}""");
        Sent(plane, "Rhino.Geometry.Plane", PlaneJson);
        Sent(new Circle { Plane = plane, Radius = 4.5d }, "Rhino.Geometry.Circle", $$"""{"Plane":{{PlaneJson}},"Radius":4.5}""");
        Sent(new Arc { Plane = plane, Radius = 2d, AngleDomain = new Interval(0.25d, 1.5d) }, "Rhino.Geometry.Arc", $$"""{"Plane":{{PlaneJson}},"Radius":2,"AngleDomain":{"T0":0.25,"T1":1.5}}""");
        Sent(Transform.Translation(2d, -3d, 4d), "Rhino.Geometry.Transform",
            """{"M00":1,"M01":0,"M02":0,"M03":2,"M10":0,"M11":1,"M12":0,"M13":-3,"M20":0,"M21":0,"M22":1,"M23":4,"M30":0,"M31":0,"M32":0,"M33":1}""");

        static void Sent<T>(T value, string type, [StringSyntax(StringSyntaxAttribute.Json)] string data) where T : notnull {
            Assert.Equal(new GrasshopperItem(type, data), Assert.Single(GrasshopperTree.Of(value).Wire("value", 7, static _ => unit).ThrowIfFail().InnerTree["{0}"]));
            Assert.Equal([value], GrasshopperTree.Of(new GrasshopperItem(type, data)).Values<T>().ThrowIfFail());
        }
    }

    [Fact]
    public void AnUnsetOrInfiniteNumberIsNeitherSentNorRead() {
        _ = Expect.FailedReason(GrasshopperTree.Of(double.PositiveInfinity).Wire("width", 7, static _ => unit), RhinoReason.Unwritable);
        _ = Expect.FailedReason(GrasshopperTree.Of(Point3d.Unset).Wire("points", 7, static _ => unit), RhinoReason.Unwritable);
        _ = Expect.FailedReason(GrasshopperTree.Of(new GrasshopperItem("System.Double", $"{RhinoMath.UnsetValue:R}")).Values<double>(), RhinoReason.Unreadable);
        _ = Expect.FailedReason(GrasshopperTree.Of(new GrasshopperItem("Rhino.Geometry.Point3d", """{"X":1,"Y":2}""")).Values<Point3d>(), RhinoReason.Unreadable);
    }

    // --- [FIXTURES]

    private static Fin<GrasshopperTree> Branched(string path) => GrasshopperTree.Read(new TreeWire("values", new(StringComparer.Ordinal) { [path] = [new GrasshopperItem("System.Int32", "3")] }));
}
