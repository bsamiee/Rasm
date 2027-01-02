using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Blocks;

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
    public async Task PaintingAndClearingOneMemberFaceChangesTheDefinitionKey() {
        using Brep panel = Assert.IsType<Brep>(new BoundingBox(0, 0, 0, 1, 1, 1).ToBrep());
        using Material palette = new();
        using ObjectAttributes style = new() { MaterialSource = ObjectMaterialSource.MaterialFromObject };
        (int painted, int cleared, UInt128 before, UInt128 after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            int channel = palette.MaterialChannelIndexFromId(doc.Materials[doc.Materials.Add()].Id, bAddIdIfNotPresent: true);
            style.MaterialIndex = doc.Materials.Add(palette);
            InstanceDefinition Block(Guid id) => Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(id));
            int Channel(Guid id) => Assert.IsType<Brep>(Assert.Single(Block(id).GetObjects()).Geometry).Faces[0].MaterialChannelIndex;
            IO<Unit> Edit(Guid id, Action<BrepFace> change) => Definitions.EditMembers(doc, id, static _ => [], Some<Func<RhinoObject, Seq<Step<GeometryBase>>>>(_ =>
                [Step.Write<GeometryBase>(shape => IO.lift(() => change(Assert.IsType<Brep>(shape).Faces[0])))]));

            return from id in Definitions.Add(doc, new DefinitionMetadata("Panel"), Point3d.Origin, [new GeometryPair(panel, Some(style))])
                   from applied in Edit(id, face => face.MaterialChannelIndex = channel)
                   let painted = Channel(id)
                   from before in Block(id).Key(doc)
                   from removed in Edit(id, static face => face.ClearMaterialChannelIndex())
                   from after in Block(id).Key(doc)
                   select (painted, Channel(id), before, after);
        }));

        Assert.True(painted > 0);
        Assert.Equal(0, cleared);
        Assert.NotEqual(before, after);
    }

    [Fact]
    public async Task MembersAreKnownByTheirFirstIdThroughNewGeometryAMoveAnEditAndADefinitionOfTheirOwn() {
        Vector3d datum = new(1, 1, 1);
        using Point first = new(Point3d.Origin);
        using Point second = new(new Point3d(2, 3, 5));
        using Point added = new(new Point3d(7, 11, 13));
        (HashMap<Point3d, Guid> before, Guid[] unchanged, Guid[] present, HashMap<Point3d, Guid> after, bool parted, HashMap<Point3d, Guid> alone) =
            await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
                Guid[] Ids(Guid id) => [.. Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(id)).GetObjects().Select(static member => member.Id)];
                HashMap<Point3d, Guid> Known(InstanceDefinition panel)
                    => PlacedRecord.Names(panel).Map(names => toHashMap(panel.GetObjects().Select(member => (Assert.IsType<Point>(member.Geometry).Location, names[member.Id])))).ThrowIfFail();

                return from definition in Definitions.Add(doc, new DefinitionMetadata("Panel"), Point3d.Origin, [new GeometryPair(first, None), new GeometryPair(second, None)])
                       let before = Known(Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(definition)))
                       from idle in Definitions.EditMembers(doc, definition, static _ => [])
                       let unchanged = Ids(definition)
                       from reshaped in Definitions.ModifyGeometry(doc, definition, [new GeometryPair(added, None), new GeometryPair(second, None), new GeometryPair(first, None)])
                       from moved in Definitions.Move(doc, definition, new Plane(Point3d.Origin + datum, Vector3d.XAxis, Vector3d.YAxis))
                       from renamed in Definitions.EditMembers(doc, definition, static _ => [Step.Set(static (ObjectAttributes held) => held.Name, "Kept")])
                       let after = Known(Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(definition)))
                       from placed in Instances.Place(doc, definition, [Transform.Identity, Transform.Translation(20, 0, 0)])
                       from pieces in Instances.Placed([Assert.IsType<InstanceObject>(doc.Objects.FindId(placed[0]))])
                       from changed in Instances.Edit(doc, pieces.Take(1).Strict(), static _ => [Step.Set(static (ObjectAttributes held) => held.Name, "Alone")])
                       let own = Assert.IsType<InstanceObject>(doc.Objects.FindId(placed[0])).InstanceDefinition
                       select (before, unchanged, Ids(definition), after, own.Id != definition, Known(own));
            }));

        Assert.Equal(toHashSet(before.Values), toHashSet(unchanged));
        Assert.Empty(present.Intersect(unchanged));
        Assert.Equal((before[first.Location], before[second.Location]), (after[first.Location - datum], after[second.Location - datum]));
        Assert.DoesNotContain(after[added.Location - datum], unchanged);
        Assert.True(parted);
        Assert.All(Seq(first, second, added), member => Assert.Equal(after[member.Location - datum], alone[member.Location - datum]));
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
