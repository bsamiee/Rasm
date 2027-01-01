using System.Drawing;
using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LayersTests(Fixtures fixtures) {
    private static Seq<RowSpec<Layer>> Rows(params Seq<string> paths) => paths.Map(static path => new RowSpec<Layer>(path, [])).Strict();

    private static Seq<(Guid Id, string Path)> Placement(RhinoDoc doc)
        => toSeq(doc.Layers.GetSorted()).Map(index => doc.Layers[index]).Filter(static layer => !layer.IsDeleted).Map(static layer => (layer.Id, layer.FullPath)).Strict();

    private static (string Path, ObjectMode Mode) Worn(RhinoDoc doc, Guid id) {
        ObjectAttributes worn = Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes;
        return (doc.Layers[worn.LayerIndex].FullPath, worn.Mode);
    }

    // --- [RECONCILIATION]

    [Fact]
    public Task PathsSharingAncestorsCreateOneParentBeforeEachChildRegardlessOfCase()
        => Gen.OneOf("a", "A", "b", "c").Array[1, 4].Array[1, 8].SampleAsync(static async branches => {
            string separator = ModelComponent.NamePathSeparator;
            string[] paths = [.. branches.Select(branch => string.Join(separator, branch)).Distinct(StringComparer.OrdinalIgnoreCase)];
            (Guid Id, Guid Parent, string Path)[] created = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from original in IO.lift(() => doc.Layers.Count)
                from changed in Layers.Table.Reconcile(doc, Rows(toSeq(paths)))
                select doc.Layers.Where(layer => layer.Index >= original && !layer.IsDeleted).OrderBy(static layer => layer.Index)
                    .Select(static layer => (layer.Id, layer.ParentLayerId, layer.FullPath)).ToArray()));

            Assert.Equal(created.Length, created.DistinctBy(static layer => layer.Path, StringComparer.OrdinalIgnoreCase).Count());
            Assert.All(paths, path => Assert.Contains(path, created.Select(static layer => layer.Path), StringComparer.OrdinalIgnoreCase));
            Assert.All(created.Index(), row => {
                Assert.Contains(paths, path => (path + separator).StartsWith(row.Item.Path + separator, StringComparison.OrdinalIgnoreCase));
                int split = row.Item.Path.LastIndexOf(separator, StringComparison.Ordinal);
                string parent = row.Item.Parent == Guid.Empty ? "" : Assert.Single(created.Take(row.Index), earlier => earlier.Id == row.Item.Parent).Path;
                Assert.Equal(split < 0 ? "" : row.Item.Path[..split], parent, StringComparer.OrdinalIgnoreCase);
            });
        });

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
    public Task PruneDeletesDescendantsBeforeAncestorsAndPreservesTheRequestedLayers()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from root in use(static () => new Layer { Name = "Structure" })
            let parent = doc.Layers[doc.Layers.Add(root)]
            from child in use(() => new Layer { Name = "Columns", ParentLayerId = parent.Id })
            let branch = doc.Layers[doc.Layers.Add(child)]
            from leaf in use(() => new Layer { Name = "Caps", ParentLayerId = branch.Id })
            let nested = doc.Layers[doc.Layers.Add(leaf)]
            from sibling in use(() => new Layer { Name = "Braces", ParentLayerId = parent.Id })
            let other = doc.Layers[doc.Layers.Add(sibling)]
            let obsolete = new[] { parent.Id, branch.Id, nested.Id, other.Id }
            let retained = Rows(doc.Layers.CurrentLayer.FullPath, "Keep")
            from planned in Layers.Table.Plan(doc, retained, Prune.Delete)
            from applied in Layers.Table.Apply(doc, planned)
            from verified in IO.lift(() => {
                Guid[] removed = [.. applied.Removed.Map(static row => row.Id)];
                Assert.Equal(obsolete.Order(), removed.Order());
                Assert.Equal(obsolete[0], removed[^1]);
                Assert.True(System.Array.IndexOf(removed, obsolete[2]) < System.Array.IndexOf(removed, obsolete[1]));
                Assert.Equal(retained.Map(static spec => spec.Key).Order(StringComparer.Ordinal),
                    doc.Layers.Where(static layer => !layer.IsDeleted).Select(static layer => layer.FullPath).Order(StringComparer.Ordinal), StringComparer.Ordinal);
                (bool valid, string log) = RhinoProcess.Audit(doc);
                Assert.True(valid, log);
            })
            select unit));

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

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public Task AViewportEditMergesByDefaultAndReplacementReturnsOmittedColorsToTheLayer() {
        return RhinoHost.InDocumentAsync(fixtures, static doc =>
            from view in Calls.Of(() => doc.Views.ActiveView)
            let viewport = view.ActiveViewportID
            from layer in Layers.Table.Put(doc, "Elevation", [
                Step.Set(static (Layer row) => row.Color, Color.Red),
                LayerSteps.InViewport(viewport, new LayerViewportOverride(Color: Color.Blue)),
            ])
            let ink = new LayerViewportOverride(PlotColor: Color.Green)
            from merged in Layers.Table.Put(doc, layer.Id, [LayerSteps.InViewport(viewport, ink)])
            let both = Colors(merged, viewport)
            from replaced in Layers.Table.Put(doc, layer.Id, [LayerSteps.InViewport(viewport, ink, replace: true)])
            from inherited in IO.lift(() => {
                Assert.Equal((Color.Blue.ToArgb(), Color.Green.ToArgb()), both);
                Assert.Equal((Color.Red.ToArgb(), Color.Green.ToArgb()), Colors(replaced, viewport));
                Assert.True(LayerViewportOverride.Of(replaced, viewport).Color.IsNone);
            })
            from undone in Calls.Accepted(doc.Undo)
            from restored in Layers.Table.Find(doc, layer.Id)
            from observed in IO.lift(() => Assert.Equal(both, Colors(restored, viewport)))
            select unit);

        static (int Display, int Plot) Colors(Layer layer, Guid viewport)
            => (layer.PerViewportColor(viewport).ToArgb(), layer.PerViewportPlotColor(viewport).ToArgb());
    }

    // --- [MERGES]

    [Fact]
    public async Task OneUndoRestoresTheMergedLayerItsChildrenAndItsProtectedObjects()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from made in Layers.Table.Reconcile(doc, Rows("Original::Nested", "Destination"))
            from original in Layers.Table.Find(doc, "Original")
            from hidden in use(() => new ObjectAttributes { LayerIndex = original.Index, Mode = ObjectMode.Hidden })
            from locked in use(() => new ObjectAttributes { LayerIndex = original.Index, Mode = ObjectMode.Locked })
            let points = Seq(hidden, locked).Map(style => doc.Objects.AddPoint(Point3d.Origin, style)).Strict()
            let before = Placement(doc)
            from merged in Layers.Merge(doc, ["Original"], "Destination")
            from moved in IO.lift(() => {
                Assert.Equal([("Destination", ObjectMode.Hidden), ("Destination", ObjectMode.Locked)], points.Map(id => Worn(doc, id)));
                Assert.Contains("Destination::Nested", Placement(doc).Map(static row => row.Path), StringComparer.Ordinal);
                Assert.DoesNotContain("Original", Placement(doc).Map(static row => row.Path), StringComparer.Ordinal);
            })
            from undone in Calls.Accepted(doc.Undo)
            from restored in IO.lift(() => {
                Assert.Equal([("Original", ObjectMode.Hidden), ("Original", ObjectMode.Locked)], points.Map(id => Worn(doc, id)));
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
            from itself in Layers.Merge(doc, ["Survey"], "Survey").Try().Run().As()
            from within in Layers.Merge(doc, ["Survey"], "Survey::Points::Control").Try().Run().As()
            from taken in Layers.Merge(doc, ["Survey"], "Design").Try().Run().As()
            from current in Layers.Table.MakeCurrent(doc, "Survey")
            from active in Layers.Merge(doc, ["Survey"], "Grid").Try().Run().As()
            from observed in IO.lift(() => {
                Expect.FailedReason(itself, RhinoReason.Invalid);
                Expect.FailedReason(within, RhinoReason.Invalid);
                Expect.FailedReason(taken, RhinoReason.Taken);
                Expect.FailedReason(active, RhinoReason.Declined);
                Assert.Equal((before, "Survey"), (Placement(doc), Worn(doc, point).Path));
            })
            select unit));
}
