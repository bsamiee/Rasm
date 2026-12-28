using CsCheck;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentStatisticsTests {
    [Fact]
    public Task HiddenAndLockedObjectsCountOnTheirOwnLayerWhileDeletedObjectsAndEmptyAncestorsDoNot()
        => Gen.Int[1, 8].Select(Gen.Int[1, 8], Gen.Int[1, 8]).SampleAsync(static async (shown, locked, hidden) => {
            ObjectMode[] modes = [.. Enumerable.Repeat(ObjectMode.Normal, shown), .. Enumerable.Repeat(ObjectMode.Locked, locked), .. Enumerable.Repeat(ObjectMode.Hidden, hidden)];
            (DocumentStatistics report, Guid parent, Guid child) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from root in use(static () => new Layer { Name = "Structure" })
                let rootId = doc.Layers[doc.Layers.Add(root)].Id
                from leaf in use(() => new Layer { Name = "Bracing", ParentLayerId = rootId })
                let index = doc.Layers.Add(leaf)
                from obsolete in use(() => new ObjectAttributes { LayerIndex = index })
                let removed = doc.Objects.AddPoint(Point3d.Origin, obsolete)
                from deleted in Calls.Accepted(() => doc.Objects.Delete(removed, quiet: true))
                from added in toSeq(modes).Map((mode, at) => (Mode: mode, At: at)).MapM(row =>
                    from attributes in use(() => new ObjectAttributes { LayerIndex = index, Mode = row.Mode })
                    select doc.Objects.AddPoint(new Point3d(row.At + 1, 0, 0), attributes))
                from reading in DocumentStatistics.Read(doc)
                select (reading, rootId, doc.Layers[index].Id)));

            Assert.Equal(modes.Length, report.ObjectCount);
            Assert.All(modes.GroupBy(static mode => mode), group => Assert.Equal(group.Count(), report.Modes[group.Key]));
            Assert.False(report.LayerUsage.ContainsKey(parent));
            Assert.Equal(modes.Length, report.LayerUsage[child]);
        });

    [Fact]
    public async Task MembersOfADeletedBlockAreNoLongerCounted() {
        (DocumentStatistics live, DocumentStatistics left) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from mark in use(static () => new Point(Point3d.Origin))
            let standing = doc.Objects.AddPoint(Point3d.Origin)
            let block = doc.InstanceDefinitions.Add("Anchor", "", Point3d.Origin, [mark])
            from live in DocumentStatistics.Read(doc)
            from deleted in Calls.Accepted(() => doc.InstanceDefinitions.Delete(block, deleteReferences: false, quiet: true))
            from left in DocumentStatistics.Read(doc)
            select (live, left)));

        Assert.Equal((2, 1), (live.ObjectCount, left.ObjectCount));
    }
}
