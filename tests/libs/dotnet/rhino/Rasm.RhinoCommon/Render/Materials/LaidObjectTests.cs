using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Materials.Meshes;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Materials;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LaidObjectTests {
    [Fact]
    public async Task AStrokeLiesOnTheFrontOfTheWallItWasPaintedOnAndFacesOut() {
        SurfaceMeasurement measurement = new(UnitsNet.Length.FromCentimeters(5), new SurfaceMeasures(SurfaceMeasures.Reads(DesignMaterial.Definition.Default.Design)));

        _ = await RhinoHost.RunAsync(RhinoHost.Headless(doc => (
            from wall in IO.lift(() => {
                doc.ModelUnitSystem = UnitSystem.Meters;
                return Assert.IsType<RhinoObject>(doc.Objects.FindId(doc.Objects.AddBox(new Box(new BoundingBox(0d, -9d, 0d, 4d, -8.7, 2d)))), exactMatch: false);
            })
            from placed in Instances.Placed([wall])
            from painted in MaterialOverrides.Edit(doc, placed, static (_, held) =>
                held.Paint("repair", new SurfaceStroke(Guid.NewGuid(), [new StrokePoint(new Point3d(2d, -9d, 1d), -Vector3d.YAxis, 0.2, 1d)])))
            from measured in Scopes.Acquired(measurement.Measure(doc, placed.Map(static row => new ReachedSurface(row, [])).Strict()))
            from laid in LaidObject.Of(doc, DesignMaterial.Definition.Default, measured[0], measurement.Measures.Reach)
            from extent in IO.lift(laid.Extent(side: 1))
            from charts in IO.lift(static () => Atom(Seq<LaidDomain>()))
            from formed in laid.Formed(extent, chart => charts.SwapIO(held => held.Add(chart)).Bind(static _ => IO.lift(MaterialMaps.Of(MaterialValues.Empty))))
            from compared in IO.lift(() => Assert.All(Assert.Single(charts.Value, chart => Faces(measured[0].Mesh, chart, formed.Extent)).Instance.Strokes["repair"],
                static point => Assert.Equal((0f, -1f), (float.Round(point.position.Z, 4), float.Round(point.facing.Z, 4)))))
            select unit).Bracket()));

        static bool Faces(Mesh wall, LaidDomain chart, PixelExtent extent) {
            MeshFace face = wall.Faces.First(face => {
                Point2d middle = (new Point2d(wall.TextureCoordinates[face.A]) + new Point2d(wall.TextureCoordinates[face.B]) + new Point2d(wall.TextureCoordinates[face.C])) / 3d;
                return chart.Window.Contains((int)(middle.X * extent.Width), (int)((1d - middle.Y) * extent.Height));
            });
            return new Plane(wall.Vertices.Point3dAt(face.A), wall.Vertices.Point3dAt(face.B), wall.Vertices.Point3dAt(face.C)).Normal * -Vector3d.YAxis > 0.5;
        }
    }
}
