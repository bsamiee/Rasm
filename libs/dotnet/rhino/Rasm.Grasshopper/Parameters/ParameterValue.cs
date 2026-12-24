using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Undo;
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
    public static bool IsDriven(this IParameter parameter)
        => parameter.Inputs.Count > 0 || !parameter.Modifiers.IsEmpty
            || (parameter is AbstractParameter { ExpressionEnabled: true, ExpressionText: var expression } && !string.IsNullOrWhiteSpace(expression))
            || parameter is IDeclaredParameter { HasActiveModifiers: true };

    public static Fin<Unit> Edit<T>(IParameter<T> parameter, Func<Tree<T>, Fin<Tree<T>>> change, VerbNoun name, Guid gesture = default) where T : notnull
        => Session.Run(Apply(parameter, change, name, gesture)).Map(static _ => unit);

    public static Fin<Unit> Edit<T>(IParameter<T> parameter, Tree<T> expected, Site site,
        Func<Option<Pear<T>>, Fin<Option<Pear<T>>>> change, VerbNoun name, Guid gesture = default) where T : notnull
        => Edit(parameter, SiteChange(expected, site, change), name, gesture);

    public static IO<bool> Apply<T>(IParameter<T> parameter, Func<Tree<T>, Fin<Tree<T>>> change, VerbNoun name, Guid gesture = default) where T : notnull
        => IO.lift(() => parameter.Document is { } document
            ? DocumentEdit.Apply(document, name, () => DocumentEdit.Assign.Updated(parameter, change, gesture)).Map(static applied => applied.ActionCount > 0)
            : IO.lift(() =>
                from ready in Fault.Unless(!parameter.IsDriven(), RhinoReason.Unwritable, parameter.InstanceId)
                let before = parameter.PersistentData
                from after in change(before)
                from current in Fault.Unless(parameter.Document is null && ReferenceEquals(before, parameter.PersistentData)
                    && !parameter.IsDriven(), RhinoReason.Declined, parameter.InstanceId)
                let changed = Conversions.Present(!ReferenceEquals(before, after), after)
                select changed.Iter(value => parameter.PersistentData = value).Return(changed.IsSome))).Flatten().OnMainThread;

    public static IO<bool> Apply<T>(IParameter<T> parameter, Tree<T> expected, Site site,
        Func<Option<Pear<T>>, Fin<Option<Pear<T>>>> change, VerbNoun name, Guid gesture = default) where T : notnull
        => Apply(parameter, SiteChange(expected, site, change), name, gesture);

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

    private static Func<Tree<T>, Fin<Tree<T>>> SiteChange<T>(Tree<T> expected, Site site, Func<Option<Pear<T>>, Fin<Option<Pear<T>>>> change) where T : notnull
        => tree =>
            from current in Fault.Unless(ReferenceEquals(tree, expected), RhinoReason.Declined, site)
            from exists in Fault.Unless(tree.IsCoincidentWith(site), RhinoReason.Missing, site)
            let before = Optional(tree.Pears[site])
            from writable in Fault.Unless(!before.Exists(static pear => pear.Meta.HasReferenceId()), RhinoReason.Unwritable, site)
            from after in change(before)
            select ReferenceEquals(before.ValueUnsafe(), after.ValueUnsafe()) ? tree : tree.WithSite(site, after.ValueUnsafe());
}
