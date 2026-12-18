using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LayersTests {

    // --- [RECONCILIATION]

    [Fact]
    public Task PathsSharingAncestorsCreateOneParentBeforeEachChildRegardlessOfCase()
        => Gen.OneOf("a", "A", "b", "c").Array[1, 4].Array[1, 8].SampleAsync(static async branches => {
            string separator = ModelComponent.NamePathSeparator;
            string[] paths = [.. branches.Select(branch => string.Join(separator, branch)).Distinct(StringComparer.OrdinalIgnoreCase)];
            Seq<RowSpec<Layer>> specs = toSeq(paths).Map(static path => new RowSpec<Layer>(path, []));
            (Guid Id, Guid Parent, string Path)[] created = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from original in IO.lift(() => doc.Layers.Count)
                from changed in Layers.Table.Reconcile(doc, specs)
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
        (Fin<RowChanges> result, int delta) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from before in IO.lift(() => doc.Layers.Count)
            from result in Layers.Table.Reconcile(doc, [new RowSpec<Layer>("Good", []), new RowSpec<Layer>("", [])]).Try().Run().As()
            select (result, doc.Layers.Count - before)));
        Assert.Equal("", Assert.IsType<string>(Expect.FailedReason(result, RhinoReason.Unqualified).Subject));
        Assert.Equal(0, delta);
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
            let retained = Seq(doc.Layers.CurrentLayer.FullPath, "Keep").Map(static key => new RowSpec<Layer>(key, []))
            from planned in Layers.Table.Plan(doc, retained, Prune.Delete)
            from applied in Layers.Table.Apply(doc, planned)
            from verified in IO.lift(() => {
                Guid[] removed = [.. applied.Removed.Map(static row => row.Id)];
                Assert.Equal(obsolete.Order(), removed.Order());
                Assert.Equal(obsolete[0], removed[^1]);
                Assert.True(System.Array.IndexOf(removed, obsolete[2]) < System.Array.IndexOf(removed, obsolete[1]));
                Assert.Equal(retained.Map(static spec => spec.Key).Order(StringComparer.Ordinal),
                    doc.Layers.Where(static layer => !layer.IsDeleted).Select(static layer => layer.FullPath).Order(StringComparer.Ordinal), StringComparer.Ordinal);
                (bool valid, string log) = RhinoHost.Audit(doc);
                Assert.True(valid, log);
            })
            select unit));

    // --- [MERGES]

    [Theory]
    [InlineData(ObjectMode.Hidden)]
    [InlineData(ObjectMode.Locked)]
    public async Task OneUndoRestoresTheMergedLayerItsChildrenAndItsProtectedObjects(ObjectMode mode)
        => await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from source in use(static () => new Layer { Name = "Original" })
                let index = doc.Layers.Add(source)
                let original = doc.Layers[index].Id
                from child in use(() => new Layer { Name = "Nested", ParentLayerId = original })
                let nested = doc.Layers[doc.Layers.Add(child)].Id
                from target in use(static () => new Layer { Name = "Destination" })
                let destination = doc.Layers[doc.Layers.Add(target)].Id
                from attributes in use(() => new ObjectAttributes { LayerIndex = index, Mode = mode })
                let id = doc.Objects.AddPoint(Point3d.Origin, attributes)
                from merged in Commits.Commit(doc, "Merge", Layers.Merge(doc, new ComponentRef<Layer>.ById(original),
                    new ComponentRef<Layer>.ById(destination)), new Redraw.Silent())
                from moved in IO.lift(() => {
                    ObjectAttributes held = Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).Attributes;
                    Assert.Equal((destination, destination, mode), (doc.Layers[held.LayerIndex].Id, Assert.IsType<Layer>(doc.Layers.FindId(nested)).ParentLayerId, held.Mode));
                    Assert.Null(doc.Layers.FindName(source.Name));
                })
                from undone in Calls.Accepted(doc.Undo)
                from restored in IO.lift(() => {
                    ObjectAttributes held = Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).Attributes;
                    Assert.Equal((original, original, mode), (doc.Layers[held.LayerIndex].Id, Assert.IsType<Layer>(doc.Layers.FindId(nested)).ParentLayerId, held.Mode));
                })
                select unit));

    public static TheoryData<bool, bool, RhinoReason> Conflicts
        => new() {
            { true, false, RhinoReason.Declined },
            { false, true, RhinoReason.Taken },
        };

    [Theory]
    [MemberData(nameof(Conflicts), DisableDiscoveryEnumeration = true)]
    public async Task AMergeConflictIsRefusedBeforeMovingChildrenOrObjects(bool current, bool duplicate, RhinoReason reason)
        => await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from source in use(static () => new Layer { Name = "Survey" })
                let index = doc.Layers.Add(source)
                let original = doc.Layers[index].Id
                from child in use(() => new Layer { Name = "Points", ParentLayerId = original })
                let nested = doc.Layers[doc.Layers.Add(child)].Id
                from target in use(static () => new Layer { Name = "Design" })
                let destination = doc.Layers[doc.Layers.Add(target)].Id
                from other in use(() => new Layer { Name = duplicate ? child.Name : "Grid", ParentLayerId = destination })
                let sibling = doc.Layers[doc.Layers.Add(other)].Id
                from active in when(current, Calls.Accepted(() => doc.Layers.SetCurrentLayerIndex(index, quiet: true))).As()
                from attributes in use(() => new ObjectAttributes { LayerIndex = index })
                let point = doc.Objects.AddPoint(Point3d.Origin, attributes)
                from result in Layers.Merge(doc, new ComponentRef<Layer>.ById(original), new ComponentRef<Layer>.ById(destination)).Try().Run().As()
                from observed in IO.lift(() => {
                    Expect.FailedReason(result, reason);
                    Assert.Equal((index, original, destination),
                        (Assert.IsType<RhinoObject>(doc.Objects.FindId(point), exactMatch: false).Attributes.LayerIndex,
                            Assert.IsType<Layer>(doc.Layers.FindId(nested)).ParentLayerId, Assert.IsType<Layer>(doc.Layers.FindId(sibling)).ParentLayerId));
                })
                select unit));

    [Fact]
    public Task MergingIntoTheSourceOrAnyDescendantCannotCreateACycle()
        => Gen.Int[0, 8].SampleAsync(static depth => RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from chain in IO.lift(() => Enumerable.Range(0, depth + 1).Aggregate(Seq<Guid>(), (held, _) => {
                using Layer layer = new() { Name = doc.Layers.GetUnusedLayerName(), ParentLayerId = held.Last.IfNone(Guid.Empty) };
                return held.Add(doc.Layers[doc.Layers.Add(layer)].Id);
            }))
            from result in Layers.Merge(doc, new ComponentRef<Layer>.ById(chain[0]), new ComponentRef<Layer>.ById(chain[^1])).Try().Run().As()
            from observed in IO.lift(() => {
                Expect.FailedReason(result, RhinoReason.Invalid);
                Assert.Equal(Seq(Guid.Empty) + chain.Take(depth), chain.Map(id => Assert.IsType<Layer>(doc.Layers.FindId(id)).ParentLayerId));
            })
            select unit)));
}
