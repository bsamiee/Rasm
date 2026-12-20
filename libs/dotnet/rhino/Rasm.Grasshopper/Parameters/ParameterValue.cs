using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IDeclaredParameter : IDragAware {
    public bool CanDrag { get; }

    public bool HasActiveModifiers { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ParameterValue {
    public static bool IsDriven(this AbstractParameter parameter)
        => parameter.Inputs.Count > 0 || parameter.ExpressionEnabled || !parameter.Modifiers.IsEmpty
            || parameter is IDeclaredParameter { HasActiveModifiers: true };

    public static Fin<Unit> Edit<T>(Parameter<T> parameter, Func<Tree<T>, Fin<Tree<T>>> change, VerbNoun name, Guid gesture = default) where T : notnull
        => Edited(parameter, change, name, gesture).Map(static _ => unit);

    public static Fin<Unit> Edit<T>(Parameter<T> parameter, Tree<T> expected, Site site,
        Func<Option<Pear<T>>, Fin<Option<Pear<T>>>> change, VerbNoun name, Guid gesture = default) where T : notnull
        => Edited(parameter, SiteChange(expected, site, change), name, gesture).Map(static _ => unit);

    public static IO<bool> Apply<T>(Parameter<T> parameter, Func<Tree<T>, Fin<Tree<T>>> change, VerbNoun name, Guid gesture = default) where T : notnull
        => IO.lift(() => Edited(parameter, change, name, gesture)).OnMainThread;

    public static IO<bool> Apply<T>(Parameter<T> parameter, Tree<T> expected, Site site,
        Func<Option<Pear<T>>, Fin<Option<Pear<T>>>> change, VerbNoun name, Guid gesture = default) where T : notnull
        => IO.lift(() => Edited(parameter, SiteChange(expected, site, change), name, gesture)).OnMainThread;

    public static Fin<Pear<T>> Parse<T>(string text, Pear<T> before, string? constructor = null) where T : notnull
        => Conversions.Required(TypeAssistantServer.Find<T>(), subject: typeof(T))
            .Bind(assistant => Parse(assistant, text, before, constructor));

    public static Fin<Pear<T>> Parse<T>(ITypeAssistant<T> assistant, string text, Pear<T> before, string? constructor = null) where T : notnull
        => assistant.Parse(constructor, text, before) switch {
            { Success: true, Value: { } value } => assistant.Test(value, out string reason)
                ? assistant.Same(before.Item, value) ? before : before.WithItem(value)
                : Fault.Of(RhinoReason.Invalid, text, inner: Conversions.Present(reason).Map(static message => Error.New(message))),
            var parsed => Fault.Of(RhinoReason.Unreadable, text, inner: Conversions.Present(parsed.Error).Map(static message => Error.New(message))),
        };

    private static Fin<bool> Edited<T>(Parameter<T> parameter, Func<Tree<T>, Fin<Tree<T>>> change, VerbNoun name, Guid gesture) where T : notnull
        => from writable in Fault.Unless(!parameter.IsDriven(), RhinoReason.Unwritable, parameter.Nomen.Name)
           let document = parameter.Document
           let before = parameter.PersistentData
           from after in Try.lift(() => change(before)).Run()
           from current in Fault.Unless(ReferenceEquals(document, parameter.Document)
               && ReferenceEquals(before, parameter.PersistentData) && !parameter.IsDriven(), RhinoReason.Declined, parameter.InstanceId)
           select !ReferenceEquals(before, after) && fun(() => {
               parameter.AddUndoRecord(name, new PersistentDataAction(parameter, gesture));
               parameter.PersistentData = after;
               Solutions.Schedule(parameter);
               return true;
           })();

    private static Func<Tree<T>, Fin<Tree<T>>> SiteChange<T>(Tree<T> expected, Site site, Func<Option<Pear<T>>, Fin<Option<Pear<T>>>> change) where T : notnull
        => tree =>
            from current in Fault.Unless(ReferenceEquals(tree, expected), RhinoReason.Declined, site)
            from exists in Fault.Unless(tree.IsCoincidentWith(site), RhinoReason.Missing, site)
            let before = Optional(tree.Pears[site])
            from writable in Fault.Unless(!before.Exists(static pear => pear.Meta.HasReferenceId()), RhinoReason.Unwritable, site)
            from after in change(before)
            select ReferenceEquals(before.ValueUnsafe(), after.ValueUnsafe()) ? tree : tree.WithSite(site, after.ValueUnsafe());
}
