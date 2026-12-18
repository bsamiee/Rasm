using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.RhinoCommon.Host;

[CollectionDefinition]
public sealed class Grasshopper2PlugIn : ICollectionFixture<Grasshopper2PlugIn>, IAsyncLifetime {
    public async ValueTask InitializeAsync()
        => _ = (await RhinoHost.RunSafeAsync(Calls.Each([
            GrasshopperHost.Loaded,
            RhinoFaults.Current.Checked("while loading Grasshopper 2", static line => TestContext.Current.SendDiagnosticMessage(line)),
        ])).ConfigureAwait(false)).IfFail(static error => throw error.ToException());

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}
