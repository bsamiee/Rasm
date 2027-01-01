using System.ComponentModel;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Interactions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CollectionItem<T>(T item, CollectionContents<T> contents, Seq<Func<T, CellValue>> cells) where T : notnull {
    internal T Value { get; } = item;
    internal Option<SearchMatch> Match { get; } = contents.Matched.Bind(read => read(item));

    internal float Weight { get; } = contents.Weight.Map(read => read(item)).IfNone(1f);
    internal float Score => Match.Map(static match => (float)match.Score).IfNone(float.NegativeInfinity);
    internal Item<T> Face => field ??= contents.Face(Value).In(contents.Format.Culture);

    internal IndexEntry Index => field ??= contents.Indexed.Map(read => read(Value)) switch {
        var stated when cells.IsEmpty => stated.IfNone(() => Face.Index),
        var stated => new IndexEntry(cells.Choose(read => read(Value).Text).Strict() + stated.Map(static entry => entry.Texts).IfNone([])) {
            Section = stated.Bind(static entry => entry.Section),
            Pinned = stated.Exists(static entry => entry.Pinned),
        },
    };

    internal bool Answers => contents.Asked.Terms.IsEmpty || Match.IsSome || contents.Asked.Matches(Index.Texts, contents.Format.Culture);

    internal float BodyHeight(BuildContext context)
        => Face.Body.Sum(group => group.Rows.Count * context.Theme.Control + (group.Name.IsSome ? context.Length(StyleRole.Header, LengthProperty.Extent) : 0f));
}

internal sealed record CollectionContents<T>(Func<T, Item<T>> Face, Func<T, Key> Identity, Func<T, bool> Holds, Search Asked, QuantityFormat Format) where T : notnull {
    internal Option<Func<T, IndexEntry>> Indexed { get; init; }
    internal Option<Func<T, Option<SearchMatch>>> Matched { get; init; }
    internal Option<Func<T, float>> Weight { get; init; }
    internal Option<Func<T, Seq<T>>> Children { get; init; }
    internal bool ScopeDescendants { get; init; }
    internal Option<Func<T, Key>> Grouped { get; init; }
    internal Option<(HashSet<Key> Keys, Option<Key> Owner)> Unfolded { get; init; }
    internal Seq<Column<T>> Fields { get; init; }
    internal Seq<(Column<T> Column, ColumnLayout Layout)> Shown { get; init; }
    internal Seq<(Column<T> Column, ListSortDirection Direction)> Sorts { get; init; }
    internal Seq<T> Items { get; init; }

    internal Option<(Key Key, T Value)> First() {
        return Children.IsSome || Grouped.IsSome || !Sorts.IsEmpty ? Rowed().First : Best();

        Option<(Key Key, T Value)> Best() {
            Seq<CollectionItem<T>> held = Paired(Items.Filter(Holds), Cells);
            return (Matched.Bind(_ => Optional(held.MaxBy(static item => item.Score)).Filter(static item => item.Match.IsSome))
                || held.Find(static item => item.Answers)).Map(item => (Identity(item.Value), item.Value));
        }
    }

    private Seq<Func<T, CellValue>> Cells => Shown.Choose(held => held.Column.Values(Format)).Strict();
    private Seq<CollectionItem<T>> Paired(Seq<T> items, Seq<Func<T, CellValue>> cells)
        => items.Map(item => new CollectionItem<T>(item, this, cells)).Filter(static item => item.Weight is > 0f and < float.PositiveInfinity);

    internal CollectionRows<T> Rowed() {
        Seq<Func<T, CellValue>> cells = Cells;
        Seq<Func<System.Collections.Generic.IEnumerable<CollectionItem<T>>, IOrderedEnumerable<CollectionItem<T>>>> orders = Sorts.Choose(sort =>
            sort.Column.Order.Map(order => By(static held => held.Value, sort.Direction is ListSortDirection.Descending ? (left, right) => order(right, left) : order))
                || sort.Column.Values(Format).Map(read => By(held => read(held.Value), CellValue.By(sort.Direction, Format.Culture.CompareInfo)))).Strict();
        Seq<CollectionItem<T>> roots = Paired(Items.Filter(Holds), cells);
        Seq<OutlineRow<CollectionItem<T>>> rows = Children.Match(
            Some: children => OutlineRow<CollectionItem<T>>.Flatten(Ordered(roots.Strict()), held => Ordered(Paired(children(held.Value), cells).Strict()), held => Identity(held.Value),
                (_, key) => Opens(key), Asked.Terms.IsEmpty ? None : Some<Func<CollectionItem<T>, bool>>(static held => held.Answers), ScopeDescendants)
                .Distinct(static row => row.Key).Strict(),
            None: () => OutlineRow<CollectionItem<T>>.Listed(Ordered(roots.Filter(static held => held.Answers).Strict()), held => Identity(held.Value)));
        bool ranked = !orders.IsEmpty || (Matched.IsSome && rows.Exists(static row => row.Item.Match.IsSome));
        return new CollectionRows<T>(rows switch {
            [] => [],
            _ when Grouped.IsNone && (ranked || Children.IsSome) => [Section(None, rows)],
            _ => toSeq(rows.GroupBy(row => Headed(row.Above.Head.IfNone(row.Item)), (heading, held) => Section(heading, toSeq(held).Strict()))).Strict(),
        }) { Ranked = ranked };

        CollectionSection<T> Section(Option<(Option<Key> Group, string Name)> heading, Seq<OutlineRow<CollectionItem<T>>> items) {
            bool open = heading.Bind(static title => title.Group).ForAll(Opens);
            return new(heading, open, items.Choose(static row => row.Depth is 0 ? Some(row.Item.Value) : None), open ? items : []);
        }

        Seq<CollectionItem<T>> Ordered(Seq<CollectionItem<T>> items)
            => !orders.IsEmpty ? toSeq(orders.Tail.Fold(orders[0](items), static (held, order) => order(held))).Strict()
                : Matched.IsSome && items.Exists(static held => held.Match.IsSome)
                    ? toSeq(items.OrderByDescending(static held => held.Score)).Strict() : items;

        Option<(Option<Key> Group, string Name)> Headed(CollectionItem<T> root)
            => Grouped.Map(of => of(root.Value)).Map<(Option<Key> Group, string Name)>(static key => (Some(key), key.Identifier))
                || root.Index.Section.Map<(Option<Key> Group, string Name)>(static name => (None, name));

        static Func<System.Collections.Generic.IEnumerable<CollectionItem<T>>, IOrderedEnumerable<CollectionItem<T>>> By<TOrder>(Func<CollectionItem<T>, TOrder> key, Comparison<TOrder> compare) {
            System.Collections.Generic.Comparer<TOrder> comparer = System.Collections.Generic.Comparer<TOrder>.Create(compare);
            return items => items is IOrderedEnumerable<CollectionItem<T>> sorted ? sorted.CreateOrderedEnumerable(key, comparer, descending: false) : items.OrderBy(key, comparer);
        }
    }

    private bool Opens(Key key) => !Asked.Terms.IsEmpty || Unfolded.ForAll(held => held.Keys.Contains(held.Owner.Map(key.Under).IfNone(key)));
}

internal sealed record CollectionSection<T>(Option<(Option<Key> Group, string Name)> Heading, bool Open, Seq<T> Found, Seq<OutlineRow<CollectionItem<T>>> Rows) where T : notnull;

internal sealed class CollectionRows<T>(Seq<CollectionSection<T>> sections) where T : notnull {
    internal Seq<CollectionSection<T>> Sections { get; } = sections;
    internal Seq<OutlineRow<CollectionItem<T>>> Rows { get; } = sections is [var only] ? only.Rows : sections.Bind(static section => section.Rows).Strict();
    internal bool Ranked { get; init; }
    internal Option<(Key Key, T Value)> First => Rows.Head.Map(static row => (row.Key, row.Item.Value));

    internal Seq<Key> Keys => field = field.IsEmpty ? Rows.Map(static row => row.Key).Strict() : field;
    internal HashSet<Key> Ends => field = field.IsEmpty ? toHashSet(Sections.Choose(static section => section.Rows.Last).Map(static row => row.Key)) : field;
    internal Interaction.Choose Choice => field ??= new(Keys);

    internal HashMap<Key, (OutlineRow<CollectionItem<T>> Row, int Index)> ByKey
        => field = field.IsEmpty ? Keyed.Index(Rows.Map(static (row, index) => (row.Key, (row, index)))) : field;

    internal Option<T> Find(Key key) => ByKey.Find(key).Map(static entry => entry.Row.Item.Value);
}

internal sealed record OutlineRow<T>(T Item, Key Key, Option<bool> Expanded) where T : notnull {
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
        => toSeq(Enumerable.Repeat(Buttons.Disclosure(None), Depth)).Add(Buttons.Disclosure(Expanded, Expanded.Bind(_ => toggle(Key)), Key, label));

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
        Seq<(T Item, Key Key)> keyed = items.Map(item => (Item: item, Key: identity(item))).Distinct(static entry => entry.Key).Strict();
        return keyed.Map((entry, index) => new OutlineRow<T>(entry.Item, entry.Key, None) { Position = index + 1, SetSize = keyed.Count }).Strict();
    }

    internal static Seq<OutlineRow<T>> Flatten(Seq<T> roots, Func<T, Seq<T>> children, Func<T, Key> key,
        Func<T, Key, bool> open, Option<Func<T, bool>> kept = default, bool scoped = false) {
        return Level(KeyedItems(roots, []), [], [], []);

        Seq<(T Item, Key Key)> KeyedItems(Seq<T> items, HashSet<Key> ancestors)
            => items.Map(item => (Item: item, Key: key(item))).Filter(entry => !ancestors.Contains(entry.Key)).Distinct(static entry => entry.Key);

        Seq<OutlineRow<T>> Level(Seq<(T Item, Key Key)> items, Seq<T> above, Seq<Key> prefix, HashSet<Key> ancestors) {
            Seq<(OutlineRow<T> Head, Seq<OutlineRow<T>> Tail)> entries = items.Choose(entry => Visit(entry.Item, above, prefix.Add(entry.Key), ancestors.TryAdd(entry.Key))).Strict();
            return entries.Map((entry, index) => (entry.Head with { Position = index + 1, SetSize = entries.Count }).Cons(entry.Tail)).Flatten().Strict();
        }

        Option<(OutlineRow<T> Head, Seq<OutlineRow<T>> Tail)> Visit(T item, Seq<T> above, Seq<Key> path, HashSet<Key> seen) {
            Key at = Keyed.Address(path, scoped);
            bool expanded = open(item, at);
            Seq<(T Item, Key Key)> kids = KeyedItems(children(item), seen).Strict();
            Seq<OutlineRow<T>> descendants = expanded ? Level(kids, above.Add(item), path, seen) : [];
            bool branches = kept.Match(Some: matches => expanded ? !descendants.IsEmpty : AnyMatch(kids, matches, seen), None: () => !kids.IsEmpty);
            return branches || kept.ForAll(matches => matches(item))
                ? Some((new OutlineRow<T>(item, at, branches ? Some(expanded) : None) { Above = above, ChildCount = kids.Count, Path = path }, descendants)) : None;
        }

        bool AnyMatch(Seq<(T Item, Key Key)> items, Func<T, bool> matches, HashSet<Key> seen)
            => items.Exists(entry => {
                HashSet<Key> path = seen.TryAdd(entry.Key);
                return matches(entry.Item) || AnyMatch(KeyedItems(children(entry.Item), path), matches, path);
            });
    }
}
