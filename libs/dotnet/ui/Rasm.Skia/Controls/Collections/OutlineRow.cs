using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Interactions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record OutlineRow<T>(T Item, Key Key, int Depth, DisclosureState Disclosure) where T : notnull {
    internal int ChildCount { get; init; }
    internal Seq<Key> Path { get; init; } = [Key];
    internal int Position { get; init; }
    internal int SetSize { get; init; }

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
        return keyed.Map((entry, index) => new OutlineRow<T>(entry.Item, entry.Key, 0, DisclosureState.Leaf) { Position = index + 1, SetSize = keyed.Count }).Strict();
    }

    internal static Seq<OutlineRow<T>> Flatten(Seq<T> roots, Func<T, Seq<T>> children, Func<T, Key> key,
        Func<T, Key, bool> open, Option<Func<T, bool>> kept = default, Option<Func<T, Seq<Key>, Key>> address = default) {
        return Level(roots, 0, [], []);

        Seq<OutlineRow<T>> Level(Seq<T> items, int depth, Seq<Key> prefix, HashSet<Key> ancestors) {
            Seq<(OutlineRow<T> Head, Seq<OutlineRow<T>> Tail)> entries = toSeq(items.Map(item => (Item: item, Key: key(item))).DistinctBy(static entry => entry.Key))
                .Filter(entry => !ancestors.Contains(entry.Key))
                .Choose(entry => Visit(entry.Item, depth, prefix.Add(entry.Key), ancestors.TryAdd(entry.Key))).Strict();
            return entries.Map((entry, index) => (entry.Head with { Position = index + 1, SetSize = entries.Count }).Cons(entry.Tail)).Flatten().Strict();
        }

        Option<(OutlineRow<T> Head, Seq<OutlineRow<T>> Tail)> Visit(T item, int depth, Seq<Key> path, HashSet<Key> seen) {
            Key at = address.Map(scoped => scoped(item, path)).IfNone(() => path[^1]);
            bool expanded = open(item, at);
            Seq<T> kids = children(item).Filter(child => !seen.Contains(key(child))).Strict();
            Seq<OutlineRow<T>> descendants = expanded ? Level(kids, depth + 1, path, seen) : [];
            bool branches = kept.Match(Some: matches => expanded ? !descendants.IsEmpty : AnyMatch(kids, matches, seen), None: () => !kids.IsEmpty);
            return branches || kept.ForAll(matches => matches(item))
                ? Some((new OutlineRow<T>(item, at, depth, branches ? DisclosureState.Of(expanded) : DisclosureState.Leaf) { ChildCount = kids.Count, Path = path }, descendants)) : None;
        }

        bool AnyMatch(Seq<T> items, Func<T, bool> matches, HashSet<Key> seen)
            => items.Exists(item => {
                Key at = key(item);
                return !seen.Contains(at) && (matches(item) || AnyMatch(children(item), matches, seen.TryAdd(at)));
            });
    }
}

[SmartEnum]
public sealed partial class DisclosureState {
    public static readonly DisclosureState Leaf = new(None);
    public static readonly DisclosureState Closed = new(expanded: false);
    public static readonly DisclosureState Open = new(expanded: true);

    internal Option<bool> Expanded { get; }

    public static View Spacer { get; } = new View.Layers { Style = new(StyleRole.Chevron) { Opacity = Fraction.MinValue } };

    public static DisclosureState Of(bool open) => open ? Open : Closed;

    internal static HashSet<StyleState> Marks(bool expanded, bool enabled)
        => HashSet<StyleState>().Union(expanded ? [StyleState.Chosen] : []).Union(enabled ? [] : [StyleState.Disabled]);

    public View Drawn(Option<IO<Unit>> toggle, Option<Key> owner = default, Option<string> label = default)
        => Expanded.Map(shown => (View)new View.Layers {
            Key = owner.Map(static key => new Key.Named(nameof(Disclosure)).Under(key)),
            Style = new(StyleRole.Chevron) { States = Marks(shown, toggle.IsSome) },
            Spoken = Accessible.Derived with { Role = AccessRole.Disclosure, Label = label, Expanded = shown },
            Behavior = Behavior.None with { Interaction = toggle.Map(static run => (Interaction)new Interaction.Press(_ => run)) },
        }).IfNone(Spacer);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Keyed {
    internal static HashMap<TKey, TValue> Index<TKey, TValue>(System.Collections.Generic.IEnumerable<(TKey Key, TValue Value)> entries) where TKey : notnull
        => HashMap<TKey, TValue>().TryAddRange(entries);

    internal static Key Address(Seq<Key> path, bool scopeDescendants)
        => scopeDescendants && path is [_, _, ..] ? Key.Composed(path) : path[^1];

    internal static Bound<Selection> Chosen<T>(Bound<T> value, Func<T, Option<Key>> key, Func<T, Key, Option<T>> pick) where T : notnull
        => value.Focused(held => Some<Selection>(new Selection.One(key(held))),
            (held, chosen) => chosen.Lead.Bind(lead => pick(held, lead)).ToFin(Fault.Of(SkiaReason.Missing, value.Key)));

    internal static Option<IO<Unit>> Toggled(Bound<HashSet<Key>> opened, Key key)
        => opened.Settable ? Some(opened.Edited(new Edit<HashSet<Key>>(EditPhase.Commit, held => held.SymmetricExcept([key])) { Value = opened.Value.IfNone([]) })) : None;

    internal static Snapshot<T> Held<T>(Seq<T> targets, QuantityFormat format, Option<Func<Edit<T>, IO<Unit>>> edited) where T : notnull
        => new(targets, (property, edit) => edited.Map(run => run(edit)).IfNone(() => IO.fail<Unit>(Fault.Of(EditingReason.ReadOnly, property.Key)))) {
            Format = format,
            Locked = edited.IsSome ? [] : [new Key.Path([])],
        };

    internal static Option<Seq<Key>> Placed(Seq<Key> order, Seq<Key> moving, Key target, Placement placement) {
        HashSet<Key> lifted = toHashSet(moving);
        Seq<Key> picked = order.Filter(lifted.Contains).Strict();
        Seq<Key> rest = order.Filter(key => !lifted.Contains(key)).Strict();
        return placement == Placement.Inside || picked.IsEmpty ? None : rest.Position(target)
            .Map(index => placement == Placement.After ? index + 1 : index).Map(index => rest.Take(index) + picked + rest.Skip(index));
    }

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
