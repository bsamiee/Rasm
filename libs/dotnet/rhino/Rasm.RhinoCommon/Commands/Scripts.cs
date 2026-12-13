using Rasm.RhinoCommon.Document.Files;
using Rhino;
using Rhino.NodeInCode;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Scripts {

    // --- [PYTHON]

    public static IO<T> Python<T>(RhinoDoc doc, HashMap<string, object?> variables, Func<PythonScript, IO<T>> call)
        => from engine in Products.Of(static () => PythonScript.Create())
           from configured in IO.lift(() => engine.SetupScriptContext(doc))
           from bound in IO.lift(() => variables.Iter(engine.SetVariable))
           from value in call(engine) | @catch(static error => error.IsExceptional, error => IO.fail<T>(Fault.Of(RhinoReason.Raised, engine.GetStackTraceFromException(error.ToException()), inner: error)))
           select value;

    // --- [RHINOCODE]

    public static IO<Unit> RunFile(RhinoDoc doc, InputPath path)
        => Documents.RunScript(doc, $"""
            _-ScriptEditor _Run "{path}"
            """, echo: false, display: None);

    // --- [NODES]

    public static IO<(HashMap<string, Option<object>> Outputs, Seq<string> Warnings)> Evaluate(ComponentFunctionInfo node, Seq<Option<object>> inputs, bool keepTree)
        => IO.lift(() => Conversions.Required(node.Evaluate(inputs.Map(static input => input.ValueUnsafe()), keepTree, out string[] warnings)).Map(values => (
            toHashMap(toSeq(node.OutputNames).Zip(toSeq(values), static (name, value) => (name, Optional(value)))),
            Conversions.Rows(warnings))));
}
