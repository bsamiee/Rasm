using Rasm.RhinoCommon.Documents.Host;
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
                return (Wall: Added(new BoundingBox(0, 0, 0, 10, 1, 4)), Slab: Added(new BoundingBox(-5, -5, -1, 15, 5, 0)), Eave: Added(new BoundingBox(0, 2, 5, 10, 3, 6)),
                    Canopies: Seq(doc.Objects.AddInstanceObject(outer, mirror), doc.Objects.AddInstanceObject(outer, Transform.Translation(0, 0, 100) * mirror)));
            })
            let around = new Neighbors(2d)
            from scene in around.Find(ModelGrid.Model, doc, new ObjectTarget.Ids([ids.Wall]))
            from meshes in PlacedMesh.Of(ModelGrid.Model, scene.Around)
            from mirrored in IO.lift(() => {
                Assert.Equal(ids.Wall, Assert.Single(scene.Subject).Object.Object.Id);
                Assert.Equal(4, scene.Around.Count);
                NeighborRoles Role(Guid owner) => around.Roles(ModelGrid.Model, scene.Subject[0].Bounds, Assert.Single(scene.Around, row => row.Object.Owner.Id == owner).Bounds);
                Assert.Equal((NeighborRoles.Near | NeighborRoles.Touching, NeighborRoles.Near | NeighborRoles.Upwind, NeighborRoles.Upwind),
                    (Role(ids.Slab), Role(ids.Eave), Role(ids.Canopies[0])));
                PlacedMesh[] canopies = [.. ids.Canopies.Map(id => Assert.Single(meshes, row => row.Body.Object.Owner.Id == id))];
                Assert.Equal(2, canopies[0].Body.Object.Within.Count);
                Assert.Same(canopies[0].Mesh, canopies[1].Mesh);
                return canopies[0];
            })
            from canopy in Scopes.Acquired(mirrored.InWorld)
            from placed in IO.lift(() => {
                BoundingBox box = canopy.GetBoundingBox(accurate: true);
                Assert.Equal(0d, box.Min.DistanceTo(new Point3d(0, -5, 100)), ModelGrid.Model.Absolute);
                Assert.Equal(0d, box.Max.DistanceTo(new Point3d(10, 5, 101)), ModelGrid.Model.Absolute);
                Assert.Equal(1, canopy.SolidOrientation());
            })
            select unit));

    [Fact]
    public async Task AnImportedWallIsClosedAndTurnedOutwardAndStillNamesItsOwnFaces()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from id in IO.lift(() => {
                using Mesh wall = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 10, 1, 4), 1, 1, 1);
                int front = Enumerable.Range(0, wall.Faces.Count).Single(face => wall.Faces.GetFaceCenter(face).Y < 1e-9);
                int low = wall.Vertices.Add(0, 0, 2);
                int high = wall.Vertices.Add(10, 0, 2);
                int[] corners = [.. new[] { new Point3d(0, 0, 0), new Point3d(10, 0, 0), new Point3d(10, 0, 4), new Point3d(0, 0, 4) }.Select(at => wall.Vertices.Add(at))];
                Assert.True(wall.Faces.SetFace(front, corners[0], corners[1], high, low));
                _ = wall.Faces.AddFace(high, corners[2], corners[3], low);
                _ = wall.Compact();
                wall.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true);
                Assert.False(wall.IsClosed);
                return doc.Objects.AddMesh(wall);
            })
            from scene in new Neighbors(1d).Find(ModelGrid.Model, doc, new ObjectTarget.Ids([id]))
            from meshes in PlacedMesh.Of(ModelGrid.Model, scene.Subject)
            from observed in IO.lift(() => {
                PlacedMesh wall = Assert.Single(meshes);
                Mesh source = Assert.IsType<Mesh>(doc.Objects.FindId(id).Geometry);
                Assert.Equal((1, 0), (wall.Mesh.SolidOrientation(), wall.Mesh.Faces.QuadCount));
                Assert.All(Enumerable.Range(0, wall.Mesh.Faces.Count), face => {
                    MeshFace named = source.Faces[wall.Faces[face].IfNone(ComponentIndex.Unset).Index];
                    Plane plane = new(source.Vertices.Point3dAt(named.A), source.Vertices.Point3dAt(named.B), source.Vertices.Point3dAt(named.C));
                    Assert.Equal(0d, plane.DistanceTo(wall.Mesh.Faces.GetFaceCenter(face)), 1e-6);
                });
            })
            select unit));
}
