using System.Collections.Generic;
using System.Globalization;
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

public sealed class PlansTests {
    private static readonly Gen<(int Count, bool[,] Edges, int[] Order, Point3d BasePoint, Transform Xform)> s_nesting =
        from count in Gen.Int[2, 6]
        from edges in Gen.Bool.Array2D[count, count]
        from order in Gen.Shuffle(Enumerable.Range(0, count).ToArray())
        from basePoint in ModelGrid.Point
        from placement in ModelGrid.Rigid
        select (count, edges, order, basePoint, placement);

    // --- [DEPENDENCIES]

    [Fact]
    public Task ShuffledDefinitionsInstallEveryNestedReferenceAfterItsDependency()
        => s_nesting.SampleAsync(static async nesting => {
            using Point mark = new(Point3d.Origin);
            string[] names = [.. Enumerable.Range(0, nesting.Count).Select(static at => string.Create(CultureInfo.InvariantCulture, $"B{at}"))];
            Seq<PlannedDefinition> plans = toSeq(nesting.Order).Map(at => (PlannedDefinition)new PlannedDefinition.Embedded(
                new DefinitionMetadata(names[at]), nesting.BasePoint, [
                    .. Enumerable.Range(0, at).Where(member => nesting.Edges[at, member]).Select(member => new PlannedMember.Instance(names[member], nesting.Xform)),
                    new PlannedMember.Shape(mark),
                ])).Strict();

            (string[] installed, (string Parent, string Child)[] links) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from written in Plans.Reconcile(doc, plans)
                let rows = doc.InstanceDefinitions.Where(static row => !row.IsDeleted).OrderBy(static row => row.Index).ToArray()
                select (rows.Select(static row => row.Name).ToArray(),
                    rows.SelectMany(row => row.GetObjects().Select(static member => member.Geometry).OfType<InstanceReferenceGeometry>()
                        .Select(child => (row.Name, Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(child.ParentIdefId)).Name))).ToArray())));

            Assert.Equal(names.Order(StringComparer.Ordinal), installed.Order(StringComparer.Ordinal));
            Assert.All(names.Index(), row => Assert.Equal(
                names.Take(row.Index).Where((_, index) => nesting.Edges[row.Index, index]).Order(StringComparer.Ordinal),
                links.Where(link => string.Equals(link.Parent, row.Item, StringComparison.Ordinal)).Select(static link => link.Child).Order(StringComparer.Ordinal)));
            Assert.All(links, link => Assert.True(System.Array.IndexOf(installed, link.Child) < System.Array.IndexOf(installed, link.Parent)));
        });

    [Fact]
    public Task ADefinitionCycleReportsItsMembersWithoutTheAcyclicDependents()
        => Gen.Int[1, 8].SampleAsync(static async count => {
            string[] names = [.. Enumerable.Range(0, count).Select(static at => string.Create(CultureInfo.InvariantCulture, $"Ring {at}"))];
            Seq<PlannedDefinition> ring = toSeq(names).Map((name, at) => (PlannedDefinition)new PlannedDefinition.Embedded(
                new DefinitionMetadata(name), Point3d.Origin, [new PlannedMember.Instance(names[(at + 1) % count], Transform.Identity)]));
            PlannedDefinition.Embedded dependent = new(new DefinitionMetadata("Canopy"), Point3d.Origin, [new PlannedMember.Instance(names[0], Transform.Identity)]);
            Fault<RhinoReason> fault = await Expect.FailReasonAsync(RhinoHost.Headless(doc => Plans.Plan(doc, ring.Add(dependent))), RhinoReason.Repeated);

            Assert.Equal(names.Order(StringComparer.Ordinal), Assert.IsType<Seq<string>>(fault.Subject).Order(StringComparer.Ordinal));
        });

    public static TheoryData<string, Transform, RhinoReason, object> InvalidPlacements
        => new() {
            { "Unknown", Transform.Identity, RhinoReason.Missing, "Unknown" },
            { "Datum", Transform.Unset, RhinoReason.Invalid, Transform.Unset },
        };

    [Theory]
    [MemberData(nameof(InvalidPlacements), DisableDiscoveryEnumeration = true)]
    public async Task AnInvalidNestedPlacementPreventsIndependentDefinitionWrites(string child, Transform xform, RhinoReason reason, object subject) {
        using Point mark = new(Point3d.Origin);
        PlannedDefinition.Embedded independent = new(new DefinitionMetadata("Datum"), Point3d.Origin, [new PlannedMember.Shape(mark)]);
        PlannedDefinition.Embedded broken = new(new DefinitionMetadata("Facade"), Point3d.Origin, [
            new PlannedMember.Shape(mark), new PlannedMember.Shape(mark), new PlannedMember.Instance(child, xform),
        ]);
        (Fin<RowChanges> result, int count) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from attempt in Plans.Reconcile(doc, [independent, broken]).Try().Run().As()
            select (attempt, doc.InstanceDefinitions.Count)));

        Fault<RhinoReason> fault = Expect.FailedReason(result, reason);
        Assert.Equal((Some(2), subject), (fault.Index, fault.Subject));
        Assert.Equal(0, count);
    }

    // --- [RECONCILIATION]

    [Fact]
    public async Task ARefusedParentAttributeLeavesNoOrphanedChildDefinition() {
        using Point point = new(Point3d.Origin);
        PlannedDefinition.Embedded child = new(new DefinitionMetadata("Bracket"), Point3d.Origin, [new PlannedMember.Shape(point)]);
        PlannedMember.Instance link = new(child.Metadata.Name, Transform.Identity) {
            Attributes = [AttributeSteps.Decals(new DecalEdit.Remove(1u))],
        };
        PlannedDefinition.Embedded parent = new(new DefinitionMetadata("Shelf"), Point3d.Origin, [link]);
        (Fin<RowChanges> outcome, string[] names) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from written in Plans.Reconcile(doc, [parent, child]).Try().Run().As()
            select (written, doc.InstanceDefinitions.Where(static row => !row.IsDeleted).Select(static row => row.Name).ToArray())));

        Assert.Equal(1u, Assert.IsType<uint>(Expect.FailedReason(outcome, RhinoReason.Missing).Subject));
        Assert.Empty(names);
    }

    [Fact]
    public async Task UpdatingAMemberKeepsItsExistingPlacementAndDefinitionIdentity() {
        using Point first = new(Point3d.Origin);
        using Point moved = new(new Point3d(2, 3, 5));
        Transform placement = Transform.Translation(7, 11, 13);
        (Guid original, Guid retained, Point3d world) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from index in IO.lift(() => doc.InstanceDefinitions.Add("Datum", "", Point3d.Origin, [first]))
            let prior = doc.InstanceDefinitions[index].Id
            let placed = doc.Objects.AddInstanceObject(index, placement)
            from updated in Plans.Reconcile(doc, [new PlannedDefinition.Embedded(new DefinitionMetadata("Datum"), Point3d.Origin, [new PlannedMember.Shape(moved)])])
            let instance = Assert.IsType<InstanceObject>(doc.Objects.FindId(placed))
            let member = Assert.Single(instance.InstanceDefinition.GetObjects())
            select (prior, instance.InstanceDefinition.Id, instance.InstanceXform * Assert.IsType<Point>(member.Geometry).Location)));

        Assert.Equal(original, retained);
        Assert.Equal(placement * moved.Location, world);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task UndoRestoresNestedReferencesAfterPruningRewrittenDefinitions(bool purge) {
        using Point original = new(new Point3d(2d, 3d, 5d));
        using Point replacement = new(new Point3d(7d, 11d, 13d));
        DefinitionMetadata parent = new("Parent");
        PlannedDefinition.Embedded revised = new(parent, Point3d.Origin, [new PlannedMember.Shape(replacement)]);
        (bool kept, Guid childId, Guid restored) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from child in IO.lift(() => doc.InstanceDefinitions.Add("Child", "", Point3d.Origin, [original]))
            let childId = doc.InstanceDefinitions[child].Id
            from nested in use(() => new InstanceReferenceGeometry(childId, Transform.Identity))
            let index = doc.InstanceDefinitions.Add(parent.Name, "", Point3d.Origin, [nested])
            let parentId = doc.InstanceDefinitions[index].Id
            from changed in Commits.Record(doc, "Replace nested member", Plans.Reconcile(doc, [revised], purge ? Prune.Purge : Prune.Delete), new Redraw.Silent())
            let kept = doc.InstanceDefinitions.Find(childId, ignoreDeletedInstanceDefinitions: true) is not null
            from undone in IO.lift(() => Assert.True(doc.Undo()))
            let restored = Assert.IsType<InstanceReferenceGeometry>(
                Assert.Single(Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(parentId)).GetObjects()).Geometry)
            select (kept, childId, restored.ParentIdefId)));

        Assert.Equal(purge, kept);
        Assert.Equal(childId, restored);
    }

    [Fact]
    public async Task APlanSeesAChangedRecordAndLeavesABlockAloneForRecordsOthersKeepThere() {
        using Point mark = new(new Point3d(2, 3, 5));
        DictionaryCodec<int> count = DictionaryCodec.Json<int>("Count", 1);
        DictionaryCodec<int> foreign = DictionaryCodec.Json<int>("Survey", 1);
        PlannedDefinition Planned(int value) => new PlannedDefinition.Embedded(new DefinitionMetadata("Panel"), new Point3d(1, 1, 1),
            [new PlannedMember.Shape(mark) { Attributes = [count.Save<ObjectAttributes>(value)] }]);
        (int settled, int changed, int held, int others) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from made in Plans.Reconcile(doc, [Planned(17)])
            let definition = Assert.Single(made.Created).Id
            from kept in Definitions.EditMembers(doc, definition, _ => [foreign.Save<ObjectAttributes>(5)])
            from settled in Plans.Plan(doc, [Planned(17)])
            from changed in Plans.Plan(doc, [Planned(18)])
            from written in Plans.Reconcile(doc, [Planned(18)])
            let member = Assert.Single(Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(definition)).GetObjects())
            select (settled.Count, changed.Count, Assert.Single(count.Read(member).ThrowIfFail().ToSeq()), Assert.Single(foreign.Read(member).ThrowIfFail().ToSeq()))));

        Assert.Equal((0, 1, 18, 5), (settled, changed, held, others));
    }

    [Fact]
    public async Task MembersAPlanRewritesKeepTheirFirstIdsAndWhatWasStoredOnEach() {
        using LineCurve twin = new(Point3d.Origin, new Point3d(1, 0, 0));
        using LineCurve single = new(new Point3d(5, 0, 0), new Point3d(6, 0, 0));
        using LineCurve reshaped = new(new Point3d(5, 0, 0), new Point3d(6, 1, 0));
        DictionaryCodec<int> survey = DictionaryCodec.Json<int>("Survey", 1);
        PlannedDefinition Planned(string name, LineCurve last) => new PlannedDefinition.Embedded(new DefinitionMetadata("Panel"), new Point3d(1, 1, 1),
            Seq(twin, twin, last).Map(shape => (PlannedMember)new PlannedMember.Shape(shape) {
                Attributes = [Step.Set<ObjectAttributes, string>(static held => held.Name, static (held, value) => held.Name = value, name)],
            }).Strict());
        (Guid[] original, (Guid, Option<int>)[] renamed, (Guid, Option<int>)[] changed, int settled) = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            InstanceDefinition Panel(Guid id) => Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(id));
            (Guid, Option<int>)[] Stored(Guid id) {
                InstanceDefinition panel = Panel(id);
                IReadOnlyDictionary<Guid, Guid> names = PlacedRecord.Names(panel).ThrowIfFail();
                return [.. panel.GetObjects().Select(member => (names[member.Id], survey.Read(member).ThrowIfFail()))];
            }

            return from made in Plans.Reconcile(doc, [Planned("Oak", single)])
                   let definition = Assert.Single(made.Created).Id
                   let original = Panel(definition).GetObjects().Select(static member => member.Id).ToArray()
                   from surveyed in Definitions.EditMembers(doc, definition, member => [survey.Save<ObjectAttributes>(System.Array.IndexOf(original, member.Id))])
                   from everyName in Plans.Reconcile(doc, [Planned("Ash", single)])
                   let renamed = Stored(definition)
                   from oneShape in Plans.Reconcile(doc, [Planned("Ash", reshaped)])
                   let changed = Stored(definition)
                   from settled in Plans.Plan(doc, [Planned("Ash", reshaped)])
                   select (original, renamed, changed, settled.Count);
        }));

        (Guid, Option<int>)[] expected = [.. original.Select(static (id, index) => (id, Some(index)))];
        Assert.Equal(expected.ToHashSet(), renamed.ToHashSet());
        Assert.Equal(expected.ToHashSet(), changed.ToHashSet());
        Assert.Equal(0, settled);
    }
}
