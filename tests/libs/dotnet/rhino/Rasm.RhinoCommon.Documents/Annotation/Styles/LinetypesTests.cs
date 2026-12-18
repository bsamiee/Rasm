using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Annotation.Styles;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LinetypesTests {

    // --- [CURRENT_PATTERN]

    public static TheoryData<LinetypeRef, RhinoReason> RefusedPatterns
        => new() {
            { new LinetypeRef.ByLayer(), RhinoReason.Declined },
            { new LinetypeRef.ByParent(), RhinoReason.Declined },
            { new LinetypeRef.Row(new ComponentRef<Linetype>.ByIndex(Linetype.Continuous.Index)), RhinoReason.Missing },
        };

    [Theory]
    [MemberData(nameof(RefusedPatterns), DisableDiscoveryEnumeration = true)]
    public async Task ARefusedCurrentLinetypeLeavesThePreviousPatternSourceAndScaleIntact(LinetypeRef proposed, RhinoReason reason) {
        (Fin<Unit> outcome, bool unchanged) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from line in use(static () => new Linetype { Name = "Broken line" })
            from segments in Calls.Accepted(() => line.SetSegments([3d, -1d]))
            let index = doc.Linetypes.Add(line)
            from current in Calls.Accepted(() => doc.Linetypes.SetCurrentLinetypeIndex(index, quiet: true))
            let source = doc.Linetypes.CurrentLinetypeSource
            let scale = doc.Linetypes.LinetypeScale
            from result in Linetypes.WriteTable(doc, new LinetypeTableState(proposed, ObjectLinetypeSource.LinetypeFromObject, scale * 2)).Try().Run().As()
            select (result, (index, source, scale) == (doc.Linetypes.CurrentLinetypeIndex, doc.Linetypes.CurrentLinetypeSource, doc.Linetypes.LinetypeScale))));

        Expect.FailedReason(outcome, reason);
        Assert.True(unchanged);
    }

    // --- [TAPER]

    [Fact]
    public async Task RemovingATaperWaistKeepsBothEndpointWidths() {
        const double Start = 1d;
        const double End = 0.25d;
        Point2d[] points = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from pattern in use(static () => new Linetype { Name = "Tapered boundary" })
            from segments in Calls.Accepted(() => pattern.SetSegments([5d, -2d]))
            from tapered in IO.lift(() => pattern.SetTaper(Start, new Point2d(0.5d, 0.75d), End))
            let index = doc.Linetypes.Add(pattern)
            from changed in Linetypes.Table.Put(doc, new ComponentRef<Linetype>.ByIndex(index), [Linetypes.SetTaper(Start, None, End)])
            select Assert.IsType<Linetype>(doc.Linetypes.FindIndex(index)).GetTaperPoints()));

        Assert.Equal([new Point2d(0d, Start), new Point2d(1d, End)], points);
    }
}
