using CsCheck;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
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

    [Fact]
    public async Task MovingTheInsertionPlaneLeavesWhatAnInstanceHoldsWhereItWas() {
        Point3d painted = new(2, 3, 5);
        DictionaryCodec<Point3d> marks = DictionaryCodec.Json<Point3d>("Mark", 1) with {
            Transformed = Some<Func<Point3d, Transform, Fin<Point3d>>>(static (point, move) => move * point),
        };
        Fin<Point3d> held = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from point in use(static () => new Point(Point3d.Origin))
             from definition in Definitions.Add(doc, new DefinitionMetadata("Anchor"), Point3d.Origin, [new GeometryPair(point, None)])
             from placed in Instances.Place(doc, definition, [Transform.Translation(7, 11, 13)])
             let instance = new ObjectTarget.Ids(placed)
             from saved in marks.Save(doc, instance, painted)
             from moved in Definitions.MoveBasePoint(doc, definition, new Point3d(1, 1, 1))
             from read in marks.Read(doc, instance)
             select Assert.Single(read).Value).Bracket()));

        Assert.Equal(painted, held.ThrowIfFail());
    }

    [Fact]
    public async Task MembersAreKnownByTheirFirstIdThroughAnEditAMoveAndARefusedEdit() {
        using Point first = new(Point3d.Origin);
        using Point second = new(new Point3d(2, 3, 5));
        (Guid[] original, Guid[] unchanged, Guid[] present, Guid[] known) = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            IO<Unit> Renamed(Guid id, string name) => Definitions.EditMembers(doc, id, _ => [
                Step.Set<ObjectAttributes, string>(static held => held.Name, static (held, next) => held.Name = next, name),
            ]);
            Guid[] Ids(Guid id) => [.. Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(id)).GetObjects().Select(static member => member.Id)];
            return from definition in Definitions.Add(doc, new DefinitionMetadata("Panel"), Point3d.Origin, [new GeometryPair(first, None), new GeometryPair(second, None)])
                   let original = Ids(definition)
                   from idle in Definitions.EditMembers(doc, definition, static _ => [])
                   let unchanged = Ids(definition)
                   from refused in Commits.Commit(doc, "Outer", Commits.Write(doc, Renamed(definition, "Refused") >> IO.fail<Unit>(Errors.Closed)).Try().Run().As())
                   from moved in Definitions.MoveBasePoint(doc, definition, new Point3d(1, 1, 1))
                   from renamed in Renamed(definition, "Kept")
                   let present = Ids(definition)
                   from names in IO.lift(() => PlacedRecord.Names(Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(definition))))
                   select (original, unchanged, present, present.Select(id => names[id]).ToArray());
        }));

        Assert.Equal(original, unchanged);
        Assert.Empty(present.Intersect(original));
        Assert.Equal(original, known);
    }

    [Fact]
    public async Task GeometryGivenAnewIsKnownByTheIdOfTheMemberItMatches() {
        using Point first = new(Point3d.Origin);
        using Point second = new(new Point3d(2, 3, 5));
        using Point added = new(new Point3d(7, 11, 13));
        (HashMap<Point3d, Guid> before, HashMap<Point3d, Guid> after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            HashMap<Point3d, Guid> Known(Guid id) {
                InstanceDefinition panel = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(id));
                return PlacedRecord.Names(panel).Map(names => toHashMap(panel.GetObjects().Select(member => (Assert.IsType<Point>(member.Geometry).Location, names[member.Id])))).ThrowIfFail();
            }

            return from definition in Definitions.Add(doc, new DefinitionMetadata("Panel"), Point3d.Origin, [new GeometryPair(first, None), new GeometryPair(second, None)])
                   let before = Known(definition)
                   from written in Definitions.ModifyGeometry(doc, definition, [new GeometryPair(added, None), new GeometryPair(second, None), new GeometryPair(first, None)])
                   select (before, Known(definition));
        }));

        Assert.Equal((before[first.Location], before[second.Location]), (after[first.Location], after[second.Location]));
        Assert.DoesNotContain(after[added.Location], before.Values);
    }

    // --- [REFUSALS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ABlockPlacedInTheModelAloneIsTakenAndKept(bool purge) {
        using Point point = new(Point3d.Origin);
        (Fin<Unit> removed, int placed) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from definition in Definitions.Add(doc, new DefinitionMetadata("Anchor"), Point3d.Origin, [new GeometryPair(point, None)])
            from instances in Instances.Place(doc, definition, [Transform.Identity])
            from attempt in Definitions.Remove(doc, definition, purge ? Prune.Purge : Prune.Delete).Try().Run().As()
            select (attempt, Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(definition)).GetReferences(0).Length)));

        Expect.FailedReason(removed, RhinoReason.Taken);
        Assert.Equal(1, placed);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ABlockOneLeaderDrawsAsItsOwnArrowIsTakenAndKept(bool purge) {
        using Point point = new(Point3d.Origin);
        (Fin<Unit> removed, bool kept) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from definition in Definitions.Add(doc, new DefinitionMetadata("Arrow"), Point3d.Origin, [new GeometryPair(point, None)])
             from leader in use(() => Leader.Create("Note", Plane.WorldXY, doc.DimStyles.Current, [Point3d.Origin, new Point3d(5, 5, 0), new Point3d(9, 5, 0)]))
             from pointed in IO.lift(() => (leader.LeaderArrowType, leader.LeaderArrowBlockId) = (DimensionStyle.ArrowType.UserBlock, definition))
             from drawn in Calls.Accepted(() => doc.Objects.AddLeader(leader) != Guid.Empty)
             from attempt in Definitions.Remove(doc, definition, purge ? Prune.Purge : Prune.Delete).Try().Run().As()
             select (attempt, doc.InstanceDefinitions.Find(definition, ignoreDeletedInstanceDefinitions: true) is not null)).Bracket()));

        Expect.FailedReason(removed, RhinoReason.Taken);
        Assert.True(kept);
    }

    [Fact]
    public async Task ARefusedEditInsideAnotherCommitGivesTheBlockItsMembersAndNameBack() {
        using Point original = new(new Point3d(2, 3, 5));
        using Point replacement = new(new Point3d(7, 11, 13));
        (string name, Point3d member) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from definition in Definitions.Add(doc, new DefinitionMetadata("Anchor"), Point3d.Origin, [new GeometryPair(original, None)])
            from outer in Commits.Commit(doc, "Outer", Commits.Write(doc,
                Definitions.ModifyGeometry(doc, definition, [new GeometryPair(replacement, None)])
                    >> Definitions.ModifyMetadata(doc, definition, new DefinitionMetadata("Bolt"))
                    >> IO.fail<Unit>(Errors.Closed)).Try().Run().As())
            let kept = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(definition))
            select (kept.Name, Assert.IsType<Point>(Assert.Single(kept.GetObjects()).Geometry).Location)));

        Assert.Equal(("Anchor", original.Location), (name, member));
    }
}
