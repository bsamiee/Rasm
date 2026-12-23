using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class CommandTests(Fixtures fixtures) {
    [Fact]
    public async Task ANestedProxyFinishesInTheSameCommandAndPropagatesItsFailureToTheCaller() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Error declined = Fault.Of(RhinoReason.Declined, doc.RuntimeSerialNumber);
        Point3d marker = new(3d, 4d, 5d);
        IO<Unit> command = IO.lift(Command.GetCommandStack).Bind(stack => ActiveCommands.RunProxyCommand(doc,
            IO.lift(() => {
                Assert.NotEmpty(stack);
                Assert.Equal(stack, Command.GetCommandStack());
                Assert.NotEqual(Guid.Empty, doc.Objects.AddPoint(marker));
            }) >> IO.fail<Unit>(declined)));

        Fin<Unit> completed = await RhinoHost.RunSafeAsync(RhinoHost.Native(ActiveCommands.RunProxyCommand(doc, command)));

        Assert.Equal(declined, completed.RequireFailure());
        Assert.False(await RhinoHost.RunAsync(IO.lift(Command.InCommand).OnMainThread));
        Assert.Single(await RhinoHost.RunAsync(IO.lift(() => doc.Objects.GetObjectList(ObjectType.Point).OfType<PointObject>()
            .Where(point => point.PointGeometry.Location == marker).ToArray()).OnMainThread));
    }
}
