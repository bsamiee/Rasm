using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CallsTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AHeadlessScriptCannotWriteToAnotherDocument() {
        RhinoDoc viewed = await fixtures.TakeAsync(RhinoHost.Document);
        var (before, result, after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            var snapshot = IO.lift<(int Headless, int Viewed, (uint Serial, int Objects)? Active)>(
                () => (doc.Objects.Count, viewed.Objects.Count,
                    RhinoDoc.ActiveDoc is { } current ? (current.RuntimeSerialNumber, current.Objects.Count) : null)).OnMainThread;
            return from initial in snapshot
                   from refused in Calls.Script(doc, "_Line 0,0,0 10,0,0").Try().Run().As()
                   from idle in MainLoop.Turn
                   from final in snapshot
                   select (initial, refused, final);
        }));

        Expect.FailedReason(result, RhinoReason.Unsupported);
        Assert.Equal(before, after);
    }

    [Fact]
    public async Task AClosedDocumentReturnsItsSerialAsTheMissingScriptTarget() {
        var (closed, serial) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc => IO.lift(() => (doc, doc.RuntimeSerialNumber))));
        Fin<RhinoDoc> result = await RhinoHost.RunSafeAsync(IO.lift(() => Calls.Scripted(closed)).OnMainThread);

        Assert.Equal(serial, Assert.IsType<uint>(Expect.FailedReason(result, RhinoReason.Missing).Subject));
    }
}
