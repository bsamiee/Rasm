using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Scripts {
    public static IO<T> Python<T>(RhinoDoc doc, HashMap<string, object?> variables, Func<PythonScript, IO<T>> call)
        => (from open in CommandInvocation.OpenDocument(doc, includeHeadless: true)
            from named in IO.lift(variables.Keys.ToSeq().Traverse(static name => Fault.Unless(!string.IsNullOrWhiteSpace(name), RhinoReason.Unqualified, name)).As())
            from engine in Calls.Of(PythonScript.Create)
            from result in (IO.lift(() => {
                engine.SetupScriptContext(open);
                variables.Iter(engine.SetVariable);
            }) >> IO.lift(() => call(engine)).Flatten())
                | @catch(static error => error.IsExceptional && !error.Is(Errors.Cancelled),
                    error => IO.fail<T>(Fault.Of(RhinoReason.Raised, engine.GetStackTraceFromException(error.ToException()), inner: error)))
            select result).OnMainThread;

    public static IO<Unit> RunFile(RhinoDoc doc, FilePath path)
        => new Macro("ScriptEditor", [ScriptWord.Create("Run"), path.To()]) { Entry = MacroEntry.Input, Scripted = true }.Run(doc);
}
