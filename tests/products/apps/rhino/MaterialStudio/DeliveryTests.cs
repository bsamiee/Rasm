using System.Numerics;
using MaterialStudio.Delivery;
using NetTopologySuite.Geometries;
using Rasm.Geometry.Curves;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.DocObjects;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DeliveryTests {
    private const double Tolerance = 0.002;

    private static LineString Line(double left, double foot, double right, double top) => GeometryFactory.Default.CreateLineString([new(left, foot), new(right, top)]);

    private static MaterialPiece Brick(ArcPolygon outline)
        => new() { Element = 1u, Part = 0, Face = 0, Place = new(0, 0), Middle = Complex.Zero, Along = Complex.One, Size = (0.215, 0.065, 0.1025), Outline = outline };

    private static Seq<(double X, double Y)> Corners(LineString line) => toSeq(line.Coordinates).Map(static at => (double.Round(at.X, 6), double.Round(at.Y, 6))).Strict();

    // --- [DRAWING]

    [Fact]
    public void TheSideASawMadeIsNoEdgeOfAJoint() {
        MaterialPiece piece = Brick(new ArcPolygon([new(new(0d, 0d)), new(new(0.215, 0d), 0.1) { IsCut = true }, new(new(0.15, 0.065)), new(new(0d, 0.065))]));

        Assert.Equal([(0.15, 0.065), (0d, 0.065), (0d, 0d), (0.215, 0d)], Corners(Assert.Single(BondLines.Drawn([piece], [], middles: false))));
    }

    [Fact]
    public void AWholeBrickIsOneClosedLineInSharesOfARepeat() {
        LineString line = Assert.Single(BondLines.Drawn([Brick(ArcPolygon.Rectangle(0d, 0d, 0.2, 0.05))], [], middles: false, side: 2d));

        Assert.True(line.IsClosed);
        Assert.Equal(0.25, line.Length, 9);
    }

    [Fact]
    public void ABedRunsOnPastThePerpendsThatMeetIt() {
        MaterialPiece brick = Brick(ArcPolygon.Rectangle(0d, 0d, 0.2, 0.05));
        Seq<LineString> lines = BondLines.Middles([Joint(0d, 0.07, 0.1, 0.07), Joint(0.3, 0.07, 0.1, 0.07), Joint(0.1, 0d, 0.1, 0.07)]);

        Assert.Equal([[(0d, 0.07), (0.3, 0.07)], [(0.1, 0d), (0.1, 0.07)]], lines.Map(Corners).OrderBy(static line => line[0].X));

        LayoutJoint Joint(double left, double foot, double right, double top)
            => new(brick, brick, new VectorSubpath(new Complex(left, foot), [new VectorSegment.Line(new Complex(right, top))]), 0.01);
    }

    [Fact]
    public void ARunningBondIsOneUnbrokenHatchLineForEachCourseAndOneDashedLineForEachRowOfPerpends() {
        Seq<LineString> joints = toSeq(Enumerable.Range(0, 10)).Bind(static course => Line(0d, course / 10d, 1d, course / 10d)
            .Cons(toSeq(Enumerable.Range(0, 3)).Map(place => (2 * place + course % 2) / 6d).Map(at => Line(at, course / 10d, at, (course + 1) / 10d)))).Strict();
        (Seq<HatchRow> beds, Seq<HatchRow> perpends) = HatchRow.Of(joints, Tolerance).ThrowIfFail().Partition(static row => row.Angle is 0d);

        Assert.Equal(10, beds.Count);
        Assert.All(beds, static row => Assert.Empty(row.Dashes));
        Assert.All(beds.Map(static (row, index) => (row.Base.Y, Course: index / 10d)), static row => Assert.Equal(row.Course, row.Y, 9));
        Assert.Equal(6, perpends.Count);
        Assert.All(perpends, static row => Assert.Equal([.. Enumerable.Range(0, 10).Select(static at => at % 2 is 0 ? 0.1 : -0.1)], row.Dashes.Map(static dash => double.Round(dash, 9))));
    }

    [Fact]
    public void ACourseOnTheEdgeOfTheRepeatStaysOneHatchLine() {
        HatchRow bed = Assert.Single(HatchRow.Of([Line(0d, 1e-9, 0.5, 1e-9), Line(0.5, 1d - 1e-9, 1d, 1d - 1e-9)], Tolerance).ThrowIfFail());

        Assert.Empty(bed.Dashes);
        Assert.Equal(0d, bed.Base.Y, 6);
    }

    [Theory]
    [InlineData(10d, false)]
    [InlineData(3d, true)]
    public void AJointIsOneLineOnceItsTwoEdgesLeaveNoWhiteBetweenThem(double millimeters, bool single)
        => Assert.Equal(single, BondDrawing.OneLine(new DeliverySettings(), UnitsNet.Length.FromMillimeters(millimeters)));

    // --- [FILES]

    [Fact]
    public void TheMapsOfAnObjectCarryAMetalsColorAsReflectanceAndAnEvenLightAtItsStrength() {
        PixelFrame colors = PixelFrame.Row([new Vector4(0.9f, 0.6f, 0.2f, 1f), new Vector4(0.4f, 0.3f, 0.1f, 1f)], new PixelContent.Values()).ThrowIfFail();
        MaterialMaps maps = ObjectMaps.Joined([
            new MaterialSlot(TextureType.PBR_BaseColor, [], Textured: true),
            new MaterialSlot(TextureType.PBR_Metallic, [1f, 1f, 1f], Textured: false),
            new MaterialSlot(TextureType.PBR_Emission, [0.5f, 0.5f, 0.5f], Textured: false),
        ], HashMap((TextureType.PBR_BaseColor, colors)), emission: 200d, relief: 0d).ThrowIfFail();

        Assert.Equal(new Vector4(0.4f, 0.3f, 0.1f, 1f), maps.Sample(new System.Drawing.Point(1, 0), material_property.conductor));
        Assert.Equal(new Vector4(0.5f, 0.5f, 0.5f, 200f), maps.Range(material_property.emission).Most);
        Assert.False(maps.Range(material_property.emission).Varies(0));
    }

    [Fact]
    public void AnObjectInMillimetersWithZUpLeavesInMetersWithYUpAtItsPlace() {
        using Mesh wall = new();
        _ = wall.Vertices.AddVertices([new Point3d(1_000d, 2_000d, 3_000d), new Point3d(3_000d, 2_000d, 3_000d), new Point3d(3_000d, 2_000d, 7_000d), new Point3d(1_000d, 2_000d, 7_000d)]);
        _ = wall.Faces.AddFace(0, 1, 2, 3);
        _ = wall.Normals.ComputeNormals();
        (Seq<Vector3> corners, (double X, double Y, double Z) origin, Vector3 facing) = ObjectMaps.Body(wall, meters: 0.001) switch {
            var body => (toSeq(body.Positions.ToArray()).Map(at => Vector3.Transform(at, body.Frame)).Strict(), body.Origin, Vector3.TransformNormal(body.Normals.Values.Span[0], body.Frame)),
        };

        Assert.Equal((2d, 5d, -2d), (double.Round(origin.X, 9), double.Round(origin.Y, 9), double.Round(origin.Z, 9)));
        Assert.Equal([new(-1f, -2f, 0f), new(1f, -2f, 0f), new(1f, 2f, 0f), new(-1f, 2f, 0f)], corners.Map(static at => Vector3.Round(at, 5)));
        Assert.True(facing.Z > 0f);
    }

    [Fact]
    public void PicturesOfDifferentSizesMakeNoMaps() {
        HashMap<TextureType, PixelFrame> pictures = HashMap(
            (TextureType.PBR_BaseColor, PixelFrame.Row([Vector4.One, Vector4.One], new PixelContent.Values()).ThrowIfFail()),
            (TextureType.PBR_Roughness, PixelFrame.Row([Vector4.One], new PixelContent.Values()).ThrowIfFail()));

        _ = Expect.FailedReason(ObjectMaps.Joined([
            new MaterialSlot(TextureType.PBR_BaseColor, [], Textured: true), new MaterialSlot(TextureType.PBR_Roughness, [], Textured: true),
        ], pictures, emission: 1d, relief: 0d), RhinoReason.Mismatched);
    }
}
