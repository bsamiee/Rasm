using System.Collections.Generic;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using Path = Grasshopper2.Data.Path;
using WidgetAddress = (int Twig, int Item);

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class Held<TState> {
    internal Held(
        IParameter parameter,
        Func<bool> driven,
        Func<IDataAccess, int, WidgetAddress, TState, Fin<TState>> read,
        Func<TState, TState, bool> same,
        Action<HashMap<WidgetAddress, TState>> write) =>
        (Parameter, this.driven, Read, Same, Write) = (parameter, driven, read, same, write);

    private readonly Func<bool> driven;

    internal IParameter Parameter { get; }

    internal bool Driven => driven();

    internal Func<IDataAccess, int, WidgetAddress, TState, Fin<TState>> Read { get; }

    internal Func<TState, TState, bool> Same { get; }

    internal Action<HashMap<WidgetAddress, TState>> Write { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Holding {

    // --- [VALUES]

    public static Held<TState> Of<TState, T>(Parameter<T> parameter, Func<TState, T> get, Func<TState, T, Fin<TState>> set) where T : notnull =>
        new(
            parameter,
            () => parameter.Inputs.Count > 0 || !parameter.Modifiers.IsEmpty || parameter.ExpressionEnabled,
            (access, index, at, state) => (access.GetTree(index, out Tree<T> tree) ? At(tree, at) : None).Match(Some: value => set(state, value), None: () => FinSucc(state)),
            (left, right) => EqualityComparer<T>.Default.Equals(get(left), get(right)),
            states => parameter.PersistentData = Stored(parameter.PersistentData, states.Map(get)));

    private static Option<T> At<T>(Tree<T> tree, WidgetAddress at) where T : notnull =>
        tree.PathCount is 0 ? None : tree.Twigs[int.Min(at.Twig, tree.PathCount - 1)] switch {
            { LeafCount: 0 } => None,
            var twig => int.Min(at.Item, twig.LeafCount - 1) switch {
                var item => twig.NullAt(item) ? None : Some(twig.ItemAt(item)),
            },
        };

    private static Tree<T> Stored<T>(Tree<T> prior, HashMap<WidgetAddress, T> written) =>
        toSeq(Enumerable.Range(0, int.Max(prior.PathCount, written.Keys.Max(static at => at.Twig) + 1))).Strict() switch {
            var twigs => Garden.TreeFromTwigs(
                new Paths(twigs.Map(twig => twig < prior.PathCount ? prior.Paths[twig] : new Path(twig))),
                twigs.Map(twig => (Kept: twig < prior.PathCount ? prior.Twigs[twig].Pears.ToArray() : [], Moved: written.Filter((at, _) => at.Twig == twig)) switch {
                    var (kept, moved) => Garden.TwigFromPears(Enumerable.Range(0, int.Max(kept.Length, moved.IsEmpty ? 0 : moved.Keys.Max(static at => at.Item) + 1))
                        .Select(item => moved.ContainsKey((twig, item)) ? Garden.Pear(moved[(twig, item)]) : item < kept.Length ? kept[item] : null)),
                })),
        };
}
