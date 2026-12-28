using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PluginShellTests {
    [Fact]
    public Task ARefusedOrThrowingDeclarationIsNamedByItsTypeAndTheOthersStillRegister()
        => RhinoHost.RunAsync(IO.lift(static () => {
            InvalidOperationException thrown = new("Host construction failed");
            Seq<Fin<Type>> rows = PluginShell.Registered([
                new Hosted.Data(typeof(PlaneSurface), IO.fail<(Type Host, Guid Id)>(Error.New("The definition has no serialization identity")), static () => unit),
                new Hosted.Object(typeof(NurbsSurface), () => throw thrown),
                Hosting.Object<Subtraction>(),
            ]);
            Seq<Fault<RhinoReason>> refused = rows.Partition().Fails.Map(static error => Assert.IsType<Fault<RhinoReason>>(error)).Strict();
            Assert.All(refused, static fault => Assert.Equal(Some(RhinoReason.Declined), fault.Reason));
            Assert.Equal(Seq<object?>(typeof(PlaneSurface), typeof(NurbsSurface)), refused.Map(static fault => fault.Subject));
            Assert.Equal(Some<Exception>(thrown), refused[1].Inner.Map(static inner => inner.ToException()));
            Assert.Contains(Assert.IsType<Hosted.Object>(Hosting.Object<Subtraction>()).Host().Map(static made => made.Host), rows);
        }).OnMainThread);
}
