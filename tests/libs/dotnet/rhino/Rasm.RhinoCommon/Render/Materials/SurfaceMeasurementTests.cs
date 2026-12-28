using System.Runtime.Versioning;
using Rasm.Materials;
using Rasm.Materials.Meshes;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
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
                doc.ModelUnitSystem = UnitSystem.Meters;
                return (Wall: doc.Objects.AddBox(new Box(new BoundingBox(0, 0, 0, 4, 0.3, 3))), Canopy: doc.Objects.AddBox(new Box(new BoundingBox(0, -1, 3, 4, 0, 3.1))));
            })
            let asked = new SurfaceMeasurement(UnitsNet.Length.FromCentimeters(5), new SurfaceMeasures(material_property.visibility, material_property.edge_distance))
            from placed in Instances.Placed([Assert.IsType<RhinoObject>(doc.Objects.FindId(ids.Wall), exactMatch: false)])
            let wall = new ReachedSurface(Assert.Single(placed), [])
            from first in asked.Measure(doc, [wall])
            from fresh in asked.Stale(doc, first)
            from gone in IO.lift(() => Assert.True(doc.Objects.Delete(ids.Canopy, quiet: true)))
            from stale in asked.Stale(doc, first)
            from again in asked.Measure(doc, [wall], first)
            from observed in IO.lift(() => {
                using MeasuredObject before = Assert.Single(first);
                using MeasuredObject after = Assert.Single(again);
                Assert.Empty(fresh);
                Assert.Equal([material_property.visibility], Assert.Single(stale).Properties);
                Assert.Same(before.Surface.Plane(material_property.edge_distance).ValueUnsafe(), after.Surface.Plane(material_property.edge_distance).ValueUnsafe());
                Assert.True(Sheltered(after) < Sheltered(before));
            })
            select unit));

    private static double Sheltered(MeasuredObject wall)
        => AreaDistribution.Of([(wall.Surface, wall.Surface.Plane(material_property.visibility).ValueUnsafe())]).ThrowIfFail().ShareBelow(0.4d);
}
