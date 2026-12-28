using System.Collections.Generic;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Types;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents.Host;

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
        _ = (Presets + TypeDefinition.Declared<T>().Map(static type => type.Presets).IfNone([])).Iter(preset => parameter.Presets.Add(preset));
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
    public Option<Action<Tree<T>, DisplayBag, CancellationToken>> Display { get; init; }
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

    public Action<IDocumentObject> At(TValue value) => owner => ObjectValue.Write(owner, Value.Key, value);

    internal override Option<Func<T, Fin<T>>> Change(IDocumentObject owner)
        => Value.Default.Bind(initial => Some(ObjectValue.Read(owner, Value.Key, initial)).Filter(held => !EqualityComparer<TValue>.Default.Equals(held, initial)))
            .Map(held => new Func<T, Fin<T>>(item => Apply(item, held)));
}

public sealed record PinDefinition<T>(Guid Id, T Fallback) : ValueDefinition<T>(Id) where T : notnull {
    public Option<string> Code { get; init; }

    internal override Fin<ObjectFactory> Host<TMarker>() => Factory<PinHost<TMarker, T>>();
}
