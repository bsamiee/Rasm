using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.NodeInCode;

namespace Rasm.RhinoCommon.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ComponentFunctions {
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
