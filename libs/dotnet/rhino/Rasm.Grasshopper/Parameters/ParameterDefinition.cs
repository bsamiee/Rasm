using System.Collections.Generic;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Types;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record ValueDefinition<T>(Guid Id) : ObjectDefinition(Id) where T : notnull {
    public Seq<Preset<T>> Presets { get; init; }
    public Option<Func<Parameter<T>, Control>> Control { get; init; }

    internal Nomen Label {
        get {
            Nomen named = Nomen.IfNone(static () => new Nomen(Naming.Format<T>(casing: Prose.GrammarCasing.Upper), ""));
            return named.WithInfo(TypeDefinition.Explained<T>(named.Info));
        }
    }

    internal Option<Control> Editor(Parameter<T> parameter)
        => (Control || TypeDefinition.Declared<T>().Bind(static type => type.Control)).Map(create => create(parameter));

    internal Unit Bind(Parameter<T> parameter) {
        Seq<Preset<T>> stored = toSeq(parameter.Presets.AllPresets).Strict();
        parameter.Presets.Clear();
        _ = (Presets + TypeDefinition.Declared<T>().Map(static type => type.Presets).IfNone([]) + stored).Iter(preset => parameter.Presets.Add(preset));
        return Attach(parameter);
    }
}

public sealed record ParameterDefinition<T>(Guid Id) : ValueDefinition<T>(Id) where T : notnull {
    private static readonly Func<Tree<T>, IO<Tree<T>>> s_identity = static tree => IO.pure(tree);

    public Access Access { get; init; } = Access.Item;
    public Option<Tree<T>> Initial { get; init; }
    public Option<Picking<T>> Picking { get; init; }
    public Seq<ParameterModifier<T>> Modifiers { get; init; }
    public Seq<ParameterSetting<T>> Settings { get; init; }
    public Option<Grip<T>> Grip { get; init; }
    public Func<Tree<T>, IO<Tree<T>>> Collected { get; init; } = s_identity;
    public Option<System.Action<Tree<T>, DisplayBag, CancellationToken>> Display { get; init; }
    public Func<Bake, Option<Bake>> Bakes { get; init; } = static bake => Some(bake);

    internal bool HandlesCollection => !ReferenceEquals(Collected, s_identity);

    internal override Fin<ObjectFactory> Host<TMarker>()
        => Conversions.Unique(Modifiers.Map(static modifier => modifier.Key) + Settings.Map(static setting => setting.Port.Key), static key => key).Map(_ => Factory<ParameterHost<TMarker, T>>());
}

public sealed record Picking<T>(IO<Option<Pear<T>>> One) where T : notnull {
    public Option<IO<Option<Tree<T>>>> Many { get; init; }
    public Option<(Nomen Nomen, IO<Option<Tree<T>>> Pick)> Related { get; init; }

    internal IO<Option<Tree<T>>> Items
        => Many.IfNone(() => (+Monad.recur(Seq<Pear<T>>(), items => One.Map(found => found.Match(
            Some: value => Next.Loop<Seq<Pear<T>>, Seq<Pear<T>>>(items.Add(value)),
            None: () => Next.Done<Seq<Pear<T>>, Seq<Pear<T>>>(items)))))
            .Map(items => Conversions.Present(!items.IsEmpty, items).Map(static pears => Garden.TreeFromPears(pears))));
}

public sealed record ParameterModifier<T>(GrasshopperIO.Name Key, Nomen Nomen, IIcon Icon, Func<Tree<T>, IO<Tree<T>>> Apply) where T : notnull {
    public Option<Color> Colour { get; init; }
}

public abstract record ParameterSetting<T>(IIcon Icon) where T : notnull {
    internal abstract Port Port { get; }

    internal abstract Option<Func<T, Fin<T>>> Change(IDocumentObject owner);
}

public sealed record ParameterSetting<T, TValue>(Port<TValue> Value, IIcon Icon, Func<T, TValue, Fin<T>> Apply) : ParameterSetting<T>(Icon) where T : notnull where TValue : notnull {
    internal override Port Port => Value;

    public System.Action<IDocumentObject> At(TValue value) => owner => owner.Hold(Value.Saved, value);

    internal override Option<Func<T, Fin<T>>> Change(IDocumentObject owner)
        => Value.Default.Bind(initial => Some(owner.Held(Value.Saved, initial)).Filter(held => !EqualityComparer<TValue>.Default.Equals(held, initial)))
            .Map(held => new Func<T, Fin<T>>(item => Apply(item, held)));
}

public sealed record PinDefinition<T>(Guid Id, T Fallback) : ValueDefinition<T>(Id) where T : notnull {
    public Option<string> Code { get; init; }

    internal override Fin<ObjectFactory> Host<TMarker>() => Factory<PinHost<TMarker, T>>();
}

internal interface IDeclaredParameter : IDragAware {
    public bool CanDrag { get; }

    public bool HasActiveModifiers { get; }

    public bool Shades { get; }

    public FrozenSet<string> ValueNames { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ParameterValue {
    extension(IParameter parameter) {
        public bool IsDriven() => parameter.Inputs.Count > 0 || parameter.IsModified;

        internal bool IsModified
            => !parameter.Modifiers.IsEmpty
                || (parameter is AbstractParameter { ExpressionEnabled: true, ExpressionText: var expression } && !string.IsNullOrWhiteSpace(expression))
                || parameter is IDeclaredParameter { HasActiveModifiers: true };

        [System.ComponentModel.Description("Whether a cluster stands a parameter without presets for this one, such as the generic or the curve parameter. Grasshopper fails to make or open a cluster where the inner parameter has some")]
        internal bool LosesPresetsInCluster
            => Optional(parameter.Document).Exists(document =>
                WireGraph.Ends(document, parameter.Inputs).Exists(source => source is Listen { ClusterInput: true } && Presetless(document, source.Outputs))
                || WireGraph.Ends(document, parameter.Outputs).Exists(target => target is Shout { ClusterOutput: true } && Presetless(document, target.Inputs)));
    }

    private static bool Presetless(Document document, Connections wires)
        => ObjectProxies.TryEmit<IParameter>(ObjectProxies.StandardParameterIoId(WireGraph.Ends(document, wires))) is null or { PresetsWeak: null };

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
