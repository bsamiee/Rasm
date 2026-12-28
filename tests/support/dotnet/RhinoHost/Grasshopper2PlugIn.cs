using Microsoft.VisualStudio.Threading;
using Rasm.Traversals;
using Xunit;
using Xunit.v3;

[assembly: AssemblyFixture(typeof(Grasshopper2PlugIn))]

namespace Rasm.RhinoCommon.Host;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class Grasshopper2PlugIn : INotifyTestLifecycleAsync {
    private readonly AsyncLazy<Unit> _startup = new(StartAsync);

    public ValueTask OnTestStartingAsync(IXunitTest test) => new(_startup.GetValueAsync(CancellationToken.None));

    public ValueTask OnTestFinishedAsync(IXunitTest test) => ValueTask.CompletedTask;

    private static Task<Unit> StartAsync()
        => RhinoHost.RunAsync(GrasshopperHost.Loaded.Ensuring(
            RhinoProcess.Faults.Checked("while loading Grasshopper 2", static line => TestContext.Current.TestOutputHelper?.WriteLine(line)))
            .MapFail(static error => {
                TestContext.Current.TestOutputHelper?.WriteLine(error.ToException().ToString());
                return error;
            }));
}
