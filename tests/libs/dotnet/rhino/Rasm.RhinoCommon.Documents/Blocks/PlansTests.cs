using System.Globalization;
using CsCheck;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Blocks;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlansTests {

    // --- [RECONCILE]

    [Fact]
    public Task EachDefinitionIsCreatedAfterEveryDefinitionItPlacesAndASecondReconcilePlansNothing()
        => s_nesting.SampleAsync(static async nesting => {
            using Point mark = new(Point3d.Origin);
            Seq<Seq<int>> placed = toSeq(Enumerable.Range(0, nesting.Count)).Map(at => toSeq(Enumerable.Range(0, at)).Filter(below => nesting.Edges[at, below]).Strict()).Strict();
            Seq<PlannedDefinition> plans = toSeq(nesting.Order)
                .Map(at => (PlannedDefinition)new PlannedDefinition.Embedded(Metadata(Named(at)), nesting.BasePoint, placed[at].Map(member => (PlannedMember)new PlannedMember.Instance(Named(member), nesting.Xform)).Add(new PlannedMember.Shape(mark))))
                .Strict();
            (string[] created, int again, (bool Valid, string Log) audit) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from first in Commits.Commit(doc, nameof(Plans.Reconcile), Plans.Reconcile(doc, plans), Some<Redraw>(new Redraw.Silent()))
                from second in Plans.Plan(doc, plans)
                select (first.Value.Created.Map(row => Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(row.Id)).Name).ToArray(), second.Count, RhinoHost.Audit(doc))));
            Assert.Equal(Enumerable.Range(0, nesting.Count).Select(Named).Order(StringComparer.Ordinal), created.Order(StringComparer.Ordinal));
            FrozenDictionary<string, int> positions = created.Index().ToFrozenDictionary(static row => row.Item, static row => row.Index, StringComparer.Ordinal);
            Assert.All(Enumerable.Range(0, nesting.Count), at =>
                Assert.All(placed[at], member => Assert.True(positions[Named(member)] < positions[Named(at)], $"{Named(at)} places {Named(member)}")));
            Assert.Equal(0, again);
            Assert.True(audit.Valid, audit.Log);
        });

    [Theory]
    [InlineData(1)]
    [InlineData(3)]
    public async Task RingOfDefinitionsBehindAnAcyclicTailFailsAsOneRepeatedRing(int count) {
        Seq<string> ring = toSeq(Enumerable.Range(0, count)).Map(static at => string.Create(CultureInfo.InvariantCulture, $"R{at}")).Strict();
        Seq<PlannedDefinition> plans = ring.Map((name, at) => (PlannedDefinition)new PlannedDefinition.Embedded(Metadata(name), Point3d.Origin, [new PlannedMember.Instance(ring[(at + 1) % count], Transform.Identity)]))
            .Add(new PlannedDefinition.Embedded(Metadata("T"), Point3d.Origin, [new PlannedMember.Instance(ring[0], Transform.Identity)]))
            .Add(new PlannedDefinition.Embedded(Metadata("U"), Point3d.Origin, [new PlannedMember.Instance("T", Transform.Identity)]))
            .Strict();
        Error error = (await RhinoHost.Headless(doc => Plans.Plan(doc, plans)).RequireFailureAsync()).Single<Error>();
        Fault<RhinoReason> fault = Assert.IsType<Fault<RhinoReason>>(Assert.Single(error.AsIterable().ToSeq()));
        Assert.Equal(RhinoReason.Repeated, fault.Reason);
        Assert.Equal(ring.Order(StringComparer.Ordinal), Assert.IsType<Seq<string>>(fault.Subject).Order(StringComparer.Ordinal));
    }

    [Fact]
    public async Task ChangedDefinitionIsUpdatedInPlace() {
        using Point first = new(new Point3d(1, 2, 3));
        using Point moved = new(new Point3d(4, 5, 6));
        (RowChanges changes, Guid before, Guid after, Seq<Point3d> locations) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from added in Commits.Commit(doc, nameof(Plans.Reconcile), Plans.Reconcile(doc, [new PlannedDefinition.Embedded(Metadata("D"), Point3d.Origin, [new PlannedMember.Shape(first)])]), Some<Redraw>(new Redraw.Silent()))
            let original = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.Find("D")).Id
            from changed in Commits.Commit(doc, nameof(Plans.Reconcile), Plans.Reconcile(doc, [new PlannedDefinition.Embedded(Metadata("D"), Point3d.Origin, [new PlannedMember.Shape(moved)])]), Some<Redraw>(new Redraw.Silent()))
            let definition = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.Find("D"))
            select (
                changed.Value,
                original,
                definition.Id,
                toSeq(definition.GetObjects()).Map(static held => ((Point)held.Geometry).Location).Strict())));
        Assert.Equal(new RowChanges { Changed = [new ComponentIdentity(before, ModelComponentType.InstanceDefinition)] }, changes);
        Assert.Equal((before, moved.Location), (after, Assert.Single(locations)));
    }

    // --- [PRUNE]

    [Fact]
    public async Task PurgedStaleDefinitionLeavesTheTable() {
        using Point mark = new(Point3d.Origin);
        Assert.True(await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from added in Commits.Commit(doc, nameof(Plans.Reconcile), Plans.Reconcile(doc, [new PlannedDefinition.Embedded(Metadata("Stale"), Point3d.Origin, [new PlannedMember.Shape(mark)])]), Some<Redraw>(new Redraw.Silent()))
            let id = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.Find("Stale")).Id
            from purged in Commits.Commit(doc, nameof(Plans.Reconcile), Plans.Reconcile(doc, [], Prune.Purge), Some<Redraw>(new Redraw.Silent()))
            select doc.InstanceDefinitions.Find(id, ignoreDeletedInstanceDefinitions: false) is null)));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task UndoRestoresReferencesAfterPruningRewrittenDefinitions(bool purge) {
        using Point original = new(new Point3d(2d, 3d, 5d));
        using Point replacement = new(new Point3d(7d, 11d, 13d));
        PlannedDefinition.Embedded child = new(Metadata("Child"), Point3d.Origin, [new PlannedMember.Shape(original)]);
        PlannedDefinition.Embedded parent = new(Metadata("Parent"), Point3d.Origin, [new PlannedMember.Instance(child.Metadata.Name, Transform.Identity)]);
        (bool kept, Guid childId, Guid restored, (bool Valid, string Log) audit) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from added in Commits.Commit(doc, nameof(Plans.Reconcile), Plans.Reconcile(doc, [parent, child]), Some<Redraw>(new Redraw.Silent()))
            let childId = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.Find(child.Metadata.Name)).Id
            let parentId = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.Find(parent.Metadata.Name)).Id
            from changed in Commits.Commit(doc, nameof(Plans.Reconcile), Plans.Reconcile(doc, [parent with { Members = [new PlannedMember.Shape(replacement)] }], purge ? Prune.Purge : Prune.Delete), Some<Redraw>(new Redraw.Silent()))
            let kept = doc.InstanceDefinitions.FindId(childId) is not null
            from undone in UndoRecords.Undo(doc)
            let restored = Assert.IsType<InstanceReferenceGeometry>(Assert.Single(Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(parentId)).GetObjects()).Geometry)
            select (kept, childId, restored.ParentIdefId, RhinoHost.Audit(doc))));

        Assert.Equal(purge, kept);
        Assert.Equal(childId, restored);
        Assert.True(audit.Valid, audit.Log);
    }

    // --- [GENERATORS]

    private static readonly Gen<(int Count, bool[,] Edges, int[] Order, Point3d BasePoint, Transform Xform)> s_nesting =
        from count in Gen.Int[1, 6]
        from edges in Gen.Bool.Array2D[count, count]
        from order in Gen.Shuffle(Enumerable.Range(0, count).ToArray())
        from basePoint in ModelGrid.Point
        from offset in ModelGrid.Offset
        from turn in ModelGrid.Turn
        select (count, edges, order, basePoint, Transform.Translation(offset) * Transform.Rotation(turn.Angle, turn.Axis, Point3d.Origin));

    // --- [INPUTS]

    private static string Named(int at) => string.Create(CultureInfo.InvariantCulture, $"B{at}");

    private static DefinitionMetadata Metadata(string name) => new(name);
}
