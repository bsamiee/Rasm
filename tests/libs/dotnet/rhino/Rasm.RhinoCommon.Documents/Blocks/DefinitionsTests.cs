using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Blocks;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DefinitionsTests {

    // --- [INSERTION]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ChangingTheInsertionPlaneKeepsEveryPlacementOnlyWhenAskedAndNeverMovesWhatAnInstanceHolds(bool keep) {
        Point3d painted = new(2, 3, 5);
        DictionaryCodec<Point3d> marks = DictionaryCodec.Json<Point3d>("Mark", 1) with {
            Transformed = Some<Func<Point3d, Transform, Fin<Point3d>>>(static (point, move) => move * point),
        };
        Plane insertion = new(new Point3d(7, 11, 13), Vector3d.YAxis, -Vector3d.XAxis);
        Seq<Transform> places = [Transform.Translation(3, -7, 11), Transform.Scale(Plane.WorldXY, 2, 3, 1) * Transform.Rotation(Math.PI / 3, Vector3d.YAxis, Point3d.Origin)];
        using Point mark = new(new Point3d(17, 23, 31));
        (Point3d member, Seq<Transform> stands, Fin<Point3d> held) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from definition in Definitions.Add(doc, new DefinitionMetadata("Anchor"), Point3d.Origin, [new GeometryPair(mark, None)])
            from placed in Instances.Place(doc, definition, places)
            from saved in marks.Save(doc, new ObjectTarget.Ids(placed), painted)
            from moved in Definitions.Move(doc, definition, insertion, keep)
            from read in marks.Read(doc, new ObjectTarget.Ids([placed[0]]))
            select (Assert.IsType<Point>(Assert.Single(Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(definition)).GetObjects()).Geometry).Location,
                placed.Map(id => Assert.IsType<InstanceObject>(doc.Objects.FindId(id)).InstanceXform).Strict(), Assert.Single(read).Value)));

        Point3d local = new(12, -10, 18);
        RhinoHost.PointsClose(local, member, ModelGrid.Model.Absolute);
        Assert.All(places.Zip(stands), pair => RhinoHost.PointsClose(pair.First * (keep ? mark.Location : local), pair.Second * member, ModelGrid.Model.Absolute));
        RhinoHost.PointsClose(painted, held.ThrowIfFail(), ModelGrid.Model.Absolute);
    }

    // --- [MEMBERS]

    [Fact]
    public async Task MembersAreKnownByTheirFirstIdThroughNewGeometryAMoveAndAnEdit() {
        Vector3d datum = new(1, 1, 1);
        using Point first = new(Point3d.Origin);
        using Point second = new(new Point3d(2, 3, 5));
        using Point added = new(new Point3d(7, 11, 13));
        (HashMap<Point3d, Guid> before, Guid[] unchanged, Guid[] present, HashMap<Point3d, Guid> after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            Guid[] Ids(Guid id) => [.. Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(id)).GetObjects().Select(static member => member.Id)];
            HashMap<Point3d, Guid> Known(Guid id) {
                InstanceDefinition panel = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(id));
                return PlacedRecord.Names(panel).Map(names => toHashMap(panel.GetObjects().Select(member => (Assert.IsType<Point>(member.Geometry).Location, names[member.Id])))).ThrowIfFail();
            }

            return from definition in Definitions.Add(doc, new DefinitionMetadata("Panel"), Point3d.Origin, [new GeometryPair(first, None), new GeometryPair(second, None)])
                   let before = Known(definition)
                   from idle in Definitions.EditMembers(doc, definition, static _ => [])
                   let unchanged = Ids(definition)
                   from reshaped in Definitions.ModifyGeometry(doc, definition, [new GeometryPair(added, None), new GeometryPair(second, None), new GeometryPair(first, None)])
                   from moved in Definitions.MoveBasePoint(doc, definition, Point3d.Origin + datum)
                   from renamed in Definitions.EditMembers(doc, definition, static _ => [Step.Set(static (ObjectAttributes held) => held.Name, "Kept")])
                   select (before, unchanged, Ids(definition), Known(definition));
        }));

        Assert.Equal(toHashSet(before.Values), toHashSet(unchanged));
        Assert.Empty(present.Intersect(unchanged));
        Assert.Equal((before[first.Location], before[second.Location]), (after[first.Location - datum], after[second.Location - datum]));
        Assert.DoesNotContain(after[added.Location - datum], unchanged);
    }

    [Fact]
    public async Task ARefusedEditInsideAnotherCommitGivesTheBlockItsMembersTheirFirstIdsAndItsNameBack() {
        using Point original = new(new Point3d(2, 3, 5));
        using Point replacement = new(new Point3d(7, 11, 13));
        (Guid first, Guid known, string name, Point3d member) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from definition in Definitions.Add(doc, new DefinitionMetadata("Anchor"), Point3d.Origin, [new GeometryPair(original, None)])
            let first = Assert.Single(Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(definition)).GetObjects()).Id
            from outer in Commits.Commit(doc, "Outer", Commits.Write(doc,
                Definitions.ModifyGeometry(doc, definition, [new GeometryPair(replacement, None)])
                    >> Definitions.ModifyMetadata(doc, definition, new DefinitionMetadata("Bolt"))
                    >> IO.fail<Unit>(Errors.Closed)).Try().Run().As())
            let kept = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(definition))
            from names in IO.lift(() => PlacedRecord.Names(kept))
            let part = Assert.Single(kept.GetObjects())
            select (first, names[part.Id], kept.Name, Assert.IsType<Point>(part.Geometry).Location)));

        Assert.Equal((first, "Anchor", original.Location), (known, name, member));
    }

    // --- [REMOVALS]

    [Fact]
    public async Task ABlockPlacedInTheModelOrDrawnAsTheArrowOfOneLeaderIsTakenAndKept() {
        using Point point = new(Point3d.Origin);
        (Seq<Fin<Unit>> attempts, Seq<bool> kept) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from anchor in Definitions.Add(doc, new DefinitionMetadata("Anchor"), Point3d.Origin, [new GeometryPair(point, None)])
             from arrow in Definitions.Add(doc, new DefinitionMetadata("Arrow"), Point3d.Origin, [new GeometryPair(point, None)])
             from placed in Instances.Place(doc, anchor, [Transform.Identity])
             from leader in use(() => Leader.Create("Note", Plane.WorldXY, doc.DimStyles.Current, [Point3d.Origin, new Point3d(5, 5, 0), new Point3d(9, 5, 0)]))
             from pointed in IO.lift(() => (leader.LeaderArrowType, leader.LeaderArrowBlockId) = (DimensionStyle.ArrowType.UserBlock, arrow))
             from drawn in Calls.Accepted(() => doc.Objects.AddLeader(leader) != Guid.Empty)
             let blocks = Seq(anchor, arrow)
             from attempts in blocks.Bind(static id => Seq(Prune.Delete, Prune.Purge).Map(prune => (Id: id, Prune: prune))).MapM(row => Definitions.Remove(doc, row.Id, row.Prune).Try().Run().As())
             select (attempts, blocks.Map(id => doc.InstanceDefinitions.Find(id, ignoreDeletedInstanceDefinitions: true) is not null).Strict())).Bracket()));

        Assert.All(attempts, static attempt => Expect.FailedReason(attempt, RhinoReason.Taken));
        Assert.All(kept, Assert.True);
    }
}
