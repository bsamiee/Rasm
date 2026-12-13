using System.Collections.Generic;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct WidgetAddress(int Twig, int Item) {
    public Option<T> Read<T>(Tree<T> tree) where T : notnull
        => tree.PathCount is 0 ? None : tree.Twigs[int.Min(Twig, tree.PathCount - 1)] switch {
            { LeafCount: 0 } => None,
            var twig => int.Min(Item, twig.LeafCount - 1) switch {
                var item => twig.NullAt(item) ? None : Some(twig.ItemAt(item)),
            },
        };
}

public sealed class WidgetInput<TState> {

    // --- [STATE]

    private WidgetInput(
        AbstractParameter parameter, Func<IDataAccess, int, WidgetAddress, TState, Fin<TState>> read, Func<TState, TState, bool> same, Action<HashMap<WidgetAddress, TState>> write)
        => (Parameter, Read, Same, Write) = (parameter, read, same, write);

    internal AbstractParameter Parameter { get; }

    internal bool Driven => Parameter.Inputs.Count > 0 || !Parameter.Modifiers.IsEmpty || Parameter.ExpressionEnabled;

    internal Func<IDataAccess, int, WidgetAddress, TState, Fin<TState>> Read { get; }

    internal Func<TState, TState, bool> Same { get; }

    internal Action<HashMap<WidgetAddress, TState>> Write { get; }

    // --- [CONSTRUCTION]

    internal static WidgetInput<TState> Of<T>(Parameter<T> parameter, Func<TState, T> get, Func<TState, T, Fin<TState>> set) where T : notnull
        => new(
            parameter,
            (access, index, at, state) => (access.GetTree(index, out Tree<T> tree) ? at.Read(tree) : None).Match(Some: value => set(state, value), None: () => state),
            (left, right) => EqualityComparer<T>.Default.Equals(get(left), get(right)),
            states => Conversions.Present(!states.IsEmpty, states).Iter(values => parameter.PersistentData = Stored(parameter.PersistentData, values.Map(get))));

    private static Tree<T> Stored<T>(Tree<T> prior, HashMap<WidgetAddress, T> written) where T : notnull {
        int count = int.Max(prior.PathCount, 1 + written.Keys.Max(static at => at.Twig));
        ILookup<int, int> edits = written.Keys.ToLookup(static at => at.Twig, static at => at.Item);
        IEnumerable<Twig<T>> twigs =
            from twig in Enumerable.Range(0, count)
            let kept = twig < prior.PathCount ? prior.Twigs[twig] : Garden.TwigEmpty<T>()
            select !edits.Contains(twig) ? kept : Garden.TwigFromPears(
                from item in Enumerable.Range(0, int.Max(kept.LeafCount, 1 + edits[twig].Max()))
                let pear = item < kept.LeafCount ? kept[item] : null
                select written.TryGetValue(new(twig, item), out T value) ? Garden.Pear(value, pear?.Meta) : pear);
        return Garden.TreeFromTwigs(PathsAtLeast(prior.Paths, count), twigs);
    }

    private static Paths PathsAtLeast(Paths prior, int count)
        => (prior.Count, count - prior.Count) switch {
            (_, 0) => prior,
            (0, _) => Paths.CreateConsecutive(count, Paths.Zero[0], 0),
            (_, var added) => prior.Last switch {
                var last => new Paths(prior.Concat(last.LastElement <= int.MaxValue - added
                    ? Paths.CreateConsecutive(added, last.Offset(last.Length - 1, 1), last.Length - 1)
                    : Paths.CreateConsecutive(added, last + 0, last.Length))),
            },
        };
}
