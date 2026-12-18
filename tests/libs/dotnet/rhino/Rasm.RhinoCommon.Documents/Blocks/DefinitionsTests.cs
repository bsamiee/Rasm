using CsCheck;
using Rasm.RhinoCommon.Documents.Blocks;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Blocks;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DefinitionsTests {
    [Fact]
    public Task ChangingTheInsertionPlaneRebasesTheMemberAndCompensatesEveryPlacementOnlyWhenRequested()
        => ModelGrid.Point.Select(ModelGrid.Point, Gen.Bool).SampleAsync(static async (point, origin, keep) => {
            Plane insertion = new(origin, Vector3d.YAxis, -Vector3d.XAxis);
            Point3d local = new(point.Y - origin.Y, origin.X - point.X, point.Z - origin.Z);
            Transform first = Transform.Translation(3, -7, 11);
            Transform second = Transform.Scale(Plane.WorldXY, 2, 3, 1) * Transform.Rotation(Math.PI / 3, Vector3d.YAxis, Point3d.Origin);

            (Point3d member, Point3d a, Point3d b) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from mark in use(() => new Point(point))
                let index = doc.InstanceDefinitions.Add("Anchor", "", Point3d.Origin, [mark])
                let definition = doc.InstanceDefinitions[index].Id
                let one = doc.Objects.AddInstanceObject(index, first)
                let two = doc.Objects.AddInstanceObject(index, second)
                from moved in Definitions.Move(doc, definition, insertion, keep)
                let rebased = Assert.IsType<Point>(Assert.Single(Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(definition)).GetObjects()).Geometry).Location
                select (rebased, Assert.IsType<InstanceObject>(doc.Objects.FindId(one)).InstanceXform * rebased,
                    Assert.IsType<InstanceObject>(doc.Objects.FindId(two)).InstanceXform * rebased)));

            Point3d placed = keep ? point : local;
            RhinoHost.PointsClose(local, member, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(first * placed, a, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(second * placed, b, ModelGrid.Model.Absolute);
        });
}
