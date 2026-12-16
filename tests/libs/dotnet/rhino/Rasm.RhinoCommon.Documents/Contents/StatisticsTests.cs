using CsCheck;
using Rasm.RhinoCommon.Documents.Contents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Contents;

public sealed class StatisticsTests {
    [Fact]
    public Task HiddenAndLockedObjectsCountOnTheirOwnLayerWhileDeletedObjectsAndEmptyAncestorsDoNot()
        => Gen.OneOf(ObjectMode.Normal, ObjectMode.Locked, ObjectMode.Hidden).Array[1, 24].SampleAsync(static async modes => {
            (DocumentStatistics report, Guid parent, Guid child) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from root in use(static () => new Layer { Name = "Structure" })
                let rootId = doc.Layers[doc.Layers.Add(root)].Id
                from leaf in use(() => new Layer { Name = "Bracing", ParentLayerId = rootId })
                let index = doc.Layers.Add(leaf)
                from obsolete in use(() => new ObjectAttributes { LayerIndex = index })
                let removed = doc.Objects.AddPoint(Point3d.Origin, obsolete)
                from deleted in Products.Accepted(() => doc.Objects.Delete(removed, true))
                from added in toSeq(modes).Map((mode, at) => (Mode: mode, At: at)).MapM(row =>
                    from attributes in use(() => new ObjectAttributes { LayerIndex = index, Mode = row.Mode })
                    select doc.Objects.AddPoint(new Point3d(row.At + 1, 0, 0), attributes))
                from reading in DocumentStatistics.Read(doc)
                select (reading, rootId, doc.Layers[index].Id)));

            Assert.Equal(modes.Length, report.ObjectCount);
            Assert.All(modes.GroupBy(static mode => mode), group => Assert.Equal(group.Count(), report.Modes[group.Key]));
            Assert.False(report.LayerUsage.ContainsKey(parent));
            Assert.Equal(modes.Length, report.LayerUsage[child]);
            Assert.Equal((0, 1), (report.LayerDepths[parent], report.LayerDepths[child]));
        });
}
