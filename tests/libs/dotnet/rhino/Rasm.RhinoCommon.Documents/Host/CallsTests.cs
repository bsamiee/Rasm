using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Host;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CallsTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AHeadlessScriptCannotWriteToAnotherDocument() {
        IO<(uint? Active, Seq<(uint Serial, int Objects)> Open)> snapshot = IO.lift(static () => (
            RhinoDoc.ActiveDoc?.RuntimeSerialNumber,
            toSeq(RhinoDoc.OpenDocuments(includeHeadless: true).OrderBy(static open => open.RuntimeSerialNumber)
                .Select(static open => (open.RuntimeSerialNumber, open.Objects.ObjectCount(new ObjectEnumeratorSettings())))).Strict())).OnMainThread;
        RhinoDoc viewed = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from before in snapshot
            from result in Calls.Script(doc, "_Line 0,0,0 10,0,0").Try().Run().As()
            from idle in MainLoop.Turn
            from after in snapshot
            from verified in IO.lift(() => {
                Expect.FailedReason(result, RhinoReason.Unsupported);
                Assert.Contains(before.Open, row => row.Serial == viewed.RuntimeSerialNumber);
                Assert.Contains(before.Open, row => row.Serial == doc.RuntimeSerialNumber);
                Assert.Equal(before, after);
            })
            select unit));
    }

    [Fact]
    public async Task AClosedDocumentReturnsItsSerialAsTheMissingScriptTarget() {
        RhinoDoc closed = await RhinoHost.RunAsync(RhinoHost.Headless(static doc => IO.pure(doc)));
        Fault<RhinoReason> missing = await Expect.FailReasonAsync(Calls.Script(closed, "_Line 0,0,0 10,0,0"), RhinoReason.Missing);
        Assert.Equal(closed.RuntimeSerialNumber, Assert.IsType<uint>(missing.Subject));
    }

    [Fact]
    public async Task ARefusedCallIsNamedByTheRhinoCallItMade() {
        Fin<Layer> result = await RhinoHost.RunSafeAsync(RhinoHost.Headless(static doc => Calls.Of(() => doc.Layers.FindName("Vault"))));
        Assert.Equal("doc.Layers.FindName(\"Vault\")", Assert.IsType<HostCall>(Expect.FailedReason(result, RhinoReason.Missing).Subject).ToString());
    }
}
