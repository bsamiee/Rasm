using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;

namespace Rasm.Grasshopper.Parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ParameterValue {
    public static bool IsDriven(this AbstractParameter parameter)
        => parameter.Inputs.Count > 0 || parameter.ExpressionEnabled || !parameter.Modifiers.IsEmpty;

    public static Fin<Unit> Edit<T>(Parameter<T> parameter, Func<Tree<T>, Fin<Tree<T>>> change, VerbNoun name, Guid gesture = default) where T : notnull
        => from writable in Fault.Unless(!parameter.IsDriven(), RhinoReason.Unwritable, parameter.Nomen.Name)
           let document = parameter.Document
           let before = parameter.PersistentData
           from after in Try.lift(() => change(before)).Run()
           from current in Fault.Unless(ReferenceEquals(document, parameter.Document)
               && ReferenceEquals(before, parameter.PersistentData) && !parameter.IsDriven(), RhinoReason.Declined, parameter.InstanceId)
           select ReferenceEquals(before, after) ? unit : fun(() => {
               parameter.AddUndoRecord(name, new PersistentDataAction(parameter, gesture));
               parameter.PersistentData = after;
               Solutions.Schedule(parameter);
           })();

    public static Fin<Unit> Edit<T>(Parameter<T> parameter, Tree<T> expected, Site site,
        Func<Option<Pear<T>>, Fin<Option<Pear<T>>>> change, VerbNoun name, Guid gesture = default) where T : notnull
        => Edit(parameter, tree =>
            from current in Fault.Unless(ReferenceEquals(tree, expected), RhinoReason.Declined, site)
            from exists in Fault.Unless(tree.IsCoincidentWith(site), RhinoReason.Missing, site)
            let before = Optional(tree.Pears[site])
            from writable in Fault.Unless(!before.Exists(static pear => pear.Meta.HasReferenceId()), RhinoReason.Unwritable, site)
            from after in change(before)
            select ReferenceEquals(before.ValueUnsafe(), after.ValueUnsafe()) ? tree : tree.WithSite(site, after.ValueUnsafe()),
            name, gesture);

    public static Fin<Pear<T>> Parse<T>(ITypeAssistant<T> assistant, string text, Pear<T> before, string? constructor = null) where T : notnull
        => assistant.Parse(constructor, text, before) switch {
            { Success: true, Value: var value } => assistant.Test(value, out string reason)
                ? assistant.Same(before.Item, value) ? before : before.WithItem(value)
                : Fault.Of(RhinoReason.Invalid, text, inner: Optional(reason).Map(static message => Error.New(message))),
            var parsed => Fault.Of(RhinoReason.Unreadable, text, inner: Error.New(parsed.Error)),
        };
}
