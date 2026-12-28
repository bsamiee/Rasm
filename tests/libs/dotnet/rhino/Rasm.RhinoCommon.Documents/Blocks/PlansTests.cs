using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Blocks;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlansTests {
    private static PlannedDefinition Block(string name, params Seq<PlannedMember> members)
        => new PlannedDefinition.Embedded(new DefinitionMetadata(name), Point3d.Origin, members);

    private static PlannedMember Holding(string name) => new PlannedMember.Instance(name, Transform.Identity);

    // --- [DEPENDENCIES]

    [Fact]
    public async Task ABlockListedBeforeThoseInsideItIsInstalledAroundThem() {
        using Point mark = new(Point3d.Origin);
        PlannedMember shape = new PlannedMember.Shape(mark);
        HashSet<(string, string)> links = await RhinoHost.RunAsync(RhinoHost.Headless(doc => Plans.Reconcile(doc, [
            Block("Bay", Holding("Door"), Holding("Window")), Block("Window", Holding("Pane")), Block("Door", Holding("Pane"), shape), Block("Pane", shape),
        ]).Map(_ => toHashSet(doc.InstanceDefinitions.SelectMany(row => row.GetObjects().Select(static member => member.Geometry).OfType<InstanceReferenceGeometry>()
            .Select(child => (row.Name, Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(child.ParentIdefId)).Name)))))));

        Assert.Equal(toHashSet(Seq(("Bay", "Door"), ("Bay", "Window"), ("Window", "Pane"), ("Door", "Pane"))), links);
    }

    [Fact]
    public async Task ACycleIsRefusedNamingItsMembersAndNotTheBlockAroundThem() {
        Fault<RhinoReason> ring = await Expect.FailReasonAsync(RhinoHost.Headless(static doc =>
            Plans.Plan(doc, [Block("Canopy", Holding("Ring")), Block("Ring", Holding("Rib")), Block("Rib", Holding("Ring"))])), RhinoReason.Repeated);
        Fault<RhinoReason> knot = await Expect.FailReasonAsync(RhinoHost.Headless(static doc => Plans.Plan(doc, [Block("Knot", Holding("Knot"))])), RhinoReason.Repeated);

        Assert.Equal(["Rib", "Ring"], Assert.IsType<Seq<string>>(ring.Subject).Order(StringComparer.Ordinal), StringComparer.Ordinal);
        Assert.Equal("Knot", Assert.Single(Assert.IsType<Seq<string>>(knot.Subject)));
    }

    [Fact]
    public async Task AnInvalidNestedPlacementIsRefusedBeforeAnyBlockIsWritten() {
        using Point mark = new(Point3d.Origin);
        PlannedMember shape = new PlannedMember.Shape(mark);
        (Fin<RowChanges> unknown, Fin<RowChanges> unset, int count) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from unknown in Plans.Reconcile(doc, [Block("Datum", shape), Block("Facade", shape, shape, Holding("Unknown"))]).Try().Run().As()
            from unset in Plans.Reconcile(doc, [Block("Datum", shape), Block("Facade", shape, shape, new PlannedMember.Instance("Datum", Transform.Unset))]).Try().Run().As()
            select (unknown, unset, doc.InstanceDefinitions.Count)));

        Assert.Equal(Some(2), Expect.FailedReason(unknown, RhinoReason.Missing).Index);
        Assert.Equal(Some(2), Expect.FailedReason(unset, RhinoReason.Invalid).Index);
        Assert.Equal(0, count);
    }

    // --- [RECONCILIATION]

    [Fact]
    public async Task ARefusedParentAttributeLeavesNoOrphanedChildDefinition() {
        using Point point = new(Point3d.Origin);
        PlannedMember link = new PlannedMember.Instance("Bracket", Transform.Identity) { Attributes = [AttributeSteps.Decals(new DecalEdit.Remove(1u))] };
        (Fin<RowChanges> outcome, string[] names) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from written in Plans.Reconcile(doc, [Block("Shelf", link), Block("Bracket", new PlannedMember.Shape(point))]).Try().Run().As()
            select (written, doc.InstanceDefinitions.Where(static row => !row.IsDeleted).Select(static row => row.Name).ToArray())));

        Assert.Equal(1u, Assert.IsType<uint>(Expect.FailedReason(outcome, RhinoReason.Missing).Subject));
        Assert.Empty(names);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task UndoBringsANestedBlockBackAndAPurgeSparesWhatThatUndoNeeds(bool purge) {
        using Point original = new(new Point3d(2d, 3d, 5d));
        using Point replacement = new(new Point3d(7d, 11d, 13d));
        (Guid child, bool spared, Guid restored) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from made in Plans.Reconcile(doc, [Block("Parent", Holding("Child")), Block("Child", new PlannedMember.Shape(original))])
            let child = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.Find("Child")).Id
            from changed in Plans.Reconcile(doc, [Block("Parent", new PlannedMember.Shape(replacement))], purge ? Prune.Purge : Prune.Delete)
            let spared = doc.InstanceDefinitions.Find(child, ignoreDeletedInstanceDefinitions: true) is not null
            from undone in IO.lift(() => Assert.True(doc.Undo()))
            let parent = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.Find("Parent"))
            select (child, spared, Assert.IsType<InstanceReferenceGeometry>(Assert.Single(parent.GetObjects()).Geometry).ParentIdefId)));

        Assert.Equal((purge, child), (spared, restored));
    }

    [Fact]
    public async Task APlanSeesItsOwnChangedRecordAndEveryMemberKeepsItsFirstIdAndWhatOthersStoredOnIt() {
        using LineCurve twin = new(Point3d.Origin, new Point3d(1, 0, 0));
        using LineCurve single = new(new Point3d(5, 0, 0), new Point3d(6, 0, 0));
        using LineCurve reshaped = new(new Point3d(5, 0, 0), new Point3d(6, 1, 0));
        DictionaryCodec<int> course = DictionaryCodec.Json<int>("Course", 1);
        DictionaryCodec<int> survey = DictionaryCodec.Json<int>("Survey", 1);
        Seq<PlannedDefinition> Panel(int value, LineCurve last) => [new PlannedDefinition.Embedded(new DefinitionMetadata("Panel"), new Point3d(1, 1, 1),
            Seq(twin, twin, last).Map(shape => (PlannedMember)new PlannedMember.Shape(shape) { Attributes = [course.Save<ObjectAttributes>(value)] }).Strict())];

        await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            RhinoObject[] Members(Guid id) => Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(id)).GetObjects();
            HashSet<(Guid First, Option<int> Survey, Option<int> Course)> Stored(Guid id)
                => PlacedRecord.Names(Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(id)))
                    .Map(names => toHashSet(Members(id).Select(member => (names[member.Id], survey.Read(member).ThrowIfFail(), course.Read(member).ThrowIfFail())))).ThrowIfFail();

            return from made in Plans.Reconcile(doc, Panel(17, single))
                   let panel = Assert.Single(made.Created).Id
                   let original = Members(panel).Select(static member => member.Id).ToArray()
                   from surveyed in Definitions.EditMembers(doc, panel, member => [survey.Save<ObjectAttributes>(System.Array.IndexOf(original, member.Id))])
                   from untouched in Plans.Plan(doc, Panel(17, single))
                   from changed in Plans.Reconcile(doc, Panel(18, single))
                   let recorded = Stored(panel)
                   from oneShape in Plans.Reconcile(doc, Panel(18, reshaped))
                   let redrawn = Stored(panel)
                   from settled in Plans.Plan(doc, Panel(18, reshaped))
                   from observed in IO.lift(() => {
                       HashSet<(Guid First, Option<int> Survey, Option<int> Course)> expected = toHashSet(original.Select(static (id, index) => (id, Some(index), Some(18))));
                       Assert.Empty(untouched);
                       Assert.Equal(panel, Assert.Single(changed.Changed).Id);
                       Assert.Equal(expected, recorded);
                       Assert.Equal(expected, redrawn);
                       Assert.Empty(settled);
                   })
                   select unit;
        }));
    }
}
