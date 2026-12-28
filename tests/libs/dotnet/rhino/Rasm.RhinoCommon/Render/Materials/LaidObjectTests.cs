using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;
using Rasm.Materials.Meshes;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Materials;

// --- [TESTS] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class LaidObjectTests {
    private static readonly SurfaceMeasurement s_measurement = new(UnitsNet.Length.FromCentimeters(5), new SurfaceMeasures(LaidObject.Reads(DesignMaterial.Definition.Default.Design)));

    [Fact]
    public async Task ARoofRaisedOverHalfACornerFormsTheWallsItSheltersAgainAndNoOthers()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc => (
            from model in IO.lift(() => Built(doc))
            from placed in Instances.Placed(Seq(model.Corner, model.Garden).Map(id => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false)).Strict())
            let walls = placed.Map(static row => new ReachedSurface(row, [])).Strict()
            from first in Scopes.Acquired(s_measurement.Measure(doc, walls))
            from before in first.MapM(wall => Faces(doc, wall))
            from raised in IO.lift(() => Assert.NotEqual(Guid.Empty, doc.Objects.Transform(model.Roof, Transform.Translation(0d, 0d, 0.4d), deleteOriginal: true)))
            from again in Scopes.Acquired(s_measurement.Measure(doc, walls, first))
            from after in again.MapM(wall => Faces(doc, wall))
            from compared in IO.lift(() => {
                Assert.Equal(before[1], after[1]);
                Assert.Equal(toHashSet(before[0].Keys), toHashSet(after[0].Keys));
                Assert.NotEqual(before[0][-Vector3d.YAxis], after[0][-Vector3d.YAxis]);
                Assert.Equal(before[0][-Vector3d.XAxis], after[0][-Vector3d.XAxis]);
            })
            select compared).Bracket()));

    [Fact]
    public async Task AStormFormsEveryFaceAtOnceAndAPaintedOneOnceMoreWithTheStrokeOnItsFront()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc => (
            from model in IO.lift(() => Built(doc))
            from design in IO.lift(MaterialDesign.From(
                """{ "formed": [{ "stage": "material_rammed_earth", "base": "ochre" }, { "stage": "material_weathering", "base": "wall_rain" }] }"""))
            from placed in Instances.Placed([Assert.IsType<RhinoObject>(doc.Objects.FindId(model.Garden), exactMatch: false)])
            from painted in MaterialOverrides.Edit(doc, placed, static (_, held) =>
                held.Paint("repair", new SurfaceStroke(Guid.NewGuid(), [new StrokePoint(new Point3d(2d, -9d, 1d), -Vector3d.YAxis, 0.2, 1d)])))
            from measured in Scopes.Acquired(s_measurement.Measure(doc, placed.Map(static row => new ReachedSurface(row, [])).Strict()))
            from formed in Formed(doc, new MaterialFinish(design), measured[0])
            from compared in IO.lift(() => {
                Assert.Equal(2, formed.Parts.Count);
                (LaidDomain whole, LaidDomain face) = (formed.Parts[0].Part, formed.Parts[1].Part);
                Assert.Equal((whole.Area, whole.Area), (whole.Window, face.Area));
                Assert.True(whole.Instance.Strokes.IsEmpty);
                Assert.All(formed.Parts, static row => Assert.True(row.Crossing > 0));
                Assert.Equal(-Vector3d.YAxis, Facing(measured[0].Mesh, face.Window, formed.Extent));
                Assert.All(face.Instance.Strokes["repair"], static point => Assert.Equal((0f, -1f), (float.Round(point.position.Z, 4), float.Round(point.facing.Z, 4))));
            })
            select compared).Bracket()));

    private static (Guid Corner, Guid Garden, Guid Roof) Built(RhinoDoc doc) {
        doc.ModelUnitSystem = UnitSystem.Meters;
        using PolylineCurve plan = new([
            new Point3d(0d, 0d, 0d), new Point3d(6d, 0d, 0d), new Point3d(6d, 0.3, 0d), new Point3d(0.3, 0.3, 0d), new Point3d(0.3, 6d, 0d), new Point3d(0d, 6d, 0d), new Point3d(0d, 0d, 0d),
        ]);
        using Extrusion corner = Extrusion.Create(plan, Plane.WorldXY, 3d, cap: true);
        return (doc.Objects.AddExtrusion(corner), doc.Objects.AddBox(new Box(new BoundingBox(0d, -9d, 0d, 4d, -8.7, 2d))), doc.Objects.AddBox(new Box(new BoundingBox(3d, -1d, 3d, 6.6, 1.3, 3.1))));
    }

    private static IO<(Seq<(LaidDomain Part, int Crossing)> Parts, PixelExtent Extent)> Formed(RhinoDoc doc, MaterialFinish finish, MeasuredObject wall)
        => from laid in LaidObject.Of(doc, finish, wall, s_measurement.Measures.Reach)
           from extent in IO.lift(laid.Extent(side: 1))
           from found in IO.lift(static () => Atom(Seq<(LaidDomain Part, int Crossing)>()))
           from formed in laid.Formed(extent, part =>
               from onward in part.Write(Room<Vector4>(part.Area), Room<uint>(part.Area))
               from kept in found.SwapIO(held => held.Add((part, onward.Length)))
               from bare in IO.lift(MaterialMaps.Of(MaterialValues.Empty))
               select bare)
           select (found.Value, formed.Extent);

    private static Func<Span2D<T>> Room<T>(Rectangle area) where T : unmanaged {
        T[] texels = new T[area.Width * area.Height];
        return () => new Span2D<T>(texels, area.Height, area.Width);
    }

    private static IO<HashMap<Vector3d, Seq<UInt128>>> Faces(RhinoDoc doc, MeasuredObject wall)
        => Formed(doc, DesignMaterial.Definition.Default, wall).Map(formed => toHashMap(formed.Parts.GroupBy(row => Facing(wall.Mesh, row.Part.Window, formed.Extent), static row => row.Part.Identity)
            .Select(static alike => (alike.Key, toSeq(alike.Order()).Strict()))));

    private static Vector3d Facing(Mesh wall, Rectangle window, PixelExtent extent) {
        MeshFace face = wall.Faces.First(face => {
            Point2d middle = (new Point2d(wall.TextureCoordinates[face.A]) + new Point2d(wall.TextureCoordinates[face.B]) + new Point2d(wall.TextureCoordinates[face.C])) / 3d;
            return window.Contains((int)(middle.X * extent.Width), (int)((1d - middle.Y) * extent.Height));
        });
        Vector3d normal = new Plane(wall.Vertices.Point3dAt(face.A), wall.Vertices.Point3dAt(face.B), wall.Vertices.Point3dAt(face.C)).Normal;
        return new Vector3d(double.Round(normal.X), double.Round(normal.Y), double.Round(normal.Z));
    }
}
