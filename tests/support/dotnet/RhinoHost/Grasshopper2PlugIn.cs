using Microsoft.VisualStudio.Threading;
using Rasm.Traversals;
using Xunit;
using Xunit.v3;

namespace Rasm.RhinoCommon.Host;

[CollectionDefinition]
public sealed class Grasshopper2PlugIn : ICollectionFixture<Grasshopper2PlugIn>, INotifyTestLifecycleAsync {
    private readonly AsyncLazy<Unit> _startup = new(StartAsync);

    public ValueTask OnTestStartingAsync(IXunitTest test) => new(_startup.GetValueAsync());

    public ValueTask OnTestFinishedAsync(IXunitTest test) => ValueTask.CompletedTask;

    private static async Task<Unit> StartAsync()
        => (await RhinoHost.RunSafeAsync(GrasshopperHost.Loaded.Ensuring(
            RhinoFaults.Current.Checked("while loading Grasshopper 2", static line => TestContext.Current.TestOutputHelper?.WriteLine(line))))
            .ConfigureAwait(false)).IfFail(static error => {
                Exception failure = error.ToException();
                TestContext.Current.TestOutputHelper?.WriteLine(failure.ToString());
                throw failure;
            });
}
