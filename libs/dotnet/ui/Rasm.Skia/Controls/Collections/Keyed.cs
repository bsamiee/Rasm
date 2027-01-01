using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Interactions;
using SuperLinq;

namespace Rasm.Skia.Controls.Collections;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Keyed {
    internal static HashMap<TKey, TValue> Index<TKey, TValue>(System.Collections.Generic.IEnumerable<(TKey Key, TValue Value)> entries) where TKey : notnull
        => HashMap<TKey, TValue>().TryAddRange(entries);

    internal static bool Same<T>(Seq<T> left, Seq<T> right) => left.AsSpan() == right.AsSpan() || left == right;

    internal static Key Address(Seq<Key> path, bool scopeDescendants)
        => scopeDescendants && path is [_, _, ..] ? Key.Composed(path) : path[^1];

    internal static Bound<Selection> Chosen<T>(Bound<T> value, Func<T, Option<Key>> key, Func<T, Key, Option<T>> pick) where T : notnull {
        Bound<Selection> chosen = value.Focused(held => Some<Selection>(new Selection.One(key(held))),
            (held, chosen) => chosen.Lead.Bind(lead => pick(held, lead)).ToFin(Fault.Of(SkiaReason.Missing, value.Key)));
        return chosen.Value.IsSome ? chosen : chosen with { Value = new Selection.One(None) };
    }

    internal static Option<IO<Unit>> Toggled(Bound<HashSet<Key>> opened, Key key)
        => opened.Settable ? Some(opened.Edited(new Edit<HashSet<Key>>(EditPhase.Commit, held => held.SymmetricExcept([key])) { Value = opened.Value.IfNone([]) })) : None;

    internal static Seq<T> Reordered<T>(Seq<T> items, Func<T, Key> identify, HashSet<Key> window, Seq<Key> requested) where T : notnull {
        Seq<(T Item, Key Key)> live = items.Map(item => (Item: item, Key: identify(item))).Strict();
        HashMap<Key, int> slots = Index(live.Map(static (entry, index) => (entry.Key, index)).Filter(slot => window.Contains(slot.Key)));
        Seq<int> order = requested.Choose(slots.Find).Distinct().Strict();
        HashSet<int> retained = toHashSet(order);
        return toSeq(live.Map((entry, index) => (entry.Item, Index: index, Movable: slots.Find(entry.Key) == Some(index)))
            .Filter(slot => !slot.Movable || retained.Contains(slot.Index)).IndexBy(static slot => slot.Movable))
            .Map(slot => slot.item.Movable ? live[order[slot.index]].Item : slot.item.Item).Strict();
    }
}
