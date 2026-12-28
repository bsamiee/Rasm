using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LayersTests {
    private static Seq<RowSpec<Layer>> Rows(params Seq<string> paths) => paths.Map(static path => new RowSpec<Layer>(path, [])).Strict();

    private static Seq<(Guid Id, string Path)> Placement(RhinoDoc doc)
        => toSeq(doc.Layers.GetSorted()).Map(index => doc.Layers[index]).Filter(static layer => !layer.IsDeleted).Map(static layer => (layer.Id, layer.FullPath)).Strict();

    private static string Worn(RhinoDoc doc, Guid id) => doc.Layers[doc.Objects.FindId(id).Attributes.LayerIndex].FullPath;

    // --- [RECONCILIATION]

    [Fact]
    public async Task PathsSharingAncestorsInAnyCaseCreateEachOnceAndAPruneTakesChildrenBeforeTheirParents()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from made in Layers.Table.Reconcile(doc, Rows("Site::Walls::Brick", "SITE::walls::Stone", "site::Roof"))
            let paths = toHashMap(made.Created.Map(row => (row.Id, Assert.IsType<Layer>(doc.Layers.FindId(row.Id)).FullPath)))
            let current = doc.Layers.CurrentLayer.FullPath
            from pruned in Layers.Table.Reconcile(doc, Rows(current, "Keep"), Prune.Delete)
            from observed in IO.lift(() => {
                Assert.Equal(["Site", "Site::Roof", "Site::Walls", "Site::Walls::Brick", "Site::Walls::Stone"],
                    paths.Values.Order(StringComparer.OrdinalIgnoreCase), StringComparer.OrdinalIgnoreCase);
                Seq<string> removed = pruned.Removed.Map(row => paths[row.Id]).Strict();
                Assert.Equal(paths.Count, removed.Count);
                Assert.All(removed.AsEnumerable().Index(), row => Assert.DoesNotContain(removed.Take(row.Index), above => row.Item.StartsWith($"{above}::", StringComparison.OrdinalIgnoreCase)));
                Assert.Equal(new[] { current, "Keep" }.Order(StringComparer.Ordinal), Placement(doc).Map(static row => row.Path).Order(StringComparer.Ordinal));
                (bool valid, string log) = RhinoHost.Audit(doc);
                Assert.True(valid, log);
            })
            select unit));

    [Fact]
    public async Task ABlankLeafFailsBeforeCreatingAnyEarlierLayer() {
        (Fin<RowChanges> result, int before, int after) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from before in IO.lift(() => doc.Layers.Count)
            from result in Layers.Table.Reconcile(doc, Rows("Good", "")).Try().Run().As()
            select (result, before, doc.Layers.Count)));

        Assert.Equal("", Expect.FailedReason(result, RhinoReason.Unqualified).Subject);
        Assert.Equal(before, after);
    }

    [Fact]
    public async Task ASwapOfPathsKeepsEachLayersObjectsAndItsRefusalLeavesEveryLayerInPlace()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc => {
            Atom<int> runs = Atom(0);
            Step<Layer> refusedOnApply = Step.Of<Layer>(_ => runs.Swap(static count => count + 1) is 1);
            return from site in use(static () => new Layer { Name = "Site" })
                   from reference in IO.lift(() => doc.Layers.AddReferenceLayer(site))
                   from office in Layers.Table.Put(doc, "Office", [])
                   from walls in Layers.Table.Put(doc, "Site::Walls", [])
                   from glass in Layers.Table.Put(doc, "Office::Glass", [])
                   let ids = (Walls: walls.Id, Glass: glass.Id)
                   from solid in use(() => new ObjectAttributes { LayerIndex = walls.Index })
                   from clear in use(() => new ObjectAttributes { LayerIndex = glass.Index })
                   let points = (Walls: doc.Objects.AddPoint(Point3d.Origin, solid), Glass: doc.Objects.AddPoint(new Point3d(1, 0, 0), clear))
                   from current in Layers.Table.MakeCurrent(doc, ids.Walls)
                   let swapped = Seq(
                       new RowSpec<Layer>("Office::Glass", []) { Row = Some<ComponentRef<Layer>>(ids.Walls) },
                       new RowSpec<Layer>("Site::Walls", []) { Row = Some<ComponentRef<Layer>>(ids.Glass) })
                   let before = (doc.Layers.CurrentLayer.Id, Placement(doc))
                   from refused in Layers.Table.Reconcile(doc, swapped.Add(new RowSpec<Layer>("Late", [refusedOnApply]))).Try().Run().As()
                   from restored in IO.lift(() => {
                       Expect.FailedReason(refused, RhinoReason.Declined);
                       Assert.Equal(before, (doc.Layers.CurrentLayer.Id, Placement(doc)));
                   })
                   from applied in Layers.Table.Reconcile(doc, swapped)
                   from repeated in Layers.Table.Plan(doc, swapped)
                   from observed in IO.lift(() => {
                       Assert.Equal(toHashSet(Seq(ids.Walls, ids.Glass)), toHashSet(applied.Changed.Map(static row => row.Id)));
                       Assert.Empty(repeated);
                       Assert.Equal(toHashSet(Seq((ids.Walls, "Office::Glass"), (ids.Glass, "Site::Walls"))), toHashSet(Placement(doc).Filter(row => row.Id == ids.Walls || row.Id == ids.Glass)));
                       Assert.Equal((ids.Walls, "Office::Glass", "Site::Walls"), (doc.Layers.CurrentLayer.Id, Worn(doc, points.Walls), Worn(doc, points.Glass)));
                   })
                   select unit;
        }));

    [Fact]
    public async Task ARefusedEditThatDeletedTheCurrentLayerMakesItCurrentAgain()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from earlier in Layers.Table.Put(doc, "Earlier", [])
            from current in Layers.Table.MakeCurrent(doc, earlier.Id)
            let before = Placement(doc)
            from refused in Commits.Commit(doc, "Replace the current layer",
                from later in Layers.Table.Put(doc, "Later", [])
                from moved in Layers.Table.MakeCurrent(doc, later.Id)
                from removed in Layers.Table.Remove(doc, "Earlier", Prune.Delete)
                from failed in IO.fail<Unit>(Errors.Closed)
                select failed).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.Equal(Errors.Closed, refused.RequireFailure());
                Assert.Equal("Earlier", doc.Layers.CurrentLayer.FullPath);
                Assert.Equal(before, Placement(doc));
            })
            select unit));

    // --- [MERGES]

    [Fact]
    public async Task OneUndoRestoresAMergedLayerItsChildAndItsHiddenAndLockedObjects()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from made in Layers.Table.Reconcile(doc, Rows("Original::Nested", "Destination"))
            from original in Layers.Table.Find(doc, "Original")
            from hidden in use(() => new ObjectAttributes { LayerIndex = original.Index, Mode = ObjectMode.Hidden })
            from locked in use(() => new ObjectAttributes { LayerIndex = original.Index, Mode = ObjectMode.Locked })
            let points = Seq(hidden, locked).Map(style => doc.Objects.AddPoint(Point3d.Origin, style)).Strict()
            let before = Placement(doc)
            from merged in Layers.Merge(doc, "Original", "Destination")
            from moved in IO.lift(() => {
                Assert.Equal([("Destination", ObjectMode.Hidden), ("Destination", ObjectMode.Locked)], points.Map(id => (Worn(doc, id), doc.Objects.FindId(id).Attributes.Mode)));
                Assert.Contains("Destination::Nested", Placement(doc).Map(static row => row.Path));
                Assert.DoesNotContain("Original", Placement(doc).Map(static row => row.Path));
            })
            from undone in Calls.Accepted(doc.Undo)
            from restored in IO.lift(() => {
                Assert.Equal([("Original", ObjectMode.Hidden), ("Original", ObjectMode.Locked)], points.Map(id => (Worn(doc, id), doc.Objects.FindId(id).Attributes.Mode)));
                Assert.Equal(before, Placement(doc));
            })
            select unit));

    [Fact]
    public async Task AMergeIntoItselfOverATakenNameOrOutOfTheCurrentLayerIsRefusedBeforeAnythingMoves()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from made in Layers.Table.Reconcile(doc, Rows("Survey::Points::Control", "Design::Points", "Grid"))
            from survey in Layers.Table.Find(doc, "Survey")
            from attributes in use(() => new ObjectAttributes { LayerIndex = survey.Index })
            let point = doc.Objects.AddPoint(Point3d.Origin, attributes)
            let before = Placement(doc)
            from itself in Layers.Merge(doc, "Survey", "Survey").Try().Run().As()
            from within in Layers.Merge(doc, "Survey", "Survey::Points::Control").Try().Run().As()
            from taken in Layers.Merge(doc, "Survey", "Design").Try().Run().As()
            from current in Layers.Table.MakeCurrent(doc, "Survey")
            from active in Layers.Merge(doc, "Survey", "Grid").Try().Run().As()
            from observed in IO.lift(() => {
                Expect.FailedReason(itself, RhinoReason.Invalid);
                Expect.FailedReason(within, RhinoReason.Invalid);
                Expect.FailedReason(taken, RhinoReason.Taken);
                Expect.FailedReason(active, RhinoReason.Declined);
                Assert.Equal((before, "Survey"), (Placement(doc), Worn(doc, point)));
            })
            select unit));
}
