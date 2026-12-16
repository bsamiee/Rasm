using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using GrasshopperIO;
using Rasm.Grasshopper.Ports;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Styling;
using SuperLinq;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record ViewportWidget {
    internal abstract Seq<Port> Ports { get; }

    internal abstract WidgetInstances Shown(Component owner, int display, ILookup<string, AbstractParameter> inputs);
}

public sealed record ViewportWidget<TState>(WidgetDefinition<TState> Widget) : ViewportWidget where TState : notnull {
    public Func<TState, WidgetPresence> Presence { get; init; } = static _ => WidgetPresence.Shown;
    public Seq<WidgetLink<TState>> Links { get; init; } = WidgetLink<TState>.Derived;
    public Easing Easing { get; init; } = Easing.Linear;

    internal override Seq<Port> Ports => Links.Map(static link => link.Port).Strict();

    internal override WidgetInstances Shown(Component owner, int display, ILookup<string, AbstractParameter> inputs)
        => new WidgetInstances<TState>(owner, display, this, Links.Map(static (link, index) => (Link: link, Position: index))
            .Choose(row => Optional(inputs[row.Link.Key.Identifier].FirstOrDefault())
                .Map(parameter => (row.Link, parameter, row.Position))).Strict());
}

public abstract record WidgetLink<TState> where TState : notnull {
    public static Seq<WidgetLink<TState>> Derived { get; } = Property.Derived<TState>().Choose(static property => property.Open(new Opened(property))).Strict();

    private sealed record Opened(Property<TState> Member) : IShapeReader<Option<WidgetLink<TState>>> {
        public Option<WidgetLink<TState>> Read<T>() where T : notnull
            => Member is Property<TState, T> { Write.IsSome: true } typed ? Some<WidgetLink<TState>>(new WidgetLink<TState, T>(typed)) : None;
    }

    public abstract Key Key { get; }

    internal abstract string Caption { get; }

    internal abstract Port Port { get; }

    internal abstract Fin<TState> Read(IDataAccess access, int index, WidgetAddress at, TState state);

    internal abstract bool Same(TState left, TState right);

    internal abstract Fin<ITree> Stored(ITree? prior, HashMap<WidgetAddress, TState> states);

    internal abstract Seq<(double Value, Option<Scale> Scale)> Split(TState state);

    internal abstract Fin<TState> Joined(TState state, Seq<double> components);
}

public sealed record WidgetLink<TState, T>(Property<TState, T> Property) : WidgetLink<TState> where TState : notnull where T : notnull {
    public override Key Key => Property.Key;

    internal override string Caption => Property.Name;

    internal override Port Port
        => new Port<T> {
            Key = new Name(Property.Key.Identifier),
            Nomen = new Nomen(Caption, Property.Help.IfNone(Caption)),
            Code = Caption,
            Access = Access.Tree,
            Requirement = Requirement.MayBeMissing,
            Wire = new Wire<T>(),
            Placement = new Placement.Optional(nameof(ViewportWidget.Ports)),
        };

    internal override Fin<TState> Read(IDataAccess access, int index, WidgetAddress at, TState state)
        => (from twig in index >= 0 && index < access.CountIn && access.GetTree(index, out Tree<T> tree) && tree.PathCount > 0
                ? Some(tree.Twigs[int.Clamp(at.Twig, 0, tree.PathCount - 1)]) : None
            where twig.LeafCount > 0
            let item = int.Clamp(at.Item, 0, twig.LeafCount - 1)
            where !twig.NullAt(item)
            select twig.ItemAt(item))
            .Match(Some: value => Property.Written(state, value), None: () => state);

    internal override bool Same(TState left, TState right) => Property.Read(left) == Property.Read(right);

    internal override Fin<ITree> Stored(ITree? prior, HashMap<WidgetAddress, TState> states)
        => from tree in prior is null ? Fin.Succ(Garden.TreeEmpty<T>()) : Conversions.Cast<Tree<T>>(prior, Key)
           let values = toHashMap(states.AsIterable().Choose(row => Property.Read(row.Value).Map(value => (row.Key, value))))
           from present in Fault.Unless(!values.IsEmpty, RhinoReason.Missing, Key)
           select (ITree)Written(tree, values);

    internal override Seq<(double Value, Option<Scale> Scale)> Split(TState state)
        => Property.Read(state).Bind(static value => BoundComponents.Of(value).ToOption()).Map(values => {
            Option<Scale> scale = Property.Domain(state) is Domain<T>.Measured measured ? Some(measured.Scale) : None;
            return values.Map(value => (value, scale)).Strict();
        }).IfNone([]);

    internal override Fin<TState> Joined(TState state, Seq<double> components)
        => Property.Read(state).ToFin(Fault.Of(RhinoReason.Missing, Property.Key))
            .Bind(value => BoundComponents.With(value, components))
            .Bind(value => Property.Written(state, value));

    internal static Tree<T> Written(Tree<T> prior, HashMap<WidgetAddress, T> values) {
        ILookup<int, int> edits = values.Keys.ToLookup(static at => at.Twig, static at => at.Item);
        int count = int.Max(prior.PathCount, edits.Select(static twig => twig.Key + 1).DefaultIfEmpty().Max());
        int added = count - prior.PathCount;
        Paths paths = (prior.PathCount, added) switch {
            (_, 0) => prior.Paths,
            (0, _) => Paths.CreateConsecutive(count, Paths.Zero.First, 0),
            _ => new Paths(prior.Paths.Concat(Next(prior.Paths.Last, added))),
        };
        return values.IsEmpty ? prior : Garden.TreeFromTwigs(paths, prior.AllTwigs.Pad(count, Garden.TwigEmpty<T>()).Select((twig, index) =>
            edits.Contains(index)
                ? Garden.TwigFromPears(twig.Pears.Pad(edits[index].Max() + 1).Select((pear, item) =>
                    values.Find(new WidgetAddress(index, item)).Map(value => Garden.Pear(value, pear?.Meta)).IfNone(pear)))
                : twig));
    }

    private static Paths Next(Grasshopper2.Data.Path last, int added)
        => last.Length > 0 && last.LastElement <= int.MaxValue - added
            ? Paths.CreateConsecutive(added, last.Offset(last.Length - 1, 1), last.Length - 1)
            : Paths.CreateConsecutive(added, last + 0, last.Length);
}
