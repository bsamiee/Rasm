using Rasm.RhinoCommon.Documents.Host;
using Rhino.PlugIns;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Host;

[CollectionDefinition]
public sealed class PythonEngine : ICollectionFixture<PythonEngine>, IAsyncLifetime {
    private const string Bundle = "RhinoDLR_Python.rhp";

    public async ValueTask InitializeAsync()
        => _ = await RhinoHost.RunAsync(Calls.Accepted(static () => PythonScript.Create() is not null
            || (OperatingSystem.IsMacOS()
                && (PlugIn.LoadPlugIn(Path.Combine(HostUtils.RhinoAssemblyDirectory, "ManagedPlugIns", Bundle, Bundle), out Guid _)
                    is LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded)
                && PythonScript.Create() is not null)).OnMainThread).ConfigureAwait(false);

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}
