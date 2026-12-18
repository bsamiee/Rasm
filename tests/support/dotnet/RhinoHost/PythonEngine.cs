using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Host;

[CollectionDefinition]
public sealed class PythonEngine : ICollectionFixture<PythonEngine>, IAsyncLifetime {
    public async ValueTask InitializeAsync()
        => _ = await RhinoHost.RunAsync(IO.lift<Unit>(Ready).OnMainThread).ConfigureAwait(false);

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;

    private static Fin<Unit> Ready()
        => (PythonScript.Create() switch {
            { } context => Fin.Succ(context),
            null when OperatingSystem.IsMacOS() => LoadBundle(),
            null => Fin.Fail<PythonScript>(Fault.Of(RhinoReason.Unavailable, (nameof(PythonScript.Create), RhinoApp.Version))),
        }).Bind(static context => context.EvaluateExpression(string.Empty, "True") switch {
            true => Fin.Succ(unit),
            var value => Fin.Fail<Unit>(Fault.Of(RhinoReason.Mismatched, (nameof(PythonScript.EvaluateExpression), Expected: true, Actual: value))),
        });

    private static Fin<PythonScript> LoadBundle() {
        const string Bundle = "RhinoDLR_Python.rhp";
        string path = Path.Combine(HostUtils.RhinoAssemblyDirectory, "ManagedPlugIns", Bundle, Bundle);
        LoadPlugInResult result = PlugIn.LoadPlugIn(path, out Guid plugin);
        return result switch {
            LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded =>
                Optional(PythonScript.Create()).ToFin(Fault.Of(RhinoReason.Unavailable, (nameof(PythonScript.Create), path, plugin))),
            _ => Fault.Of(RhinoReason.Declined, (path, result)),
        };
    }
}
