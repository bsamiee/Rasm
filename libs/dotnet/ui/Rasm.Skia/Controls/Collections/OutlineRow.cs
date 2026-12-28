using System.Globalization;
using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Navigation;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record OutlineRow<T>(T Item, Key Key, DisclosureState Disclosure) where T : notnull {
    internal Seq<T> Above { get; init; }
    internal int ChildCount { get; init; }
    internal Seq<Key> Path { get; init; } = [Key];
    internal int Position { get; init; }
    internal int SetSize { get; init; }

    internal int Depth => Above.Count;

    internal AccessSet Access(bool hierarchical, bool selected = false)
        => new() {
            Level = hierarchical ? Depth + 1 : None,
            PositionInSet = Position > 0 ? Position : None,
            SetSize = SetSize > 0 ? SetSize : None,
            Selected = selected,
        };

    internal Option<View> Count(CultureInfo culture)
        => ChildCount > 0 ? Some(CommandAppearance.Badge(ChildCount.ToString(culture)) with {
            Spoken = Accessible.Derived with { Label = Readout.Words.Write(culture, "Item.Count", ("count", ChildCount)) },
        }) : None;

    internal Seq<View> Indented(Func<Key, Option<IO<Unit>>> toggle, Option<string> label = default)
        => toSeq(Enumerable.Repeat(DisclosureState.Spacer, Depth)).Add(Disclosure.Drawn(toggle(Key), Key, label));

    internal static Seq<OutlineRow<T>> Listed(Seq<T> items, Func<T, Key> identity) {
        Seq<(T Item, Key Key)> keyed = toSeq(items.Map(item => (Item: item, Key: identity(item))).DistinctBy(static entry => entry.Key)).Strict();
        return keyed.Map((entry, index) => new OutlineRow<T>(entry.Item, entry.Key, DisclosureState.Leaf) { Position = index + 1, SetSize = keyed.Count }).Strict();
    }

    internal static Seq<OutlineRow<T>> Flatten(Seq<T> roots, Func<T, Seq<T>> children, Func<T, Key> key,
        Func<T, Key, bool> open, Option<Func<T, bool>> kept = default, Option<Func<T, Seq<Key>, Key>> address = default) {
        return Level(roots, [], [], []);

        Seq<OutlineRow<T>> Level(Seq<T> items, Seq<T> above, Seq<Key> prefix, HashSet<Key> ancestors) {
            Seq<(OutlineRow<T> Head, Seq<OutlineRow<T>> Tail)> entries = toSeq(items.Map(item => (Item: item, Key: key(item))).DistinctBy(static entry => entry.Key))
                .Filter(entry => !ancestors.Contains(entry.Key))
                .Choose(entry => Visit(entry.Item, above, prefix.Add(entry.Key), ancestors.TryAdd(entry.Key))).Strict();
            return entries.Map((entry, index) => (entry.Head with { Position = index + 1, SetSize = entries.Count }).Cons(entry.Tail)).Flatten().Strict();
        }

        Option<(OutlineRow<T> Head, Seq<OutlineRow<T>> Tail)> Visit(T item, Seq<T> above, Seq<Key> path, HashSet<Key> seen) {
            Key at = address.Map(scoped => scoped(item, path)).IfNone(() => path[^1]);
            bool expanded = open(item, at);
            Seq<T> kids = children(item).Filter(child => !seen.Contains(key(child))).Strict();
            Seq<OutlineRow<T>> descendants = expanded ? Level(kids, above.Add(item), path, seen) : [];
            bool branches = kept.Match(Some: matches => expanded ? !descendants.IsEmpty : AnyMatch(kids, matches, seen), None: () => !kids.IsEmpty);
            return branches || kept.ForAll(matches => matches(item))
                ? Some((new OutlineRow<T>(item, at, branches ? DisclosureState.Of(expanded) : DisclosureState.Leaf) { Above = above, ChildCount = kids.Count, Path = path }, descendants)) : None;
        }

        bool AnyMatch(Seq<T> items, Func<T, bool> matches, HashSet<Key> seen)
            => items.Exists(item => {
                Key at = key(item);
                return !seen.Contains(at) && (matches(item) || AnyMatch(children(item), matches, seen.TryAdd(at)));
            });
    }
}
