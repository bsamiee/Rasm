using System.Globalization;
using CsCheck;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Blocks;

public sealed class PlansTests {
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
                        .Select(child => (row.Name, doc.InstanceDefinitions.FindId(child.ParentIdefId).Name))).ToArray())));

            Assert.Equal(names.Order(StringComparer.Ordinal), installed.Order(StringComparer.Ordinal));
            Assert.All(names.Index(), row => Assert.Equal(
                names.Take(row.Index).Where((_, index) => nesting.Edges[row.Index, index]).Order(StringComparer.Ordinal),
                links.Where(link => link.Parent == row.Item).Select(static link => link.Child).Order(StringComparer.Ordinal)));
            Assert.All(links, link => Assert.True(Array.IndexOf(installed, link.Child) < Array.IndexOf(installed, link.Parent)));
        });

    [Theory]
    [InlineData(1)]
    [InlineData(3)]
    public async Task RingOfDefinitionsBehindAnAcyclicTailFailsAsOneRepeatedRing(int count) {
        Seq<string> ring = toSeq(Enumerable.Range(0, count)).Map(static at => string.Create(CultureInfo.InvariantCulture, $"R{at}")).Strict();
        Seq<PlannedDefinition> plans = ring.Map((name, at) => (PlannedDefinition)new PlannedDefinition.Embedded(new DefinitionMetadata(name), Point3d.Origin, [new PlannedMember.Instance(ring[(at + 1) % count], Transform.Identity)]))
            .Add(new PlannedDefinition.Embedded(new DefinitionMetadata("T"), Point3d.Origin, [new PlannedMember.Instance(ring[0], Transform.Identity)]))
            .Add(new PlannedDefinition.Embedded(new DefinitionMetadata("U"), Point3d.Origin, [new PlannedMember.Instance("T", Transform.Identity)]))
            .Strict();
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(RhinoHost.Headless(doc => Plans.Plan(doc, plans)), RhinoReason.Repeated);
        Assert.Equal(ring.Order(StringComparer.Ordinal), Assert.IsType<Seq<string>>(fault.Subject).Order(StringComparer.Ordinal));
    }

    [Fact]
    public Task ReapplyingRebasedMembersInAnotherOrderLeavesTheDefinitionTableUntouched()
        => ModelGrid.Point.Select(ModelGrid.Rigid).SampleAsync(static async (origin, placement) => {
            using Point mark = new(new Point3d(1, 2, 3));
            PlannedDefinition.Embedded child = new(new DefinitionMetadata("Datum"), origin, [new PlannedMember.Shape(mark)]);
            PlannedDefinition.Embedded parent = new(new DefinitionMetadata("Bay"), origin, [new PlannedMember.Instance(child.Metadata.Name, placement)]);
            await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from written in Plans.Reconcile(doc, [parent, child])
                let reference = Assert.IsType<InstanceReferenceGeometry>(Assert.Single(doc.InstanceDefinitions.Find(parent.Metadata.Name).GetObjects()).Geometry)
                let position = reference.Xform * Point3d.Origin
                from plan in Plans.Plan(doc, [child, parent])
                from observed in IO.lift(() => {
                    RhinoHost.PointsClose(placement * Point3d.Origin - (origin - Point3d.Origin), position, ModelGrid.Model.Absolute);
                    Assert.Empty(plan);
                })
                select unit));
        });

    [Fact]
    public async Task MissingNestedMembersAreReportedBeforeAnIndependentDefinitionCanBeInstalled() {
        using Point mark = new(Point3d.Origin);
        PlannedDefinition.Embedded independent = new(new DefinitionMetadata("Datum"), Point3d.Origin, [new PlannedMember.Shape(mark)]);
        PlannedDefinition.Embedded broken = new(new DefinitionMetadata("Facade"), Point3d.Origin, [
            new PlannedMember.Shape(mark), new PlannedMember.Instance("Unknown", Transform.Identity),
        ]);
        (Fin<RowChanges> result, int count) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from attempt in Plans.Reconcile(doc, [independent, broken]).Try().Run().As()
            select (attempt, doc.InstanceDefinitions.Count)));

        Fault<RhinoReason> missing = Expect.FailedReason(result, RhinoReason.Missing);
        Assert.Equal(Some(1), missing.Index);
        Assert.Equal(0, count);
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
    public async Task UndoRestoresReferencesAfterPruningRewrittenDefinitions(bool purge) {
        using Point original = new(new Point3d(2d, 3d, 5d));
        using Point replacement = new(new Point3d(7d, 11d, 13d));
        PlannedDefinition.Embedded child = new(new DefinitionMetadata("Child"), Point3d.Origin, [new PlannedMember.Shape(original)]);
        PlannedDefinition.Embedded parent = new(new DefinitionMetadata("Parent"), Point3d.Origin, [new PlannedMember.Instance(child.Metadata.Name, Transform.Identity)]);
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

    private static readonly Gen<(int Count, bool[,] Edges, int[] Order, Point3d BasePoint, Transform Xform)> s_nesting =
        from count in Gen.Int[2, 6]
        from edges in Gen.Bool.Array2D[count, count]
        from order in Gen.Shuffle(Enumerable.Range(0, count).ToArray())
        from basePoint in ModelGrid.Point
        from placement in ModelGrid.Rigid
        select (count, edges, order, basePoint, placement);
}
