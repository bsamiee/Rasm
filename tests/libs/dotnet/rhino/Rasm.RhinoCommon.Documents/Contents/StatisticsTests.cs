using Rasm.RhinoCommon.Documents.Contents;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Contents;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StatisticsTests {
    [Fact]
    public async Task StatisticsCountHiddenAndLockedObjectsAndMeasureNestedLayerDepth() {
        (DocumentStatistics statistics, Guid root, Guid child, Guid leaf, (bool Valid, string Log) audit) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc => IO.lift(() => {
                using Layer root = new() { Name = "Structure" };
                int rootIndex = doc.Layers.Add(root);
                using Layer child = new() { Name = "Frame", ParentLayerId = doc.Layers[rootIndex].Id };
                int childIndex = doc.Layers.Add(child);
                using Layer leaf = new() { Name = "Bracing", ParentLayerId = doc.Layers[childIndex].Id };
                int leafIndex = doc.Layers.Add(leaf);
                using ObjectAttributes rootAttributes = new() { LayerIndex = rootIndex };
                using ObjectAttributes leafAttributes = new() { LayerIndex = leafIndex };
                Guid visible = doc.Objects.AddPoint(new Point3d(1, 2, 3), rootAttributes);
                Guid hidden = doc.Objects.AddPoint(new Point3d(4, 5, 6), leafAttributes);
                Guid locked = doc.Objects.AddLine(Point3d.Origin, new Point3d(3, 4, 5), leafAttributes);
                Assert.DoesNotContain(Guid.Empty, new[] { visible, hidden, locked });
                Assert.True(doc.Objects.Hide(hidden, ignoreLayerMode: true));
                Assert.True(doc.Objects.Lock(locked, ignoreLayerMode: true));
                return (Root: doc.Layers[rootIndex].Id, Child: doc.Layers[childIndex].Id, Leaf: doc.Layers[leafIndex].Id);
            }).Bind(ids => DocumentStatistics.Read(doc).Map(statistics => (statistics, ids.Root, ids.Child, ids.Leaf, RhinoHost.Audit(doc))))));

        Assert.Equal(3, statistics.ObjectCount);
        Assert.Equal(2, statistics.Kinds[ObjectType.Point]);
        Assert.Equal(1, statistics.Kinds[ObjectType.Curve]);
        Assert.Equal(1, statistics.Modes[ObjectMode.Normal]);
        Assert.Equal(1, statistics.Modes[ObjectMode.Hidden]);
        Assert.Equal(1, statistics.Modes[ObjectMode.Locked]);
        Assert.Equal(1, statistics.LayerUsage[root]);
        Assert.Equal(2, statistics.LayerUsage[leaf]);
        Assert.False(statistics.LayerUsage.ContainsKey(child));
        Assert.Equal((0, 1, 2, 3), (statistics.LayerDepths[root], statistics.LayerDepths[child], statistics.LayerDepths[leaf], statistics.LayerLevelCount));
        Assert.Equal(3, statistics.Spaces[ActiveSpace.ModelSpace]);
        Assert.Equal(3, statistics.MaterialSources[ObjectMaterialSource.MaterialFromLayer]);
        Assert.True(audit.Valid, audit.Log);
    }
}
