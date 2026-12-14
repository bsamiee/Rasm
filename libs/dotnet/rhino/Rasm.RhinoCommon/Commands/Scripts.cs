using System.Buffers;
using System.Globalization;
using Rasm.RhinoCommon.Document.Files;
using Rhino;
using Rhino.NodeInCode;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Scripts {

    // --- [MACROS]

    private static readonly SearchValues<char> s_unquotable = SearchValues.Create("\"\r\n\0");

    public static Fin<string> Quoted(FormattableString macro)
        => toSeq(macro.GetArguments()).Map(static value => $"{value}")
            .Traverse(static value => Fault.Unless(value.Length > 0 && !value.AsSpan().ContainsAny(s_unquotable), RhinoReason.Unqualified, value).Map(_ => $"\"{value}\"")).As()
            .Map(values => string.Format(CultureInfo.InvariantCulture, macro.Format, [.. values]));

    // --- [PYTHON]

    public static IO<T> Python<T>(RhinoDoc doc, HashMap<string, object?> variables, Func<PythonScript, IO<T>> call)
        => from engine in Products.Of(static () => PythonScript.Create())
           from configured in IO.lift(() => engine.SetupScriptContext(doc))
           from bound in IO.lift(() => variables.Iter(engine.SetVariable))
           from value in call(engine) | @catch(static error => error.IsExceptional, error => IO.fail<T>(Fault.Of(RhinoReason.Raised, engine.GetStackTraceFromException(error.ToException()), inner: error)))
           select value;

    // --- [RHINOCODE]

    public static IO<Unit> RunFile(RhinoDoc doc, InputPath path)
        => IO.lift(Quoted($"_-ScriptEditor _Run {path}")).Bind(macro => Documents.RunScript(doc, macro, echo: false, display: None));

    // --- [NODES]

    public static IO<(HashMap<string, Option<object>> Outputs, Seq<string> Warnings)> Evaluate(ComponentFunctionInfo node, Seq<Option<object>> inputs, bool keepTree)
        => IO.lift(() => Conversions.Required(node.Evaluate(inputs.Map(static input => input.ValueUnsafe()), keepTree, out string[] warnings)).Map(values => (
            toHashMap(toSeq(node.OutputNames).Zip(toSeq(values), static (name, value) => (name, Optional(value)))),
            Conversions.Rows(warnings))));
}
