using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.PlugIns;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Host;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class PythonEngine : ICollectionFixture<PythonEngine>, IAsyncLifetime {
    private static readonly Guid s_ironPython = new(0x814d908a, 0xe25c, 0x493d, 0x97, 0xe9, 0xee, 0x38, 0x61, 0x95, 0x7f, 0x49);

    public async ValueTask InitializeAsync()
        => _ = await RhinoHost.RunAsync(IO.lift(Registered).OnMainThread
            .Ensuring(RhinoFaults.Checked("while loading IronPython for text fields", static line => TestContext.Current.SendDiagnosticMessage(line))))
            .ConfigureAwait(false);

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;

    private static Fin<Unit> Registered() {
        const string Bundle = "RhinoDLR_Python.rhp";
        string path = Path.Join(HostUtils.RhinoAssemblyDirectory, "ManagedPlugIns", Bundle, Bundle);
        return Fault.Unless(
            PlugIn.PlugInExists(s_ironPython, out _, out _) || PlugIn.LoadPlugIn(path, out _) is LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded,
            RhinoReason.Declined, path);
    }
}
