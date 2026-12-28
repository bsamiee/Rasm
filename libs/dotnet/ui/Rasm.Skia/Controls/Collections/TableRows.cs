using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Traversals;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record TableEntry<T> where T : notnull {
    internal sealed record Heading(Key Key, Seq<T> Rows) : TableEntry<T>;

    internal sealed record Datum(T Value) : TableEntry<T>;
}

internal sealed record TableContents<T>(Func<T, Key> Identity, Seq<Column<T>> Shown,
    Seq<(Column<T> Column, ListSortDirection Direction)> Sorts, Search Asked, QuantityFormat Format) where T : notnull {
    internal Option<Func<T, Option<SearchMatch>>> Matched { get; init; }
    internal Option<Func<T, Seq<T>>> Children { get; init; }
    internal Option<Func<T, Key>> Group { get; init; }
    internal HashSet<Key> Open { get; init; }
    internal bool ScopeDescendants { get; init; }
    internal Seq<T> Items { get; init; }
}

internal sealed class TableRows<T> where T : notnull {
    private readonly Seq<Func<T, CellValue>> _values;
    private readonly Lazy<Seq<T>> _found;

    internal Seq<Key> Keys { get; }
    internal Seq<Key> Selectable { get; }
    internal Seq<T> Found => _found.Value;
    internal HashMap<Key, (OutlineRow<TableEntry<T>> Row, int Index, int Number)> ByKey { get; }

    internal TableRows(TableContents<T> contents) {
        _values = contents.Shown.Choose(column => column.Values(contents.Format)).Strict();
        Func<Seq<T>, Seq<T>> sort = Sorter(contents);
        _found = new(() => sort(contents.Items.Filter(Kept)).Strict());
        Seq<OutlineRow<TableEntry<T>>> rows = contents is { Children.IsNone: true, Group.IsNone: true }
            ? OutlineRow<TableEntry<T>>.Listed(Found.Map(Entered), Identified)
            : toSeq(Outlined(sort(contents.Items)).DistinctBy(static row => row.Key)).Strict();
        Keys = rows.Map(static row => row.Key).Strict();
        Selectable = rows.Filter(static row => row.Item is TableEntry<T>.Datum).Map(static row => row.Key).Strict();
        ByKey = Keyed.Index(rows.Offsets((Index: 1, Number: 1),
            static (at, row) => (Index: at.Index + 1, Number: row.Item is TableEntry<T>.Datum ? at.Number + 1 : at.Number),
            static (row, at) => (row.Key, (row, at.Index, at.Number))));

        bool Kept(T item)
            => contents.Asked.Terms.IsEmpty || contents.Matched.Exists(read => read(item).IsSome)
                || contents.Asked.Matches(_values.Choose(read => read(item).Text), contents.Format.Culture);

        static TableEntry<T> Entered(T item) => new TableEntry<T>.Datum(item);

        Key Identified(TableEntry<T> entry)
            => entry switch {
                TableEntry<T>.Heading { Key: var key } => new Key.Named(nameof(TableContents<>.Group)).Under(key),
                TableEntry<T>.Datum { Value: var item } => contents.Identity(item),
            };

        Seq<OutlineRow<TableEntry<T>>> Outlined(Seq<T> sorted)
            => OutlineRow<TableEntry<T>>.Flatten(
                contents.Group.Map(of => toSeq(sorted.GroupBy(of)).Map<TableEntry<T>>(static group => new TableEntry<T>.Heading(group.Key, toSeq(group))))
                    .IfNone(() => sorted.Map(Entered)),
                entry => entry switch {
                    TableEntry<T>.Heading { Rows: var held } => held.Map(Entered),
                    TableEntry<T>.Datum { Value: var item } => contents.Children.Map(children => sort(children(item)).Map(Entered)).IfNone([]),
                },
                Identified,
                (entry, key) => !contents.Asked.Terms.IsEmpty || contents.Open.Contains(entry is TableEntry<T>.Heading { Key: var group } ? group : key),
                contents.Asked.Terms.IsEmpty && contents.Group.IsNone ? None
                    : Some<Func<TableEntry<T>, bool>>(entry => entry is TableEntry<T>.Datum { Value: var item } && Kept(item)),
                contents.ScopeDescendants ? Some<Func<TableEntry<T>, Seq<Key>, Key>>((entry, path) => entry is TableEntry<T>.Heading ? path[^1]
                    : Keyed.Address(contents.Group.IsSome ? path.Tail : path, scopeDescendants: true)) : None);
    }

    internal Option<string> Named(T item) => _values.Head.Bind(read => read(item).Text);

    private static Func<Seq<T>, Seq<T>> Sorter(TableContents<T> contents) {
        Seq<Func<System.Collections.Generic.IEnumerable<T>, IOrderedEnumerable<T>>> orders = contents.Sorts.Choose(sort =>
            sort.Column.Order.Map(order => By<T>(static row => row, sort.Direction is ListSortDirection.Descending ? (left, right) => order(right, left) : order))
                || sort.Column.Values(contents.Format).Map(read => By(read, CellValue.By(sort.Direction, contents.Format.Culture.CompareInfo)))).Strict();
        return orders.IsEmpty
            ? contents.Matched.Map<Func<Seq<T>, Seq<T>>>(static matched => rows => rows.Ranked(matched)).IfNone(static rows => rows)
            : rows => toSeq(orders.Tail.Fold(orders[0](rows), static (held, order) => order(held)));

        static Func<System.Collections.Generic.IEnumerable<T>, IOrderedEnumerable<T>> By<TOrder>(Func<T, TOrder> key, Comparison<TOrder> compare) {
            System.Collections.Generic.Comparer<TOrder> comparer = System.Collections.Generic.Comparer<TOrder>.Create(compare);
            return rows => rows is IOrderedEnumerable<T> sorted ? sorted.CreateOrderedEnumerable(key, comparer, descending: false) : rows.OrderBy(key, comparer);
        }
    }
}
