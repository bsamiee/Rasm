using Eto.Forms;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents;

namespace Rasm.Grasshopper.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ParameterDefinition<T>(Guid Id) : ObjectDefinition(Id) where T : notnull {
    private static readonly Func<Tree<T>, IO<Tree<T>>> s_identity = static tree => IO.pure(tree);

    public Access Access { get; init; } = Access.Item;
    public Option<Tree<T>> Initial { get; init; }
    public Seq<Preset<T>> Presets { get; init; }
    public Option<Func<Parameter<T>, Control>> Control { get; init; }
    public Option<Picking<T>> Picking { get; init; }
    public Seq<ParameterModifier<T>> Modifiers { get; init; }
    public Option<Grip<T>> Grip { get; init; }
    public Func<Tree<T>, IO<Tree<T>>> Collected { get; init; } = s_identity;
    public Option<Action<Tree<T>, DisplayBag, CancellationToken>> Display { get; init; }
    public Func<Bake, Option<Bake>> Bakes { get; init; } = static bake => Some(bake);

    internal bool HandlesCollection => !ReferenceEquals(Collected, s_identity);

    internal override Fin<Type> Host<TMarker>()
        => toSeq(Modifiers.GroupBy(static modifier => modifier.Key)).Filter(static group => group.Skip(1).Any())
            .Map(static group => (Error)Fault.Of(RhinoReason.Repeated, group.Key)).Strict() switch {
                { IsEmpty: true } => typeof(ParameterHost<TMarker, T>),
                var errors => Error.Many(errors),
            };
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

public sealed record ParameterModifier<T>(GrasshopperIO.Name Key, Nomen Nomen, IIcon Icon, Func<Tree<T>, IO<Tree<T>>> Apply) where T : notnull;

public sealed record PinDefinition<T>(Guid Id, T Fallback) : ObjectDefinition(Id) where T : notnull {
    internal override Fin<Type> Host<TMarker>() => typeof(PinHost<TMarker, T>);
}
