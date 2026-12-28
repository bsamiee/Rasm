using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CollectionItem<T> where T : notnull {
    private readonly CollectionContents<T> _contents;

    internal T Item { get; }
    internal Option<SearchMatch> Match { get; }
    internal Item<T> Face => field ??= _contents.Face(Item).In(_contents.Culture);
    internal IndexEntry Index => field ??= _contents.Indexed.Map(read => read(Item)).IfNone(() => Face.Index);

    internal CollectionItem(T item, CollectionContents<T> contents) => (Item, _contents, Match) = (item, contents, contents.Matched.Bind(read => read(item)));

    internal bool Answers => _contents.Asked.Terms.IsEmpty || Match.IsSome || _contents.Asked.Matches(Index.Texts, _contents.Culture);
}

internal sealed record CollectionContents<T>(Func<T, Item<T>> Face, Func<T, Key> Identity, Func<T, bool> Holds, Search Asked, CultureInfo Culture) where T : notnull {
    internal Option<Func<T, IndexEntry>> Indexed { get; init; }
    internal Option<Func<T, Option<SearchMatch>>> Matched { get; init; }
    internal Option<Func<T, Seq<T>>> Children { get; init; }
    internal bool ScopeDescendants { get; init; }
    internal bool Sectioned { get; init; }
    internal HashSet<Key> Unfolded { get; init; }
    internal Option<Key> Owner { get; init; }
    internal Seq<T> Items { get; init; }

    private Seq<CollectionItem<T>> Held => Items.Filter(Holds).Map(Paired);

    private CollectionItem<T> Paired(T item) => new(item, this);

    internal CollectionRows<T> Rowed()
        => Children.Match(
            Some: children => new CollectionRows<T>(OutlineRow<CollectionItem<T>>.Flatten(Held, held => children(held.Item).Map(Paired), held => Identity(held.Item),
                (_, key) => !Asked.Terms.IsEmpty || Unfolded.Contains(Owner.Map(key.Under).IfNone(key)),
                Asked.Terms.IsEmpty ? None : Some<Func<CollectionItem<T>, bool>>(static held => held.Answers),
                ScopeDescendants ? Some<Func<CollectionItem<T>, Seq<Key>, Key>>(static (_, path) => Keyed.Address(path, scopeDescendants: true)) : None)),
            None: () => {
                Seq<CollectionItem<T>> found = Held.Filter(static held => held.Answers).Strict();
                bool ranked = found.Exists(static held => held.Match.IsSome);
                return new CollectionRows<T>(OutlineRow<CollectionItem<T>>.Listed(ranked ? found.Ranked(static held => held.Match) : found, held => Identity(held.Item)),
                    sectioned: Sectioned && !ranked) { Ranked = ranked };
            });
}

internal sealed class CollectionRows<T> where T : notnull {
    internal Seq<OutlineRow<CollectionItem<T>>> Rows { get; }
    internal Seq<Key> Keys => field = field.IsEmpty ? Rows.Map(static row => row.Key).Strict() : field;
    internal bool Ranked { get; init; }
    internal Seq<(Option<string> Name, Seq<OutlineRow<CollectionItem<T>>> Rows)> Sections { get; }
    internal HashMap<Key, (OutlineRow<CollectionItem<T>> Row, int Index)> ByKey
        => field = field.IsEmpty ? Keyed.Index(Rows.Map(static (row, index) => (row.Key, (row, index)))) : field;

    internal CollectionRows(Seq<OutlineRow<CollectionItem<T>>> rows, bool sectioned = false) {
        Seq<OutlineRow<CollectionItem<T>>> held = toSeq(rows.DistinctBy(static row => row.Key)).Strict();
        Sections = held.IsEmpty ? [] : !sectioned ? [(None, held)]
            : toSeq(held.GroupBy(static row => row.Item.Index.Section, static (name, section) => (name, toSeq(section).Strict()))).Strict();
        Rows = sectioned ? Sections.Bind(static section => section.Rows).Strict() : held;
    }

    internal Option<T> Find(Key key) => ByKey.Find(key).Map(static entry => entry.Row.Item.Item);

    internal static View Heading(string name, Key first, int count, CultureInfo culture)
        => new View.Flex(PhysicalAxis.Horizontal, new View.Text(name) { Role = TypeRole.Label, MaxLines = 1 }, CommandAppearance.Badge(count.ToString("N0", culture))) {
            Key = new Key.Named(nameof(StyleRole.Section)).Under(first),
            Align = UnitPoint.Leading,
            Style = StyleRole.Header,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Heading,
                Label = name,
                Help = Readout.Words.Write(culture, "Item.Count", ("count", count)),
            },
        };

    internal View.List Windowed(Option<View> addition, CultureInfo culture, Func<OutlineRow<CollectionItem<T>>, bool, View> draw,
        Func<OutlineRow<CollectionItem<T>>, bool, float> estimate, float fallback) {
        HashSet<Key> ends = toHashSet(Sections.Choose(static section => section.Rows.Last).Map(static row => row.Key));
        return Lined(Sections.Map(section => (section.Name.Map(name => Heading(name, section.Rows[0].Key, section.Rows.Count, culture)), section.Rows.Map(static row => row.Key))), addition,
            key => ByKey.Find(key).Map(entry => draw(entry.Row, ends.Contains(key))), key => ByKey.Find(key).Map(entry => estimate(entry.Row, ends.Contains(key))), fallback);
    }

    internal static View.List Lined(Seq<(Option<View> Heading, Seq<Key> Lines)> sections, Option<View> addition,
        Func<Key, Option<View>> draw, Func<Key, Option<float>> estimate, float fallback) {
        Seq<(Option<View> Heading, Seq<Key> Lines)> headed = sections.Strict();
        HashMap<Key, View> extras = Keyed.Index((headed.Choose(static section => section.Heading) + addition.ToSeq()).Choose(static view => view.Key.Map(key => (key, view))));
        return new View.List(PhysicalAxis.Vertical,
            (headed.Bind(static section => section.Heading.Bind(static view => view.Key).ToSeq() + section.Lines) + addition.Bind(static view => view.Key).ToSeq()).Strict(),
            key => (draw(key) || extras.Find(key)).IfNone(View.Empty)) {
            Estimate = Some<Func<Key, float>>(key => estimate(key).IfNone(fallback)),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }
}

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
