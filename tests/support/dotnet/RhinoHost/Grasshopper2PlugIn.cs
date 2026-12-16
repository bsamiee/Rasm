using Xunit;

namespace Rasm.RhinoCommon.Host;

[CollectionDefinition]
public sealed class Grasshopper2PlugIn : ICollectionFixture<Grasshopper2PlugIn>, IAsyncLifetime {
    public async ValueTask InitializeAsync() => _ = await RhinoHost.RunAsync(GrasshopperHost.Loaded).ConfigureAwait(false);

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}
