using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LinetypesTests {
    public static TheoryData<LinetypeRef, RhinoReason> RefusedPatterns
        => new() {
            { BuiltInLinetype.ByLayer, RhinoReason.Declined },
            { BuiltInLinetype.ByParent, RhinoReason.Declined },
            { new ComponentRef<Linetype>(Linetype.Continuous.Index), RhinoReason.Missing },
        };

    [Theory]
    [MemberData(nameof(RefusedPatterns), DisableDiscoveryEnumeration = true)]
    public async Task ARefusedCurrentLinetypeLeavesThePreviousPatternSourceAndScaleIntact(LinetypeRef proposed, RhinoReason reason) {
        (Fin<Unit> outcome, (int Pattern, ObjectLinetypeSource Source, double Scale) before, (int Pattern, ObjectLinetypeSource Source, double Scale) after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            IO<(int Pattern, ObjectLinetypeSource Source, double Scale)> held = IO.lift(() => (doc.Linetypes.CurrentLinetypeIndex, doc.Linetypes.CurrentLinetypeSource, doc.Linetypes.LinetypeScale));
            return from broken in Calls.Accepted(() => doc.Linetypes.SetCurrentLinetypeIndex(doc.Linetypes.Add("Broken line", [3d, -1d]), quiet: true))
                   from before in held
                   from result in Linetypes.WriteTable(doc, new LinetypeTableState(proposed, ObjectLinetypeSource.LinetypeFromObject, before.Scale * 2d)).Try().Run().As()
                   from after in held
                   select (result, before, after);
        }));

        Expect.FailedReason(outcome, reason);
        Assert.Equal(before, after);
    }

    [Fact]
    public async Task ATaperWithoutAWaistReplacesTheOneThatHadIt() {
        Point2d[] points = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from line in Linetypes.Table.Put(doc, "Tapered boundary", [
                Step.Of<Linetype>(static row => row.SetSegments([5d, -2d])),
                Linetypes.SetTaper([new Point2d(0d, 1d), new Point2d(0.5d, 0.75d), new Point2d(1d, 0.25d)]),
            ])
            from changed in Linetypes.Table.Put(doc, line.Id, [Linetypes.SetTaper([new Point2d(0d, 1d), new Point2d(1d, 0.25d)])])
            select Assert.IsType<Linetype>(doc.Linetypes.FindIndex(line.Index)).GetTaperPoints()));

        Assert.Equal([new Point2d(0d, 1d), new Point2d(1d, 0.25d)], points);
    }
}
