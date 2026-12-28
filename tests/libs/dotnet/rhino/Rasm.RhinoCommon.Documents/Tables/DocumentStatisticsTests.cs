using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentStatisticsTests {
    [Fact]
    public async Task EveryStandingObjectAndLiveBlockMemberCountsOnItsOwnLayerAndNothingDeletedDoes() {
        Seq<ObjectMode> modes = [ObjectMode.Normal, ObjectMode.Normal, ObjectMode.Normal, ObjectMode.Locked, ObjectMode.Locked, ObjectMode.Hidden];
        using Point mark = new(Point3d.Origin);
        (DocumentStatistics report, Guid bracing, Guid current) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from structure in Layers.Table.Put(doc, "Structure", [])
            from bracing in Layers.Table.Put(doc, "Structure::Bracing", [])
            from added in modes.MapM(mode => use(() => new ObjectAttributes { LayerIndex = bracing.Index, Mode = mode })
                .Map(attributes => doc.Objects.AddPoint(Point3d.Origin, attributes)))
            from removed in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from deleted in Calls.Accepted(() => doc.Objects.Delete(removed, quiet: true))
            from live in Definitions.Add(doc, new DefinitionMetadata("Live"), Point3d.Origin, [new GeometryPair(mark, None)])
            from gone in Definitions.Add(doc, new DefinitionMetadata("Gone"), Point3d.Origin, [new GeometryPair(mark, None)])
            from dropped in Definitions.Remove(doc, gone, Prune.Delete)
            from reading in DocumentStatistics.Read(doc)
            select (reading, bracing.Id, doc.Layers.CurrentLayer.Id)));

        Assert.Equal((7, 3, 2, 1), (report.ObjectCount, report.Modes[ObjectMode.Normal], report.Modes[ObjectMode.Locked], report.Modes[ObjectMode.Hidden]));
        Assert.Equal(HashMap((bracing, 6), (current, 1)), report.LayerUsage);
    }
}
