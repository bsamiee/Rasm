using System.Collections.Generic;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using WidgetAddress = (int Twig, int Item);

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class WidgetInput<TState> {

    // --- [STATE]

    private WidgetInput(
        AbstractParameter parameter, Func<IDataAccess, int, WidgetAddress, TState, Fin<TState>> read, Func<TState, TState, bool> same, Action<HashMap<WidgetAddress, TState>> write) =>
        (Parameter, Read, Same, Write) = (parameter, read, same, write);

    internal AbstractParameter Parameter { get; }

    internal bool Driven => Parameter.Inputs.Count > 0 || !Parameter.Modifiers.IsEmpty || Parameter.ExpressionEnabled;

    internal Func<IDataAccess, int, WidgetAddress, TState, Fin<TState>> Read { get; }

    internal Func<TState, TState, bool> Same { get; }

    internal Action<HashMap<WidgetAddress, TState>> Write { get; }

    // --- [CONSTRUCTION]

    internal static WidgetInput<TState> Of<T>(Parameter<T> parameter, Func<TState, T> get, Func<TState, T, Fin<TState>> set) where T : notnull =>
        new(
            parameter,
            (access, index, at, state) => (access.GetTree(index, out Tree<T> tree) ? At(tree, at) : None).Match(Some: value => set(state, value), None: () => state),
            (left, right) => EqualityComparer<T>.Default.Equals(get(left), get(right)),
            states => parameter.PersistentData = Stored(parameter.PersistentData, states.Map(get)));

    private static Option<T> At<T>(Tree<T> tree, WidgetAddress at) where T : notnull =>
        tree.PathCount is 0 ? None : tree.Twigs[int.Min(at.Twig, tree.PathCount - 1)] switch {
            { LeafCount: 0 } => None,
            var twig => int.Min(at.Item, twig.LeafCount - 1) switch {
                var item => twig.NullAt(item) ? None : Some(twig.ItemAt(item)),
            },
        };

    private static Tree<T> Stored<T>(Tree<T> prior, HashMap<WidgetAddress, T> written) {
        int count = Enumerable.Append(written.Keys.Select(static at => at.Twig + 1), prior.PathCount).Max();
        IEnumerable<Twig<T>> twigs =
            from twig in Enumerable.Range(0, count)
            let kept = twig < prior.PathCount ? prior.Twigs[twig].Pears.ToArray() : []
            let moved = written.Filter((at, _) => at.Twig == twig)
            let items = Enumerable.Append(moved.Keys.Select(static at => at.Item + 1), kept.Length).Max()
            select Garden.TwigFromPears(Enumerable.Range(0, items)
                .Select(item => moved.ContainsKey((twig, item)) ? Garden.Pear(moved[(twig, item)]) : kept.ElementAtOrDefault(item)));
        return written.IsEmpty ? prior : Garden.TreeFromTwigs(Paths.CreateConsecutive(count, Paths.Zero[0], 0), twigs);
    }
}
