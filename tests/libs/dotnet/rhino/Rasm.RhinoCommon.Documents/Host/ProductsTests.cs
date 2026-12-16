using Rasm.RhinoCommon.Documents.Host;
#if !WINDOWS
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.History;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
#endif
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Host;

public sealed class ProductsTests {
#if !WINDOWS
    private readonly Fixtures _fixtures;

    public ProductsTests(Fixtures fixtures) => _fixtures = fixtures;
#endif

    [Fact]
    public async Task AHeadlessScriptCannotFallThroughToTheActiveWindow()
        => await Expect.FailReasonAsync(RhinoHost.Headless(static doc => Products.Script(doc, "_Line 0,0,0 10,0,0")), RhinoReason.Unsupported);

#if !WINDOWS
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    [SupportedOSPlatform("macos")]
    public async Task TransformingAHistoryChildCountsOneBreakUntilTheCountIsConsumed() {
        RhinoDoc doc = await _fixtures.TakeAsync(RhinoHost.Document);
        (int observed, int consumed, int remaining) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from cleared in Histories.Broken(BrokenCount.Zeroed)
            from line in use(static () => new LineCurve(Point3d.Origin, new Point3d(4, 0, 0)))
            from curve in IO.lift(() => doc.Objects.AddCurve(line))
            from deselected in IO.lift(() => doc.Objects.UnselectAll())
            from selected in Products.Accepted(() => doc.Objects.Select(curve))
            from recording in Products.Changed(static () => HistorySettings.RecordNextCommand, static next => HistorySettings.RecordNextCommand = next, true)
            let next = RhinoObject.NextRuntimeSerialNumber
            from extruded in Products.Script(doc, "_-ExtrudeCrv 5")
            let child = Assert.Single(doc.Objects.AllObjectsSince(next - 1), static row => row.HasHistoryRecord())
            from moved in Products.Accepted(() => doc.Objects.Transform(child.Id, Transform.Translation(0, 0, 1), true) != Guid.Empty)
            from kept in Histories.Broken(BrokenCount.Kept)
            from taken in Histories.Broken(BrokenCount.Zeroed)
            from left in Histories.Broken(BrokenCount.Kept)
            select (kept, taken, left)));
        Assert.Equal((1, 1, 0), (observed, consumed, remaining));
    }
#endif
}
