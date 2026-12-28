using System.ComponentModel;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Interactions;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CollectionItem<T> where T : notnull {
    private readonly CollectionContents<T> _contents;
    private readonly Seq<Func<T, CellValue>> _cells;

    internal T Item { get; }
    internal Option<SearchMatch> Match { get; }
    internal Item<T> Face => field ??= _contents.Face(Item).In(_contents.Format.Culture);
    internal IndexEntry Index => field ??= (_contents.Indexed.Map(read => read(Item)), _cells.Choose(read => read(Item).Text).Strict()) switch {
        (var stated, { IsEmpty: true }) => stated.IfNone(() => Face.Index),
        (var stated, var written) => new IndexEntry(written + stated.Map(static entry => entry.Texts).IfNone([])) {
            Section = stated.Bind(static entry => entry.Section),
            Pinned = stated.Exists(static entry => entry.Pinned),
        },
    };

    internal CollectionItem(T item, CollectionContents<T> contents, Seq<Func<T, CellValue>> cells)
        => (Item, _contents, _cells, Match) = (item, contents, cells, contents.Matched.Bind(read => read(item)));

    internal bool Answers => _contents.Asked.Terms.IsEmpty || Match.IsSome || _contents.Asked.Matches(Index.Texts, _contents.Format.Culture);
}

internal sealed record CollectionContents<T>(Func<T, Item<T>> Face, Func<T, Key> Identity, Func<T, bool> Holds, Search Asked, QuantityFormat Format) where T : notnull {
    internal Option<Func<T, IndexEntry>> Indexed { get; init; }
    internal Option<Func<T, Option<SearchMatch>>> Matched { get; init; }
    internal Option<Func<T, Seq<T>>> Children { get; init; }
    internal bool ScopeDescendants { get; init; }
    internal Option<Func<T, Key>> Grouped { get; init; }
    internal Option<(HashSet<Key> Keys, Option<Key> Owner)> Unfolded { get; init; }
    internal Seq<Column<T>> Columns { get; init; }
    internal Seq<(Column<T> Column, ListSortDirection Direction)> Sorts { get; init; }
    internal Seq<T> Items { get; init; }

    internal CollectionRows<T> Rowed() {
        Seq<Func<T, CellValue>> cells = Columns.Choose(column => column.Values(Format)).Strict();
        Seq<Func<System.Collections.Generic.IEnumerable<CollectionItem<T>>, IOrderedEnumerable<CollectionItem<T>>>> orders = Sorts.Choose(sort =>
            sort.Column.Order.Map(order => By<T>(static held => held.Item, sort.Direction is ListSortDirection.Descending ? (left, right) => order(right, left) : order))
                || sort.Column.Values(Format).Map(read => By(held => read(held.Item), CellValue.By(sort.Direction, Format.Culture.CompareInfo)))).Strict();
        Seq<OutlineRow<CollectionItem<T>>> rows = Children.Match(
            Some: children => toSeq(OutlineRow<CollectionItem<T>>.Flatten(Ordered(Paired(Items.Filter(Holds))), held => Ordered(Paired(children(held.Item))), held => Identity(held.Item),
                (_, key) => Opens(key), Asked.Terms.IsEmpty ? None : Some<Func<CollectionItem<T>, bool>>(static held => held.Answers), ScopeDescendants)
                .DistinctBy(static row => row.Key)).Strict(),
            None: () => OutlineRow<CollectionItem<T>>.Listed(Ordered(Paired(Items.Filter(Holds)).Filter(static held => held.Answers).Strict()), held => Identity(held.Item)));
        bool ranked = !orders.IsEmpty || rows.Exists(static row => row.Item.Match.IsSome);
        return new CollectionRows<T>(toSeq(rows.GroupBy(row => Headed(row.Above.Head.IfNone(row.Item)), static (heading, held) => (Heading: heading, Rows: toSeq(held).Strict()))).Map(section => {
            bool open = section.Heading.Bind(static heading => heading.Group).ForAll(Opens);
            return new CollectionSection<T>(section.Heading, open, section.Rows.Filter(static row => row.Depth is 0).Map(static row => row.Item.Item), open ? section.Rows : []);
        }).Strict()) { Ranked = ranked };

        Seq<CollectionItem<T>> Paired(Seq<T> items) => items.Map(item => new CollectionItem<T>(item, this, cells)).Strict();

        Seq<CollectionItem<T>> Ordered(Seq<CollectionItem<T>> items)
            => !orders.IsEmpty ? toSeq(orders.Tail.Fold(orders[0](items), static (held, order) => order(held))).Strict()
                : items.Exists(static held => held.Match.IsSome) ? items.Ranked(static held => held.Match) : items;

        Option<(Option<Key> Group, string Name)> Headed(CollectionItem<T> root)
            => Grouped.Map(of => of(root.Item)).Map<(Option<Key> Group, string Name)>(static key => (Some(key), key.Identifier))
                || (ranked || Children.IsSome ? None : root.Index.Section).Map<(Option<Key> Group, string Name)>(static name => (None, name));

        static Func<System.Collections.Generic.IEnumerable<CollectionItem<T>>, IOrderedEnumerable<CollectionItem<T>>> By<TOrder>(Func<CollectionItem<T>, TOrder> key, Comparison<TOrder> compare) {
            System.Collections.Generic.Comparer<TOrder> comparer = System.Collections.Generic.Comparer<TOrder>.Create(compare);
            return items => items is IOrderedEnumerable<CollectionItem<T>> sorted ? sorted.CreateOrderedEnumerable(key, comparer, descending: false) : items.OrderBy(key, comparer);
        }
    }

    [Description("Folds stay open where nothing keeps which of them a person opened")]
    private bool Opens(Key key) => !Asked.Terms.IsEmpty || Unfolded.ForAll(held => held.Keys.Contains(held.Owner.Map(key.Under).IfNone(key)));
}

internal sealed record CollectionSection<T>(Option<(Option<Key> Group, string Name)> Heading, bool Open, Seq<T> Found, Seq<OutlineRow<CollectionItem<T>>> Rows) where T : notnull;

internal sealed class CollectionRows<T>(Seq<CollectionSection<T>> sections) where T : notnull {
    internal Seq<CollectionSection<T>> Sections { get; } = sections;
    internal Seq<OutlineRow<CollectionItem<T>>> Rows { get; } = sections.Bind(static section => section.Rows).Strict();
    internal Seq<Key> Keys => field = field.IsEmpty ? Rows.Map(static row => row.Key).Strict() : field;
    [Description("The choice every build starts from, which keeps the set of its keys")]
    internal Interaction.Choose Choice => field ??= new(Keys);
    [Description("Whether a search or a column decides the order, so that a drag cannot")]
    internal bool Ranked { get; init; }
    internal HashMap<Key, (OutlineRow<CollectionItem<T>> Row, int Index)> ByKey
        => field = field.IsEmpty ? Keyed.Index(Rows.Map(static (row, index) => (row.Key, (row, index)))) : field;

    [Description("Every item that answers, in folded sections too")]
    internal Seq<T> Found => Sections.Bind(static section => section.Found);

    internal Option<T> Find(Key key) => ByKey.Find(key).Map(static entry => entry.Row.Item.Item);

    internal CollectionRows<T> Only(Func<T, bool> kept)
        => new(Sections.Map(section => section with { Rows = section.Rows.Filter(row => kept(row.Item.Item)).Strict() }).Strict()) { Ranked = Ranked };
}

internal sealed record OutlineRow<T>(T Item, Key Key, DisclosureState Disclosure) where T : notnull {
    internal Seq<T> Above { get; init; }
    internal int ChildCount { get; init; }
    internal Seq<Key> Path { get; init; } = [Key];
    internal int Position { get; init; }
    internal int SetSize { get; init; }

    internal int Depth => Above.Count;

    internal AccessibilityProperties Placed(bool hierarchical, bool selected = false)
        => new() {
            Level = hierarchical ? Depth + 1 : None,
            PositionInSet = Position > 0 ? Position : None,
            SetSize = SetSize > 0 ? SetSize : None,
            Selected = selected,
        };

    internal Option<View> Count(CultureInfo culture)
        => ChildCount > 0 ? Some(CommandAppearance.Badge(culture.Figure(ChildCount)) with {
            Accessibility = new() { Label = Readout.Words.Write(culture, "Item.Count", ("count", ChildCount)) },
        }) : None;

    internal Seq<View> Indented(Func<Key, Option<IO<Unit>>> toggle, Option<string> label = default)
        => toSeq(Enumerable.Repeat(DisclosureState.Spacer, Depth)).Add(Disclosure.Drawn(toggle(Key), Key, label));

    [Description("Changes or drops the items the paths lead to, and hands their parents the children that are left")]
    internal static Fin<Seq<T>> Rewritten(Seq<T> items, Seq<Seq<Key>> paths, Func<T, Key> key, Option<(Func<T, Seq<T>> Read, Func<T, Seq<T>, Fin<T>> Write)> children, Func<T, Fin<Option<T>>> change) {
        ILookup<Key, Seq<Key>> branches = paths.Choose(static path => path.Head.Map(head => (head, path.Tail))).ToLookup(static branch => branch.head, static branch => branch.Tail);
        return items.Traverse(item => {
            Seq<Seq<Key>> tails = toSeq(branches[key(item)]).Strict();
            Fin<Option<T>> next = tails.Exists(static path => path.IsEmpty) ? change(item) : Some(item);
            return next.Bind(held =>
                (from value in held
                 from nested in children
                 where tails.Exists(static path => !path.IsEmpty)
                 let old = nested.Read(value).Strict()
                 select Rewritten(old, tails, key, children, change).Bind(updated => updated == old ? value : nested.Write(value, updated)).Map(Some)).IfNone(held));
        }).As().Map(static rewritten => rewritten.Somes().Strict());
    }

    internal static Seq<OutlineRow<T>> Listed(Seq<T> items, Func<T, Key> identity) {
        Seq<(T Item, Key Key)> keyed = toSeq(items.Map(item => (Item: item, Key: identity(item))).DistinctBy(static entry => entry.Key)).Strict();
        return keyed.Map((entry, index) => new OutlineRow<T>(entry.Item, entry.Key, DisclosureState.Leaf) { Position = index + 1, SetSize = keyed.Count }).Strict();
    }

    internal static Seq<OutlineRow<T>> Flatten(Seq<T> roots, Func<T, Seq<T>> children, Func<T, Key> key,
        Func<T, Key, bool> open, Option<Func<T, bool>> kept = default, bool scoped = false) {
        return Level(roots, [], [], []);

        Seq<OutlineRow<T>> Level(Seq<T> items, Seq<T> above, Seq<Key> prefix, HashSet<Key> ancestors) {
            Seq<(OutlineRow<T> Head, Seq<OutlineRow<T>> Tail)> entries = toSeq(items.Map(item => (Item: item, Key: key(item))).DistinctBy(static entry => entry.Key))
                .Filter(entry => !ancestors.Contains(entry.Key))
                .Choose(entry => Visit(entry.Item, above, prefix.Add(entry.Key), ancestors.TryAdd(entry.Key))).Strict();
            return entries.Map((entry, index) => (entry.Head with { Position = index + 1, SetSize = entries.Count }).Cons(entry.Tail)).Flatten().Strict();
        }

        Option<(OutlineRow<T> Head, Seq<OutlineRow<T>> Tail)> Visit(T item, Seq<T> above, Seq<Key> path, HashSet<Key> seen) {
            Key at = Keyed.Address(path, scoped);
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
