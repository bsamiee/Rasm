using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;

namespace Rasm.Skia.Controls.Collections;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Keyed {
    internal static HashMap<TKey, TValue> Index<TKey, TValue>(System.Collections.Generic.IEnumerable<(TKey Key, TValue Value)> entries) where TKey : notnull
        => HashMap<TKey, TValue>().TryAddRange(entries);

    [Description("Whether two lists hold the same items, told without a walk where they are one list")]
    internal static bool Same<T>(Seq<T> left, Seq<T> right) => left.AsSpan() == right.AsSpan() || left == right;

    internal static Key Address(Seq<Key> path, bool scopeDescendants)
        => scopeDescendants && path is [_, _, ..] ? Key.Composed(path) : path[^1];

    internal static Bound<Selection> Chosen<T>(Bound<T> value, Func<T, Option<Key>> key, Func<T, Key, Option<T>> pick) where T : notnull
        => value.Focused(held => Some<Selection>(new Selection.One(key(held))),
            (held, chosen) => chosen.Lead.Bind(lead => pick(held, lead)).ToFin(Fault.Of(SkiaReason.Missing, value.Key)));

    internal static Option<IO<Unit>> First(Seq<Key> keys, Option<Func<Key, IO<Unit>>> activated, Option<Bound<Selection>> chosen)
        => keys.Head.Bind(key => activated.Map(run => run(key))
            || chosen.Filter(static bound => bound.Settable).Map(bound => bound.Edited(new Edit<Selection>(EditPhase.Commit,
                selection => selection.Pressed(keys, key, KeyModifiers.None, clicked: true)))));

    internal static Option<IO<Unit>> Toggled(Bound<HashSet<Key>> opened, Key key)
        => opened.Settable ? Some(opened.Edited(new Edit<HashSet<Key>>(EditPhase.Commit, held => held.SymmetricExcept([key])) { Value = opened.Value.IfNone([]) })) : None;

    internal static Seq<T> Reordered<T>(Seq<T> items, Func<T, Key> identify, HashSet<Key> window, Seq<Key> requested) where T : notnull {
        Seq<(T Item, Key Key)> live = items.Map(item => (Item: item, Key: identify(item))).Strict();
        HashMap<Key, int> slots = Index(live.Map(static (entry, index) => (entry.Key, index)));
        Seq<Key> wanted = requested.Filter(window.Contains).Distinct().Strict();
        HashSet<Key> retained = toHashSet(wanted);
        Seq<T> order = wanted.Choose(slots.Find).Map(index => live[index].Item).Strict();
        return live.Map((entry, index) => (entry.Item, InWindow: window.Contains(entry.Key) && slots[entry.Key] == index, Kept: retained.Contains(entry.Key)))
            .Fold((Remaining: order, Items: Seq<T>()), static (state, item) => (item.InWindow, item.Kept) switch {
                (false, _) => (state.Remaining, state.Items.Add(item.Item)),
                (true, false) => state,
                (true, true) => (state.Remaining.Tail, state.Items.Add(state.Remaining[0])),
            }).Items;
    }
}
