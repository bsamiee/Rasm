using System.Drawing;
using CsCheck;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.Traversals;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Document.Tables;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LayersTests {

    // --- [RECONCILE]

    [Fact]
    public Task ReconcileCreatesEachAncestorOnceBeforeItsChildrenThenConverges()
        => Gen.OneOf("a", "A", "b", "c").Array[1, 3].Select(static names => string.Join(ModelComponent.NamePathSeparator, names)).Array[1, 6].SampleAsync(static async leaves => {
            Seq<string> paths = toSeq(leaves).Map(static leaf => $"R{ModelComponent.NamePathSeparator}{leaf}").Distinct(StringComparer.OrdinalIgnoreCase).AsIterable().ToSeq().Strict();
            Seq<string> ancestry = paths.Bind(static path => {
                string[] names = path.Split(ModelComponent.NamePathSeparator);
                return toSeq(Enumerable.Range(1, names.Length)).Map(depth => string.Join(ModelComponent.NamePathSeparator, names.Take(depth)));
            }).Distinct(StringComparer.OrdinalIgnoreCase).AsIterable().ToSeq().Strict();
            Seq<RowSpec<Layer>> specs = paths.Map(static path => new RowSpec<Layer>(path, [])).Strict();
            Seq<(string Child, string Parent)> nested = ancestry.Filter(static path => path.Contains(ModelComponent.NamePathSeparator, StringComparison.Ordinal))
                .Map(static path => (Child: path, Parent: path[..path.LastIndexOf(ModelComponent.NamePathSeparator, StringComparison.Ordinal)])).Strict();
            (Seq<string> created, RowChanges again, Seq<(Guid Parent, Guid Above)> links, (bool Valid, string Log) audit) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from first in Layers.Table.Reconcile(doc, specs, None, new RedrawPolicy.Silent())
                from second in Layers.Table.Reconcile(doc, specs, None, new RedrawPolicy.Silent())
                from linked in nested.MapM(edge => (Layers.Table.Find(doc, new ComponentRef<Layer>.ByName(edge.Child)), Layers.Table.Find(doc, new ComponentRef<Layer>.ByName(edge.Parent))).Apply(static (child, parent) => (child.ParentLayerId, parent.Id)).As())
                select (first.Value.Created.Map(row => doc.Layers.FindId(row.Id).FullPath).Strict(), second.Value, linked, RhinoHost.Audit(doc))));
            Assert.Equal(ancestry.Order(StringComparer.OrdinalIgnoreCase), created.Order(StringComparer.OrdinalIgnoreCase), StringComparer.OrdinalIgnoreCase);
            Assert.All(created.Map(static (path, at) => (path, at)), each =>
                Assert.All(created.Take(each.at), earlier => Assert.False(earlier.StartsWith(each.path + ModelComponent.NamePathSeparator, StringComparison.OrdinalIgnoreCase))));
            Assert.Equal(new RowChanges(), again);
            Assert.All(links, static link => Assert.Equal(link.Above, link.Parent));
            Assert.True(audit.Valid, audit.Log);
        });

    [Fact]
    public Task ReconcileOfAMalformedLeafFailsAsUnqualifiedBeforeWritingAnyLayer()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from fault in IO.liftVAsync(async environment => (await Layers.Table.Reconcile(doc, Seq("Good", "").Map(static key => new RowSpec<Layer>(key, [])), None, new RedrawPolicy.Silent()).RunSafeAsync(environment)).RequireFailure().Single<Fault<RhinoReason>>())
            from verified in IO.lift(() => {
                Assert.Equal((RhinoReason.Unqualified, (object?)""), (fault.Reason, fault.Subject));
                Assert.Null(doc.Layers.FindName("Good"));
            })
            select unit));

    [Fact]
    public Task PruneDeletesDescendantsBeforeAncestorsAndPreservesTheRequestedLayers()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from written in Layers.Table.Reconcile(doc, Seq("S::C::G", "S::D", "Keep").Map(static key => new RowSpec<Layer>(key, [])), None, new RedrawPolicy.Silent())
            let retained = Seq(doc.Layers.CurrentLayer.FullPath, "Keep").Map(static key => new RowSpec<Layer>(key, []))
            from planned in Layers.Table.Plan(doc, retained, Prune.Delete)
            let removed = planned.OfType<RowPlan<Layer, RowSpec<Layer>>.Remove>().Select(static step => step.Row.FullPath).ToArray()
            from applied in Layers.Table.Apply(doc, planned)
            from verified in IO.lift(() => {
                Assert.Equal(Seq("S::C::G", "S::C", "S::D", "S").Order(StringComparer.Ordinal), removed.Order(StringComparer.Ordinal), StringComparer.Ordinal);
                Assert.All(removed.Index(), each =>
                    Assert.DoesNotContain(removed.Take(each.Index), earlier => each.Item.StartsWith(earlier + ModelComponent.NamePathSeparator, StringComparison.OrdinalIgnoreCase)));
                Assert.Equal(retained.Map(static spec => spec.Key).Order(StringComparer.Ordinal), doc.Layers.Where(static layer => !layer.IsDeleted).Select(static layer => layer.FullPath).Order(StringComparer.Ordinal), StringComparer.Ordinal);
                Assert.Equal(4, applied.Removed.Count);
                (bool valid, string log) = RhinoHost.Audit(doc);
                Assert.True(valid, log);
            })
            select unit));

    [Fact]
    public Task ReorderingExistingLayersPlansOnlyAnOrderAndReadBackConverges()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from first in Layers.Table.Reconcile(doc, Seq("B", "A").Map(static key => new RowSpec<Layer>(key, [])), None, new RedrawPolicy.Silent())
            let specs = Seq("A", "B").Map(static key => new RowSpec<Layer>(key, []))
            from planned in Layers.Table.Plan(doc, specs, None)
            from changed in Layers.Table.Apply(doc, planned)
            from next in Layers.Table.Plan(doc, specs, None)
            from verified in IO.lift(() => {
                RowPlan<Layer, RowSpec<Layer>>.Order order = Assert.IsType<RowPlan<Layer, RowSpec<Layer>>.Order>(Assert.Single(planned));
                Assert.Equal(Seq("A", "B"), toSeq(order.Keys.Take(2)));
                Assert.Equal(Seq("A", "B"), toSeq(doc.Layers.GetSorted().Select(index => doc.Layers[index].Name).Where(static name => name is "A" or "B")));
                Assert.Equal(new RowChanges(), changed);
                Assert.Empty(next);
            })
            select unit));

    // --- [ADDRESSES]

    [Fact]
    public async Task UnknownLayerPathFailsAsMissing()
        => Assert.Equal(RhinoReason.Missing, (await RhinoHost.Headless(static doc => Layers.Table.Find(doc, new ComponentRef<Layer>.ByName($"Absent{ModelComponent.NamePathSeparator}Layer"))).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);

    [Fact]
    public async Task LayerLookupByNameFailsAsUnsupported()
        => Assert.Equal(RhinoReason.Unsupported, (await RhinoHost.Headless(static doc => Rows.Find(doc.Layers, new ComponentRef<Layer>.ByName("Default"))).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);

    // --- [EDITS]

    [Fact]
    public async Task ColorEditSetsColorAndKeepsNameAndParent() {
        (string name, Guid parent, Guid expected, Color color) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from placed in Layers.Table.Reconcile(doc, Seq(new RowSpec<Layer>($"A{ModelComponent.NamePathSeparator}B", [])), None, new RedrawPolicy.Silent())
            from leaf in Layers.Table.Find(doc, new ComponentRef<Layer>.ByName($"A{ModelComponent.NamePathSeparator}B"))
            from changed in Layers.Table.Edit(doc, new ComponentRef<Layer>.ById(leaf.Id), [Step.Set<Layer, Color>(static row => row.Color, static (row, color) => row.Color = color, Color.Red)])
            from read in Layers.Table.Find(doc, new ComponentRef<Layer>.ById(leaf.Id))
            from above in Layers.Table.Find(doc, new ComponentRef<Layer>.ByName("A"))
            select (read.Name, read.ParentLayerId, above.Id, read.Color)));
        Assert.Equal(("B", Color.Red.ToArgb()), (name, color.ToArgb()));
        Assert.Equal(expected, parent);
    }

    // --- [MERGE]

    [Fact]
    public async Task MergeMovesObjectsAndChildrenToTheTargetAndDeletesTheSourceInOneRecord() {
        (Guid kept, Guid onLayer, Guid childParent, bool sourceGone, Seq<uint> records, Option<uint> record, (bool Valid, string Log) audit) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from placed in Layers.Table.Reconcile(doc, Seq($"S{ModelComponent.NamePathSeparator}C", "K").Map(static key => new RowSpec<Layer>(key, [])), None, new RedrawPolicy.Silent())
            from source in Layers.Table.Find(doc, new ComponentRef<Layer>.ByName("S"))
            from target in Layers.Table.Find(doc, new ComponentRef<Layer>.ByName("K"))
            let point = doc.Objects.AddPoint(Point3d.Origin, new ObjectAttributes { LayerIndex = source.Index })
            let before = toSeq(doc.GetUndoRecords()).Map(static entry => entry.SerialNumber).Strict()
            from merged in Layers.Merge(doc, new ComponentRef<Layer>.ByName("S"), new ComponentRef<Layer>.ByName("K"), "Merge", new RedrawPolicy.Silent())
            from child in Layers.Table.Find(doc, new ComponentRef<Layer>.ByName($"K{ModelComponent.NamePathSeparator}C"))
            select (
                target.Id,
                doc.Layers[doc.Objects.FindId(point).Attributes.LayerIndex].Id,
                child.ParentLayerId,
                doc.Layers.FindName("S") is null,
                toSeq(doc.GetUndoRecords()).Map(static entry => entry.SerialNumber).Filter(serial => !before.Exists(held => held == serial)).Strict(),
                merged.Record,
                RhinoHost.Audit(doc))));
        Assert.Equal((kept, kept, true), (onLayer, childParent, sourceGone));
        Assert.Equal(record.ToSeq(), records);
        Assert.Single(records);
        Assert.True(audit.Valid, audit.Log);
    }

    [Fact]
    public Task MergeOfTheCurrentLayerIsDeclinedAndMovesNothing()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from placed in Layers.Table.Reconcile(doc, Seq($"S{ModelComponent.NamePathSeparator}C", "K").Map(static key => new RowSpec<Layer>(key, [])), None, new RedrawPolicy.Silent())
            from source in Layers.Table.Find(doc, new ComponentRef<Layer>.ByName("S"))
            from current in Products.Accepted(() => doc.Layers.SetCurrentLayerIndex(source.Index, quiet: true))
            let point = doc.Objects.AddPoint(Point3d.Origin, new ObjectAttributes { LayerIndex = source.Index })
            from fault in IO.liftVAsync(async environment => (await Layers.Merge(doc, new ComponentRef<Layer>.ByName("S"), new ComponentRef<Layer>.ByName("K"), "Merge", new RedrawPolicy.Silent()).RunSafeAsync(environment)).RequireFailure().Single<Fault<RhinoReason>>())
            from child in Layers.Table.Find(doc, new ComponentRef<Layer>.ByName($"S{ModelComponent.NamePathSeparator}C"))
            from target in Layers.Table.Find(doc, new ComponentRef<Layer>.ByName("K"))
            from checkedState in IO.lift(() => {
                Assert.Equal(RhinoReason.Declined, fault.Reason);
                Assert.Equal((source.Id, source.Id, 0, 0),
                    (doc.Layers[doc.Objects.FindId(point).Attributes.LayerIndex].Id, child.ParentLayerId, doc.Objects.FindByLayer(target).Length, target.GetChildren()?.Length ?? 0));
            })
            select unit));

    [Theory]
    [InlineData("S")]
    [InlineData("S::C")]
    public Task MergeIntoItselfOrItsOwnChildFailsAsInvalidWithoutMovingAnything(string target)
        => RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from placed in Layers.Table.Reconcile(doc, Seq(new RowSpec<Layer>("S::C", [])), None, new RedrawPolicy.Silent())
            from source in Layers.Table.Find(doc, new ComponentRef<Layer>.ByName("S"))
            let point = doc.Objects.AddPoint(Point3d.Origin, new ObjectAttributes { LayerIndex = source.Index })
            let records = doc.GetUndoRecords().Select(static record => record.SerialNumber).ToArray()
            from fault in IO.liftVAsync(async environment => (await Layers.Merge(doc, new ComponentRef<Layer>.ByName("S"), new ComponentRef<Layer>.ByName(target), "Merge", new RedrawPolicy.Silent()).RunSafeAsync(environment)).RequireFailure().Single<Fault<RhinoReason>>())
            from child in Layers.Table.Find(doc, new ComponentRef<Layer>.ByName("S::C"))
            from verified in IO.lift(() => {
                Assert.Equal(RhinoReason.Invalid, fault.Reason);
                Assert.Equal((source.Id, source.Id), (doc.Layers[doc.Objects.FindId(point).Attributes.LayerIndex].Id, child.ParentLayerId));
                Assert.Equal(records, doc.GetUndoRecords().Select(static record => record.SerialNumber));
                (bool valid, string log) = RhinoHost.Audit(doc);
                Assert.True(valid, log);
            })
            select unit));
}
