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
    public async Task AHeadlessScriptCannotWriteToTheDocumentInFront() {
        RhinoDoc viewed = await fixtures.TakeAsync(RhinoHost.Document);
        (Fin<Unit> result, int inFront, int headless) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from result in Calls.Script(doc, "_Line 0,0,0 10,0,0").Try().Run().As()
            from idle in MainLoop.Turn
            select (result, viewed.Objects.Count, doc.Objects.Count)));
        Expect.FailedReason(result, RhinoReason.Unsupported);
        Assert.Equal((0, 0), (inFront, headless));
    }

    [Fact]
    public async Task AClosedDocumentTakesNoScript() {
        RhinoDoc closed = await RhinoHost.RunAsync(RhinoHost.Headless(static doc => IO.pure(doc)));
        await Expect.FailReasonAsync(Calls.Script(closed, "_Line 0,0,0 10,0,0"), RhinoReason.Missing);
    }

    [Fact]
    public async Task ARefusedCallIsNamedByTheRhinoCallItMade() {
        Fin<Layer> result = await RhinoHost.RunSafeAsync(RhinoHost.Headless(static doc => Calls.Of(() => doc.Layers.FindName("Vault"))));
        Assert.Equal("doc.Layers.FindName(\"Vault\")", Assert.IsType<HostCall>(Expect.FailedReason(result, RhinoReason.Missing).Subject).ToString());
    }
}
