using System.Globalization;
using CsCheck;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Blocks;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlannedDefinitionTests {
    private static readonly Gen<(int Count, bool[,] Edges, int[] Order, Point3d BasePoint, Transform Xform)> s_nesting =
        from count in Gen.Int[2, 6]
        from edges in Gen.Bool.Array2D[count, count]
        from order in Gen.Shuffle(Enumerable.Range(0, count).ToArray())
        from basePoint in ModelGrid.Point
        from placement in ModelGrid.Rigid
        select (count, edges, order, basePoint, placement);

    private static PlannedDefinition.Embedded Block(string name, params Seq<PlannedMember> members)
        => new(new DefinitionMetadata(name), Point3d.Origin, members);

    private static PlannedMember.Instance Holding(string name) => new(name, Transform.Identity);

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
                from written in Definitions.Reconcile(doc, plans)
                let rows = doc.InstanceDefinitions.Where(static row => !row.IsDeleted).OrderBy(static row => row.Index).ToArray()
                select (rows.Select(static row => row.Name).ToArray(),
                    rows.SelectMany(row => row.GetObjects().Select(static member => member.Geometry).OfType<InstanceReferenceGeometry>()
                        .Select(child => (row.Name, Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(child.ParentIdefId)).Name))).ToArray())));

            Assert.Equal(names, installed.Order(StringComparer.Ordinal), StringComparer.Ordinal);
            Assert.All(names.Index(), row => Assert.Equal(
                names.Take(row.Index).Where((_, index) => nesting.Edges[row.Index, index]),
                links.Where(link => string.Equals(link.Parent, row.Item, StringComparison.Ordinal)).Select(static link => link.Child).Order(StringComparer.Ordinal), StringComparer.Ordinal));
            Assert.All(links, link => Assert.True(System.Array.IndexOf(installed, link.Child) < System.Array.IndexOf(installed, link.Parent)));
        });

    [Fact]
    public async Task ADefinitionCycleReportsItsMembersWithoutTheAcyclicDependents() {
        Fault<RhinoReason> ring = await Expect.FailReasonAsync(RhinoHost.Headless(static doc =>
            Definitions.Plan(doc, [Block("Canopy", Holding("Ring")), Block("Ring", Holding("Rib")), Block("Rib", Holding("Ring"))])), RhinoReason.Repeated);
        Fault<RhinoReason> knot = await Expect.FailReasonAsync(RhinoHost.Headless(static doc => Definitions.Plan(doc, [Block("Knot", Holding("Knot"))])), RhinoReason.Repeated);

        Assert.Equal(["Rib", "Ring"], Assert.IsType<Seq<string>>(ring.Subject).Order(StringComparer.Ordinal), StringComparer.Ordinal);
        Assert.Equal("Knot", Assert.Single(Assert.IsType<Seq<string>>(knot.Subject)));
    }

    [Fact]
    public async Task AnInvalidNestedPlacementPreventsIndependentDefinitionWrites() {
        using Point mark = new(Point3d.Origin);
        PlannedMember shape = new PlannedMember.Shape(mark);
        (Fin<RowChanges> unknown, Fin<RowChanges> unset, int count) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from unknown in Definitions.Reconcile(doc, [Block("Datum", shape), Block("Facade", shape, shape, Holding("Unknown"))]).Try().Run().As()
            from unset in Definitions.Reconcile(doc, [Block("Datum", shape), Block("Facade", shape, shape, new PlannedMember.Instance("Datum", Transform.Unset))]).Try().Run().As()
            select (unknown, unset, doc.InstanceDefinitions.Count)));

        Fault<RhinoReason> missing = Expect.FailedReason(unknown, RhinoReason.Missing);
        Fault<RhinoReason> invalid = Expect.FailedReason(unset, RhinoReason.Invalid);
        Assert.Equal((Some(2), "Unknown"), (missing.Index, Assert.IsType<string>(missing.Subject)));
        Assert.Equal((Some(2), Transform.Unset), (invalid.Index, Assert.IsType<Transform>(invalid.Subject)));
        Assert.Equal(0, count);
    }

    // --- [RECONCILIATION]

    [Fact]
    public async Task AnOrientedDefinitionKeepsItsFrameAndDetectsRotationInACoarseModel() {
        Plane insertion = Plane.WorldYZ with { Origin = new Point3d(7, 11, 13) };
        using Point mark = new(insertion.PointAt(2, 3, 5));
        DefinitionMetadata datum = new("Datum");
        PlannedDefinition.Embedded child = new(datum, insertion, [new PlannedMember.Shape(mark)]);
        PlannedDefinition.Embedded Parent(Transform placement) => Block("Holder", new PlannedMember.Instance(datum.Name, placement));

        (Point3d local, Guid holder, RowChanges unchanged, RowChanges rotated) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from coarse in IO.lift(() => { doc.ModelAbsoluteTolerance = 1d; })
            from id in Definitions.Add(doc, datum, insertion, [new GeometryPair(mark, None)])
            let definition = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(id))
            let point = Assert.IsType<Point>(Assert.Single(definition.GetObjects()).Geometry).Location
            from made in Definitions.Reconcile(doc, [child, Parent(Transform.Identity)])
            from same in Definitions.Reconcile(doc, [child, Parent(Transform.Identity)])
            from rotated in Definitions.Reconcile(doc, [child, Parent(Transform.Rotation(double.Pi / 6d, Vector3d.ZAxis, Point3d.Origin))])
            select (point, Assert.Single(made.Created).Id, same, rotated)));

        Assert.Equal(new Point3d(2, 3, 5), local);
        Assert.Empty(unchanged.Changed);
        Assert.Equal(holder, Assert.Single(rotated.Changed).Id);
    }

    [Fact]
    public async Task ARefusedParentAttributeLeavesNoOrphanedChildDefinition() {
        using Point point = new(Point3d.Origin);
        PlannedMember link = new PlannedMember.Instance("Bracket", Transform.Identity) { Attributes = [AttributeSteps.Decals(new DecalEdit.Remove(1))] };
        (Fin<RowChanges> outcome, string[] names) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from written in Definitions.Reconcile(doc, [Block("Shelf", link), Block("Bracket", new PlannedMember.Shape(point))]).Try().Run().As()
            select (written, doc.InstanceDefinitions.Where(static row => !row.IsDeleted).Select(static row => row.Name).ToArray())));

        Assert.Equal(1, Assert.IsType<int>(Expect.FailedReason(outcome, RhinoReason.Missing).Subject));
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
            from updated in Definitions.Reconcile(doc, [Block("Datum", new PlannedMember.Shape(moved))])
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
        (Guid child, bool spared, Guid restored) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from made in Definitions.Reconcile(doc, [Block("Parent", Holding("Child")), Block("Child", new PlannedMember.Shape(original))])
            let child = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.Find("Child")).Id
            from changed in Definitions.Reconcile(doc, [Block("Parent", new PlannedMember.Shape(replacement))], purge ? Prune.Purge : Prune.Delete)
            let spared = doc.InstanceDefinitions.Find(child, ignoreDeletedInstanceDefinitions: true) is not null
            from undone in IO.lift(() => Assert.True(doc.Undo()))
            let parent = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.Find("Parent"))
            select (child, spared, Assert.IsType<InstanceReferenceGeometry>(Assert.Single(parent.GetObjects()).Geometry).ParentIdefId)));

        Assert.Equal((purge, child), (spared, restored));
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(double.Pi / 7d)]
    public async Task APlanSeesItsOwnChangedRecordAndEveryMemberKeepsItsFirstIdAndWhatOthersStoredOnIt(double radians) {
        using LineCurve twin = new(Point3d.Origin, new Point3d(1, 0, 0));
        using LineCurve single = new(new Point3d(5, 0, 0), new Point3d(6, 0, 0));
        using LineCurve reshaped = new(new Point3d(5, 0, 0), new Point3d(6, 1, 0));
        DictionaryCodec<int> course = DictionaryCodec.Json<int>("Course", 1);
        DictionaryCodec<int> survey = DictionaryCodec.Json<int>("Survey", 1);
        Plane insertion = new(new Point3d(1, 1, 1), new Vector3d(0d, Math.Sin(radians), Math.Cos(radians)));
        Seq<PlannedDefinition> Panel(int value, LineCurve last) => [new PlannedDefinition.Embedded(new DefinitionMetadata("Panel"), insertion,
            Seq(twin, twin, last).Map(shape => (PlannedMember)new PlannedMember.Shape(shape) { Attributes = [course.Save<ObjectAttributes>(value)] }).Strict())];

        await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            RhinoObject[] Members(Guid id) => Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(id)).GetObjects();
            HashSet<(Guid First, Option<int> Survey, Option<int> Course)> Stored(Guid id)
                => PlacedRecord.Names(Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(id)))
                    .Map(names => toHashSet(Members(id).Select(member => (names[member.Id], survey.Read(member).ThrowIfFail(), course.Read(member).ThrowIfFail())))).ThrowIfFail();

            return from made in Definitions.Reconcile(doc, Panel(17, single))
                   let panel = Assert.Single(made.Created).Id
                   let original = Members(panel).Select(static member => member.Id).ToArray()
                   from initial in Definitions.Plan(doc, Panel(17, single))
                   from surveyed in Definitions.EditMembers(doc, panel, member => [survey.Save<ObjectAttributes>(System.Array.IndexOf(original, member.Id))])
                   from untouched in Definitions.Plan(doc, Panel(17, single))
                   from changed in Definitions.Reconcile(doc, Panel(18, single))
                   let recorded = Stored(panel)
                   from oneShape in Definitions.Reconcile(doc, Panel(18, reshaped))
                   let redrawn = Stored(panel)
                   from settled in Definitions.Plan(doc, Panel(18, reshaped))
                   from observed in IO.lift(() => {
                       HashSet<(Guid First, Option<int> Survey, Option<int> Course)> expected = toHashSet(original.Select(static (id, index) => (id, Some(index), Some(18))));
                       Assert.Empty(initial);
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
