using System.Collections.Generic;
using System.Linq.Expressions;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using GrasshopperIO;
using Rasm.Grasshopper.Ports;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Styling;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record ViewportWidget {
    internal abstract Seq<Port> Ports { get; }

    internal abstract WidgetInstances Shown(IDocumentObject owner, int display, Seq<AbstractParameter> parameters);
}

public sealed record ViewportWidget<TState>(WidgetDefinition<TState> Widget) : ViewportWidget where TState : notnull {
    public Func<TState, WidgetPresence> Presence { get; init; } = static _ => WidgetPresence.Shown;
    public Seq<WidgetLink<TState>> Links { get; init; } = WidgetLink.Derived<TState>();
    public Easing Easing { get; init; } = Easing.Linear;

    internal override Seq<Port> Ports => Links.Map(static link => link.Port).Strict();

    internal override WidgetInstances Shown(IDocumentObject owner, int display, Seq<AbstractParameter> parameters)
        => new WidgetInstances<TState>(owner, display, this, Links
            .Choose(link => parameters.Find(parameter => string.Equals(parameter.CustomValues.Get(Wire.KeyName, ""), link.Port.Key.ToString(), StringComparison.Ordinal))
                .Map(parameter => (link, parameter)))
            .Strict());
}

public abstract record WidgetLink<TState> where TState : notnull {
    public abstract Key Key { get; }

    internal abstract Port Port { get; }

    internal abstract Fin<TState> Read(IDataAccess access, int index, WidgetAddress at, TState state);

    internal abstract bool Same(TState left, TState right);

    internal abstract ITree Stored(AbstractParameter parameter, HashMap<WidgetAddress, TState> states);

    internal abstract Seq<(double Value, Option<Scale> Scale)> Split(TState state);

    internal abstract Fin<TState> Joined(TState state, Seq<double> components);
}

public sealed record WidgetLink<TState, T>(Property<TState, T> Property) : WidgetLink<TState> where TState : notnull where T : notnull {
    public override Key Key => Property.Key;

    internal override Port Port
        => new Port<T> {
            Key = new Name(Property.Key.Identifier),
            Nomen = new Nomen(Property.Name, Property.Help.IfNone(Property.Name)),
            Code = Property.Name,
            Access = Access.Tree,
            Requirement = Requirement.MayBeMissing,
            Wire = new Wire<T>(),
            Placement = new Placement.Optional("Values"),
        };

    internal override Fin<TState> Read(IDataAccess access, int index, WidgetAddress at, TState state)
        => (from twig in access.GetTree(index, out Tree<T> tree) && tree.PathCount > 0 ? Some(tree.Twigs[int.Min(at.Twig, tree.PathCount - 1)]) : None
            where twig.LeafCount > 0
            let item = int.Min(at.Item, twig.LeafCount - 1)
            where !twig.NullAt(item)
            select twig.ItemAt(item))
            .Match(Some: value => Assigned(state, value), None: () => state);

    internal override bool Same(TState left, TState right) => Property.Read(left) == Property.Read(right);

    internal override ITree Stored(AbstractParameter parameter, HashMap<WidgetAddress, TState> states)
        => Written(Optional(parameter.PersistentDataWeak as Tree<T>).IfNone(static () => Garden.TreeEmpty<T>()), toHashMap(states.AsIterable().Choose(row => Property.Read(row.Value).Map(value => (row.Key, value)))));

    internal override Seq<(double Value, Option<Scale> Scale)> Split(TState state)
        => Property.Read(state).ToFin(Fault.Of(RhinoReason.Missing, Property.Key)).Bind(static value => BoundComponents.Of(value)).ToOption().ToSeq().Flatten()
            .Map(value => (value, Property.Domain(state) switch {
                Domain<T>.Measured { Scale: var scale } => Some(scale),
                Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File => Option<Scale>.None,
            }))
            .Strict();

    internal override Fin<TState> Joined(TState state, Seq<double> components)
        => Property.Read(state).ToFin(Fault.Of(RhinoReason.Missing, Property.Key))
            .Bind(value => BoundComponents.With(value, components))
            .Bind(value => Assigned(state, value));

    private Fin<TState> Assigned(TState state, T value) => Property.Write.ToFin(Fault.Of(RhinoReason.Unsupported, Property.Key)).Bind(write => write(state, value));

    internal static Tree<T> Written(Tree<T> prior, HashMap<WidgetAddress, T> values) {
        int count = int.Max(prior.PathCount, 1 + values.Keys.Fold(-1, static (most, at) => int.Max(most, at.Twig)));
        ILookup<int, int> edits = values.Keys.ToLookup(static at => at.Twig, static at => at.Item);
        IEnumerable<Twig<T>> twigs =
            from twig in Enumerable.Range(0, count)
            let kept = twig < prior.PathCount ? prior.Twigs[twig] : Garden.TwigEmpty<T>()
            select edits.Contains(twig)
                ? Garden.TwigFromPears(
                    from item in Enumerable.Range(0, int.Max(kept.LeafCount, 1 + edits[twig].Max()))
                    let pear = item < kept.LeafCount ? kept[item] : null
                    select values.Find(new WidgetAddress(twig, item)).Map(value => Garden.Pear(value, pear?.Meta)).IfNone(pear))
                : kept;
        return Garden.TreeFromTwigs(Extended(prior.Paths, count), twigs);
    }

    private static Paths Extended(Paths prior, int count)
        => (prior.Count, count - prior.Count) switch {
            (_, 0) => prior,
            (0, _) => Paths.CreateConsecutive(count, Paths.Zero[0], 0),
            (_, var added) => new Paths(prior.Concat(Next(prior.Last, added))),
        };

    private static Paths Next(Grasshopper2.Data.Path last, int added)
        => (last.LastElement - (int.MaxValue - added)) switch {
            <= 0 => Paths.CreateConsecutive(added, last.Offset(last.Length - 1, 1), last.Length - 1),
            _ => Paths.CreateConsecutive(added, last + 0, last.Length),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class WidgetLink {
    public static Seq<WidgetLink<TState>> Derived<TState>() where TState : notnull
        => Property.Derived<TState>().Choose(static property => property.Open(new Opened<TState>(property))).Strict();

    private sealed record Opened<TState>(Property<TState> Property) : IShapeReader<Option<WidgetLink<TState>>> where TState : notnull {
        public Option<WidgetLink<TState>> Read<T>() where T : notnull
            => Optional(Property as Property<TState, T>)
                .Filter(static typed => typed.Write.IsSome)
                .Map(static typed => (WidgetLink<TState>)new WidgetLink<TState, T>(typed));
    }

    public static WidgetLink<TState, T> Of<TState, T>(Expression<Func<TState, T>> member) where TState : notnull where T : notnull => new(Property.Of(member));

    public static WidgetLink<TState, T> Of<TState, T>(Expression<Func<TState, T>> member, Func<TState, T, Fin<TState>> write) where TState : notnull where T : notnull
        => new(Property.Of(member, write));
}
