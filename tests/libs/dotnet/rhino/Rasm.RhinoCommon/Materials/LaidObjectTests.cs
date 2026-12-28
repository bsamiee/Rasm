using Rasm.Materials;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Materials;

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
            from windows in IO.lift(() => {
                using ObjectAttributes plain = new();
                int block = doc.InstanceDefinitions.Add("Window", "", Point3d.Origin, [wall.Geometry], [plain]);
                return Seq(10d, 20d).Map(x => Assert.IsType<RhinoObject>(doc.Objects.FindId(doc.Objects.AddInstanceObject(block, Transform.Translation(x, 0, 0))), exactMatch: false)).Strict();
            })
            from inside in Instances.Placed(windows)
            from names in PlacedRecord.Ids(inside)
            from marked in MaterialOverrides.Edit(doc, inside.Take(1), (_, _) => painted[0].Overrides)
            from separate in Instances.Separate(doc, inside)
            from after in PlacedRecord.Ids(separate)
            from read in MaterialOverrides.Read(separate)
            from comparedBlocks in IO.lift(() => {
                Assert.NotEqual(names[0], names[1]);
                Assert.Equal(names, after);
                Assert.NotEqual(separate[0].Object.Id, separate[1].Object.Id);
                Assert.Equal(marked[0].Overrides.Strokes[0].Stroke.Id, read[0].Overrides.Strokes[0].Stroke.Id);
                Assert.Empty(read[1].Overrides.Strokes);
            })
            from measured in Scopes.Acquired(measurement.Measure(doc, placed.Map(static row => new ReachedSurface(row, [])).Strict()))
            from laid in LaidObject.Of(doc, DesignMaterial.Definition.Default, measured[0], measurement.Measures.Reach)
            from compared in IO.lift(() => Assert.All(laid.Stroked(Front(measured[0].Mesh))["repair"],
                static point => Assert.Equal((0f, -1f), (float.Round(point.position.Z, 4, MidpointRounding.ToEven), float.Round(point.facing.Z, 4, MidpointRounding.ToEven)))))
            select unit).Bracket()));

        static int[] Front(Mesh wall) {
            Point3d[] corners = [.. wall.Faces.ToIntArray(asTriangles: true).Select(wall.Vertices.Point3dAt)];
            return [.. Enumerable.Range(0, corners.Length / 3).Where(face => new Plane(corners[3 * face], corners[3 * face + 1], corners[3 * face + 2]).Normal * -Vector3d.YAxis > 0.5)];
        }
    }
}
