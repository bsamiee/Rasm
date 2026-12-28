using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rhino;
using Rhino.NodeInCode;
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
        => new Macro("ScriptEditor", [MacroStep.Word("Run"), path.To()]) { Entry = MacroEntry.Input, Scripted = true }.Run(doc);

    extension(ComponentFunctionInfo node) {
        public IO<(Seq<(string Name, Option<object> Value)> Outputs, Seq<string> Warnings)> Evaluated(Seq<Option<object>> inputs, bool keepTree = false)
            => IO.lift(() =>
                from fitted in Fault.Unless(inputs.Count <= node.InputNames.Count, RhinoReason.OutOfRange, (node.ComponentGuid, inputs.Count, node.InputNames.Count))
                from arguments in toSeq(node.InputNames).Map((name, index) => (Name: name, Index: index, Value: inputs.At(index).Flatten()))
                    .Traverse(input => Fault.Unless(input.Value.IsSome || node.InputsOptional.ElementAtOrDefault(input.Index),
                        RhinoReason.Missing, (node.ComponentGuid, input.Name), input.Index).Map(_ => input.Value)).As()
                from results in Results(node, arguments, keepTree)
                select results);
    }

    private static Fin<(Seq<(string Name, Option<object> Value)> Outputs, Seq<string> Warnings)> Results(ComponentFunctionInfo node, Seq<Option<object>> arguments, bool keepTree) {
        object?[]? values = node.Evaluate(arguments.Map(static argument => argument.ValueUnsafe()).ToArray(), keepTree, out string[]? messages);
        Seq<string> warnings = Conversions.Rows(messages).Filter(static warning => !string.IsNullOrWhiteSpace(warning)).Strict();
        return from outputs in Optional(values).ToFin(warnings.IsEmpty
                   ? Fault.Of(RhinoReason.Declined, node.ComponentGuid)
                   : Fault.Of(RhinoReason.Declined, node.ComponentGuid, inner: Error.Many(warnings.Map(Error.New))))
               from count in Fault.Unless(outputs.Length == node.OutputNames.Count, RhinoReason.Mismatched, (node.ComponentGuid, outputs.Length, node.OutputNames.Count))
               select (toSeq(node.OutputNames.Zip(outputs, static (name, value) => (Name: name, Value: Optional(value)))).Strict(), warnings);
    }
}
