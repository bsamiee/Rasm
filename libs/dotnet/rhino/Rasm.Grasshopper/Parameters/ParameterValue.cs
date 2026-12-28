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

    public bool Shades { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ParameterValue {
    extension(IParameter parameter) {
        public bool IsDriven()
            => parameter.Inputs.Count > 0 || !parameter.Modifiers.IsEmpty
                || (parameter is AbstractParameter { ExpressionEnabled: true, ExpressionText: var expression } && !string.IsNullOrWhiteSpace(expression))
                || parameter is IDeclaredParameter { HasActiveModifiers: true };
    }

    extension<T>(IParameter<T> parameter) where T : notnull {
        public IO<bool> Edit(Func<Tree<T>, Fin<Tree<T>>> change, VerbNoun name, Guid gesture = default)
            => IO.lift(() => parameter.Document is { } document
                ? document.Edit(name, DocumentEdit.SetData(parameter, change, gesture)).Map(static edited => edited.ActionCount > 0)
                : IO.lift(() =>
                    from ready in Fault.Unless(!parameter.IsDriven(), RhinoReason.Unwritable, parameter.InstanceId)
                    let before = parameter.PersistentData
                    from after in change(before)
                    from current in Fault.Unless(parameter.Document is null && ReferenceEquals(before, parameter.PersistentData)
                        && !parameter.IsDriven(), RhinoReason.Declined, parameter.InstanceId)
                    let changed = Conversions.Present(!ReferenceEquals(before, after), after)
                    select changed.Iter(value => parameter.PersistentData = value).Return(changed.IsSome))).Flatten().OnMainThread;

        public IO<bool> Edit(Tree<T> expected, Site site, Func<Option<Pear<T>>, Fin<Option<Pear<T>>>> change, VerbNoun name, Guid gesture = default)
            => parameter.Edit(tree =>
                from current in Fault.Unless(ReferenceEquals(tree, expected), RhinoReason.Declined, site)
                from exists in Fault.Unless(tree.IsCoincidentWith(site), RhinoReason.Missing, site)
                let before = Optional(tree.Pears[site])
                from writable in Fault.Unless(!before.Exists(static pear => pear.Meta.HasReferenceId()), RhinoReason.Unwritable, site)
                from after in change(before)
                select ReferenceEquals(before.ValueUnsafe(), after.ValueUnsafe()) ? tree : tree.WithSite(site, after.ValueUnsafe()), name, gesture);
    }

    extension<T>(ITypeAssistant<T> assistant) where T : notnull {
        public Fin<Pear<T>> Parse(string text, Pear<T> before, string? constructor = null)
            => assistant.Parse(constructor, text, before) switch {
                { Success: true, Value: { } value } => assistant.Test(value, out string reason)
                    ? assistant.Same(before.Item, value) ? before : before.WithItem(value)
                    : Fault.Of(RhinoReason.Invalid, text, inner: Conversions.Present(reason).Map(static message => Error.New(message))),
                var parsed => Fault.Of(RhinoReason.Unreadable, text, inner: Conversions.Present(parsed.Error).Map(static message => Error.New(message))),
            };
    }
}
