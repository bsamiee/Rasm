using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Host;

[CollectionDefinition]
public sealed class PythonEngine : ICollectionFixture<PythonEngine>, IAsyncLifetime {
    private static readonly Guid s_ironPython = new("814d908a-e25c-493d-97e9-ee3861957f49");

    public async ValueTask InitializeAsync()
        => _ = await RhinoHost.RunAsync(
            (IO.lift<Unit>(EnsureRegistered).OnMainThread
                >> RhinoHost.Headless(static doc => IO.lift<Unit>(() => EvaluateField(doc))))
            .Ensuring(RhinoFaults.Current.Checked("while initializing text-field evaluation", static line => TestContext.Current.SendDiagnosticMessage(line))))
            .ConfigureAwait(false);

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;

    private static Fin<Unit> EnsureRegistered()
        => (PlugIn.PlugInExists(s_ironPython, out _, out _), OperatingSystem.IsMacOS()) switch {
            (true, _) => unit,
            (false, true) => RegisterBundledProvider(),
            (false, false) => Fault.Of(RhinoReason.Missing, (IronPython: s_ironPython, RhinoApp.Version)),
        };

    private static Fin<Unit> RegisterBundledProvider() {
        const string Bundle = "RhinoDLR_Python.rhp";
        string path = Path.Combine(HostUtils.RhinoAssemblyDirectory, "ManagedPlugIns", Bundle, Bundle);
        return File.Exists(path) switch {
            false => Fault.Of(RhinoReason.Missing, (IronPython: s_ironPython, path, RhinoApp.Version)),
            true => PlugIn.LoadPlugIn(path, out Guid id) switch {
                LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded =>
                    Fault.Unless(id == s_ironPython, RhinoReason.Mismatched, (path, Expected: s_ironPython, Actual: id)),
                var outcome => Fault.Of(RhinoReason.Declined, (path, outcome, RhinoApp.Version)),
            },
        };
    }

    private static Fin<Unit> EvaluateField(RhinoDoc doc) {
        string key = nameof(PythonEngine);
        string expected = RhinoApp.Version.ToString();
        _ = doc.Strings.SetString(key, expected);
        string formula = $"%<{nameof(TextFields.DocumentText)}(\"{key}\")>%";
        bool evaluated = TextFields.TryFormat(formula, doc, out string actual);
        return evaluated && string.Equals(expected, actual, StringComparison.Ordinal)
            ? unit
            : Fault.Of(evaluated ? RhinoReason.Mismatched : RhinoReason.Declined, (Field: formula, Expected: expected, Actual: actual,
                PlugIn: PlugIn.PathFromId(s_ironPython), Mode: RhinoPlatform.Mode));
    }
}
