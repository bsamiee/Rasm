using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Host;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class PythonEngine : ICollectionFixture<PythonEngine>, IAsyncLifetime {
    private static readonly Guid s_ironPython = new(0x814d908a, 0xe25c, 0x493d, 0x97, 0xe9, 0xee, 0x38, 0x61, 0x95, 0x7f, 0x49);

    public async ValueTask InitializeAsync()
        => _ = await RhinoHost.RunAsync(
            (IO.lift(EnsureRegistered).OnMainThread
                >> RhinoHost.Headless(static doc => IO.lift(() => EvaluateField(doc))))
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
        return !File.Exists(path) ? Fault.Of(RhinoReason.Missing, (IronPython: s_ironPython, path, RhinoApp.Version)) : PlugIn.LoadPlugIn(path, out _) switch {
            LoadPlugInResult.Success or LoadPlugInResult.SuccessAlreadyLoaded =>
                Fault.Unless(PlugIn.PlugInExists(s_ironPython, out _, out _), RhinoReason.Mismatched, (path, Expected: s_ironPython)),
            var outcome => Fault.Of(RhinoReason.Declined, (path, outcome, RhinoApp.Version)),
        };
    }

    private static Fin<Unit> EvaluateField(RhinoDoc doc) {
        const string Key = nameof(PythonEngine);
        string expected = RhinoApp.Version.ToString();
        _ = doc.Strings.SetString(Key, expected);
        const string Formula = $"%<{nameof(TextFields.DocumentText)}(\"{Key}\")>%";
        bool evaluated = TextFields.TryFormat(Formula, doc, out string actual);
        return evaluated && string.Equals(expected, actual, StringComparison.Ordinal)
            ? unit
            : Fault.Of(evaluated ? RhinoReason.Mismatched : RhinoReason.Declined, (Field: Formula, expected, actual,
                PlugIn: PlugIn.PathFromId(s_ironPython), RhinoPlatform.Mode));
    }
}
