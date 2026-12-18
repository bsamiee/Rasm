using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Commands;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Commands;

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class CommandTests(Fixtures fixtures) {
    [Fact]
    public async Task ANestedProxyFinishesInTheSameCommandAndPropagatesItsFailureToTheCaller() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Error declined = Fault.Of(RhinoReason.Declined, doc.RuntimeSerialNumber);
        Atom<int> calls = Atom(0);
        IO<Unit> command =
            IO.lift(Command.GetCommandStack).Bind(stack => ActiveCommands.RunProxyCommand(doc,
                IO.lift(() => {
                    Assert.True(Command.InCommand());
                    Assert.NotEmpty(stack);
                    Assert.Equal(stack, Command.GetCommandStack());
                    Assert.Equal(1, calls.Swap(static count => count + 1));
                }) >> IO.fail<Unit>(declined)));

        Fin<Unit> completed = await RhinoHost.RunSafeAsync(RhinoHost.Native(ActiveCommands.RunProxyCommand(doc, command)));

        Assert.Equal(declined, completed.RequireFailure());
        completed.IfFail(_ => Assert.Equal(1, calls.Value));
        Assert.False(await RhinoHost.RunAsync(IO.lift(Command.InCommand).OnMainThread));
    }
}
