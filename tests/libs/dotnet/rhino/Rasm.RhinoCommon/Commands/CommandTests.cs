using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Commands;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class CommandTests(Fixtures fixtures) {
    [Fact]
    public async Task ANestedProxyRunsInTheSameCommandAndItsFailureReachesTheCaller() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Error declined = Fault.Of(RhinoReason.Declined, doc.RuntimeSerialNumber);
        IO<Unit> nested = IO.lift(Command.GetCommandStack).Bind(stack => RhinoCommands.RunProxyCommand(doc, IO.lift(() => {
            Assert.NotEmpty(stack);
            Assert.Equal(stack, Command.GetCommandStack());
        }) >> IO.fail<Unit>(declined)));

        Assert.Equal(declined, await RhinoHost.Native(RhinoCommands.RunProxyCommand(doc, nested)).RequireFailureAsync());
        Assert.False(await RhinoHost.RunAsync(IO.lift(Command.InCommand).OnMainThread));
    }
}
