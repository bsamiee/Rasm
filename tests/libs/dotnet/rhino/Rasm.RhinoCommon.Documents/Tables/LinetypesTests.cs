using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LinetypesTests {
    [Fact]
    public async Task ARefusedCurrentLinetypeLeavesThePreviousPatternSourceAndScaleIntact() {
        (Fin<Unit> outcome, bool unchanged) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from line in use(static () => new Linetype { Name = "Broken line" })
            from segments in Calls.Accepted(() => line.SetSegments([3d, -1d]))
            let index = doc.Linetypes.Add(line)
            from current in Calls.Accepted(() => doc.Linetypes.SetCurrentLinetypeIndex(index, quiet: true))
            let source = doc.Linetypes.CurrentLinetypeSource
            let scale = doc.Linetypes.LinetypeScale
            from result in Linetypes.WriteTable(doc, new LinetypeTableState(new ComponentRef<Linetype>(Linetype.Continuous.Index), scale * 2)).Try().Run().As()
            select (result, (index, source, scale) == (doc.Linetypes.CurrentLinetypeIndex, doc.Linetypes.CurrentLinetypeSource, doc.Linetypes.LinetypeScale))));

        Expect.FailedReason(outcome, RhinoReason.Missing);
        Assert.True(unchanged);
    }

    [Fact]
    public async Task RemovingATaperWaistKeepsBothEndpointWidths() {
        Point2d[] points = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from pattern in use(static () => new Linetype { Name = "Tapered boundary" })
            from segments in Calls.Accepted(() => pattern.SetSegments([5d, -2d]))
            from tapered in IO.lift(() => pattern.SetTaper(1d, new Point2d(0.5d, 0.75d), 0.25d))
            let index = doc.Linetypes.Add(pattern)
            from changed in Linetypes.Table.Put(doc, index, [Linetypes.SetTaper([new Point2d(0d, 1d), new Point2d(1d, 0.25d)])])
            select Assert.IsType<Linetype>(doc.Linetypes.FindIndex(index)).GetTaperPoints()));

        Assert.Equal([new Point2d(0d, 1d), new Point2d(1d, 0.25d)], points);
    }
}
