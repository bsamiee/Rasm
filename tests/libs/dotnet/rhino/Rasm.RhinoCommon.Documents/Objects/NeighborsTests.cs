using Rasm.RhinoCommon.Documents.Objects;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class NeighborsTests {
    [Fact]
    public async Task AWallIsShelteredByAMirroredCanopyInsideNestedBlocksAndTouchedByItsSlab()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from ids in IO.lift(() => {
                Guid Added(BoundingBox bounds) {
                    using Brep solid = bounds.ToBrep();
                    return doc.Objects.AddBrep(solid);
                }

                using Brep canopy = new BoundingBox(-10, -5, 100, 0, 5, 101).ToBrep();
                int inner = doc.InstanceDefinitions.Add("inner", "", Point3d.Origin, [canopy]);
                Guid nested = doc.Objects.AddInstanceObject(inner, Transform.Translation(0, 20, 0));
                InstanceReferenceGeometry reference = Assert.IsType<InstanceReferenceGeometry>(Assert.IsType<InstanceObject>(doc.Objects.FindId(nested)).Geometry);
                int outer = doc.InstanceDefinitions.Add("outer", "", Point3d.Origin, [reference]);
                Assert.True(doc.Objects.Delete(nested, quiet: true));
                Transform mirror = Transform.Translation(0, -20, 0) * Transform.Mirror(Point3d.Origin, Vector3d.XAxis);
                _ = Added(new BoundingBox(500, 500, 0, 501, 501, 1));
                return (Wall: Added(new BoundingBox(0, 0, 0, 10, 1, 4)), Slab: Added(new BoundingBox(-5, -5, -1, 15, 5, 0)), Canopy: doc.Objects.AddInstanceObject(outer, mirror));
            })
            from observed in new Neighbors(2d).Read(ModelGrid.Model, doc, new ObjectTarget.Ids([ids.Wall]), scene => IO.lift(() => {
                Assert.Equal(ids.Wall, Assert.Single(scene.Subject).Source.Id);
                Assert.Equal(2, scene.Neighbors.Count);
                (PlacedObject slab, NeighborRoles under) = Assert.Single(scene.Neighbors, row => row.Object.Source.Id == ids.Slab);
                Assert.Equal((NeighborRoles.Near | NeighborRoles.Touching, 6), (under, slab.Parts.Count));
                (PlacedObject canopy, NeighborRoles above) = Assert.Single(scene.Neighbors, row => row.Object.Source.Id != ids.Slab);
                Assert.Equal((NeighborRoles.Upwind, 2, ids.Canopy), (above, canopy.Blocks.Count, canopy.Blocks[0]));
                Assert.True(canopy.Placement.Determinant < 0d);
                BoundingBox placed = canopy.Parts.Fold(BoundingBox.Empty, (box, part) => BoundingBox.Union(box, part.Mesh.GetBoundingBox(canopy.Placement)));
                Assert.Equal(0d, placed.Min.DistanceTo(new Point3d(0, -5, 100)), ModelGrid.Model.Absolute);
                Assert.Equal(0d, placed.Max.DistanceTo(new Point3d(10, 5, 101)), ModelGrid.Model.Absolute);
            }))
            select unit));
}
