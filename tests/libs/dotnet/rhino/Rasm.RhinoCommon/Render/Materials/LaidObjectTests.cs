using System.Drawing;
using System.Runtime.Versioning;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Maps;
using Rasm.Materials.Meshes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Materials;

// --- [TESTS] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class LaidObjectTests {
    private static readonly SurfaceMeasurement s_measurement = new(UnitsNet.Length.FromCentimeters(5), new SurfaceMeasures(LaidObject.Reads));

    [Fact]
    public async Task ARoofRaisedOverHalfACornerFormsTheWallsItSheltersAgainAndNoOthers()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc => (
            from model in IO.lift(() => Built(doc))
            from placed in Instances.Placed(Seq(model.Corner, model.Garden).Map(id => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false)).Strict())
            let walls = placed.Map(static row => new ReachedSurface(row, [])).Strict()
            from first in Scopes.Acquired(s_measurement.Measure(doc, walls))
            from before in first.MapM(wall => Faces(doc, wall))
            from raised in IO.lift(() => Assert.NotEqual(Guid.Empty, doc.Objects.Transform(model.Roof, Transform.Translation(0d, 0d, 0.4d * model.Meter), deleteOriginal: true)))
            from again in Scopes.Acquired(s_measurement.Measure(doc, walls, first))
            from after in again.MapM(wall => Faces(doc, wall))
            from compared in IO.lift(() => {
                Assert.Equal(before[1], after[1]);
                Assert.Equal(before[0].Keys.ToHashSet(), after[0].Keys.ToHashSet());
                Assert.NotEqual(before[0][-Vector3d.YAxis], after[0][-Vector3d.YAxis]);
                Assert.Equal(before[0][-Vector3d.XAxis], after[0][-Vector3d.XAxis]);
            })
            select compared).Bracket()));

    private static (Guid Corner, Guid Garden, Guid Roof, double Meter) Built(RhinoDoc doc) {
        double meter = Quantities.As(UnitsNet.Length.FromMeters(1), doc.ModelUnits);
        using PolylineCurve plan = new([
            new Point3d(0d, 0d, 0d), new Point3d(6d * meter, 0d, 0d), new Point3d(6d * meter, 0.3 * meter, 0d), new Point3d(0.3 * meter, 0.3 * meter, 0d),
            new Point3d(0.3 * meter, 6d * meter, 0d), new Point3d(0d, 6d * meter, 0d), new Point3d(0d, 0d, 0d),
        ]);
        using Extrusion corner = Extrusion.Create(plan, Plane.WorldXY, 3d * meter, cap: true);
        return (doc.Objects.AddExtrusion(corner), Added(0d, -9d, 0d, 4d, -8.7, 2d), Added(3d, -1d, 3d, 6.6, 1.3, 3.1), meter);

        Guid Added(double x0, double y0, double z0, double x1, double y1, double z1) {
            using Brep solid = new BoundingBox(x0 * meter, y0 * meter, z0 * meter, x1 * meter, y1 * meter, z1 * meter).ToBrep();
            return doc.Objects.AddBrep(solid);
        }
    }

    private static IO<HashMap<Vector3d, Seq<UInt128>>> Faces(RhinoDoc doc, MeasuredObject wall)
        => from laid in LaidObject.Of(doc, DesignMaterial.Definition.Default, wall, s_measurement.Measures)
           from extent in IO.lift(laid.Extent(side: 1))
           from found in IO.lift(static () => Atom(Seq<(Rectangle Window, UInt128 Identity)>()))
           from formed in laid.Formed(extent, chart => found.SwapIO(held => held.Add((chart.Window, chart.Identity))).Bind(static _ => IO.lift(MaterialMaps.Of(MaterialValues.Empty))))
           select toHashMap(found.Value.GroupBy(row => Facing(wall.Mesh, row.Window, formed.Extent), static row => row.Identity)
               .Select(static alike => (alike.Key, toSeq(alike.Order()).Strict())));

    private static Vector3d Facing(Mesh wall, Rectangle window, PixelExtent extent) {
        MeshFace face = wall.Faces.First(face => {
            Point2d middle = (new Point2d(wall.TextureCoordinates[face.A]) + new Point2d(wall.TextureCoordinates[face.B]) + new Point2d(wall.TextureCoordinates[face.C])) / 3d;
            return window.Contains((int)(middle.X * extent.Width), (int)((1d - middle.Y) * extent.Height));
        });
        Vector3d normal = Vector3d.CrossProduct(wall.Vertices.Point3dAt(face.B) - wall.Vertices.Point3dAt(face.A), wall.Vertices.Point3dAt(face.C) - wall.Vertices.Point3dAt(face.A));
        _ = normal.Unitize();
        return new Vector3d(double.Round(normal.X), double.Round(normal.Y), double.Round(normal.Z));
    }
}
