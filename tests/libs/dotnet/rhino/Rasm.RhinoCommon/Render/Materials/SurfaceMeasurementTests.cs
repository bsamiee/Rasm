using System.Runtime.Versioning;
using Rasm.Materials;
using Rasm.Materials.Meshes;
using Rasm.Materials.Surroundings;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Materials;

// --- [TESTS] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class SurfaceMeasurementTests {
    [Fact]
    public async Task ACanopyThatLeavesAWallChangesItsShelterAndKeepsItsEdges()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from ids in IO.lift(() => {
                double meter = Quantities.As(UnitsNet.Length.FromMeters(1), doc.ModelUnits);
                Guid Added(double x0, double y0, double z0, double x1, double y1, double z1) {
                    using Brep solid = new BoundingBox(x0 * meter, y0 * meter, z0 * meter, x1 * meter, y1 * meter, z1 * meter).ToBrep();
                    return doc.Objects.AddBrep(solid);
                }

                return (Wall: Added(0, 0, 0, 4, 0.3, 3), Canopy: Added(0, -1, 3, 4, 0, 3.1));
            })
            let asked = new SurfaceMeasurement(UnitsNet.Length.FromCentimeters(5), new SurfaceMeasures(material_property.visibility, material_property.edge_distance))
            from placed in Instances.Placed([Assert.IsType<RhinoObject>(doc.Objects.FindId(ids.Wall), exactMatch: false)])
            let wall = new ReachedSurface(Assert.Single(placed), [])
            from first in asked.Measure(doc, [wall])
            from fresh in asked.Stale(doc, first)
            from moved in IO.lift(() => doc.Objects.Delete(ids.Canopy, quiet: true))
            from stale in asked.Stale(doc, first)
            from again in asked.Measure(doc, [wall], first)
            from observed in IO.lift(() => {
                using MeasuredObject before = Assert.Single(first);
                using MeasuredObject after = Assert.Single(again);
                Assert.True(moved);
                Assert.Empty(fresh);
                Assert.Equal([material_property.visibility], Assert.Single(stale).Properties);
                Assert.Same(before.Surface.Plane(material_property.edge_distance).ValueUnsafe(), after.Surface.Plane(material_property.edge_distance).ValueUnsafe());
                Assert.True(Sheltered(after) < Sheltered(before));
            })
            select unit));

    private static double Sheltered(MeasuredObject wall)
        => AreaDistribution.Of([(wall.Surface, wall.Surface.Plane(material_property.visibility).ValueUnsafe())]).ThrowIfFail().ShareBelow(0.4d);
}
