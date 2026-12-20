using System.ComponentModel;
using System.Globalization;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.SourceCode;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SuperLinq;

namespace Rasm.Skia.Controls.Collections;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColumnLayout(Key Column) {
    public bool Hidden { get; init; }
    public bool Pinned { get; init; }
}

public sealed record Column<T>(Key Key, string Name) where T : notnull {
    public Option<Icon> Icon { get; init; }
    public Option<Func<T, string>> Text { get; init; }
    public Option<Func<T, View>> Cell { get; init; }
    public Option<Comparison<T>> Order { get; init; }
    public Option<Func<T, Edit<string>, IO<Unit>>> Renamed { get; init; }
    public Option<Func<Seq<T>, View>> Footer { get; init; }
    public Sizing Width { get; init; } = Sizing.Fill;
    public Fraction Align { get; init; } = Fraction.MinValue;

    internal Option<Field<T>> Field { get; init; }

    public Column(Field<T> field) : this(field.Property.Key, field.Name.IfNone(field.Property.Name)) {
        Icon = field.Icon;
        Field = Some(field);
    }

    internal View Header => new View.Flex(PhysicalAxis.Horizontal, Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq().Add(new View.Text(Name) { Role = TypeRole.Label, MaxLines = 1 }));
}

public sealed record Table<T>(Content<Seq<T>> Rows, Func<T, Key> Identity, Seq<Column<T>> Columns) : View.Component where T : notnull {

    // --- [STATE]

    private static readonly Key s_sharedColumns = new Key.Named(nameof(Table<>) + nameof(Columns));

    public Option<Bound<Seq<(Key Column, ListSortDirection Direction)>>> Sort { get; init; }
    public Option<Bound<Seq<ColumnLayout>>> Layout { get; init; }
    public Option<Bound<HashMap<Key, float>>> Sized { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<Key, IO<Unit>>> Activated { get; init; }
    public Func<T, Seq<Command<Unit>>> Actions { get; init; } = static _ => [];
    public Option<Func<Key, Edit<T>, IO<Unit>>> Edited { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Option<Func<T, Seq<T>>> Children { get; init; }
    public Option<Func<T, Key>> Group { get; init; }
    public Option<Func<Key, Seq<T>, View>> GroupFace { get; init; }
    public Option<Bound<HashSet<Key>>> Open { get; init; }
    public Option<Func<Seq<Key>, Key, Placement, Fin<IO<Unit>>>> Moved { get; init; }
    public Option<Func<Key, float>> Estimate { get; init; }
    public bool Numbered { get; init; }
    public bool Follows { get; init; }

    private Seq<(Key Column, ListSortDirection Direction)> Sorts => Sort.Bind(static sort => sort.Value).IfNone([]);

    private HashMap<Key, float> Widths => Sized.Bind(static sized => sized.Value).IfNone([]);

    // --- [DRAWING]

    public override View Drawn(Context context) {
        HashMap<Key, Column<T>> columns = toHashMap(Columns.Map(static column => (column.Key, column)));
        Seq<(Column<T> Column, ColumnLayout Layout)> shown = toSeq(Layouted(Layout.Bind(static layout => layout.Value).IfNone([]))
            .Filter(static layout => !layout.Hidden).Choose(layout => columns.Find(layout.Column).Map(column => (Column: column, Layout: layout)))
            .OrderByDescending(static held => held.Layout.Pinned)).Strict();
        HashMap<Key, float> widths = Widths;
        Seq<Sizing> sizes = shown.Map(held => widths.Find(held.Column.Key).Bind(static width => Metric.Points.Validated(width).ToOption())
            .Map<Sizing>(width => new Sizing.Fixed(width) { Limits = held.Column.Width.Limits }).IfNone(held.Column.Width));
        Tracks tracks = new((Numbered ? Seq(Sizing.Content) : []) + sizes) { Shared = Key.Map(s_sharedColumns.Under).IfNone(s_sharedColumns) };
        Func<Seq<T>, Seq<T>> sort = Sorter(context, shown);
        Seq<T> sorted = sort(Rows.Current.IfNone([])).Strict();
        Seq<Func<T, Option<string>>> readers = shown.Choose(held => Printed(context, held.Column));
        bool Matches(T row) => Find.Terms.IsEmpty || readers.Exists(read => read(row).Exists(text => Find.Matches(text, context.Format.Culture)));
        Seq<T> filtered = sorted.Filter(Matches);
        Seq<OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> rows = Children.IsNone && Group.IsNone
            ? filtered.Map(row => new OutlineRow<Either<(Key Key, Seq<T> Rows), T>>(row, Identity(row), 0, DisclosureState.Leaf)).Strict()
            : Flattened(sorted, sort, Matches);
        Seq<Key> keys = rows.Map(static row => row.Key).Strict();
        int footer = keys.Count + 1;
        bool hasFooter = shown.Exists(static held => held.Column.Footer.IsSome);
        int offset = Numbered ? 1 : 0;
        int count = shown.Count + offset;
        Accessible grid = Accessible.Derived with {
            Role = Children.IsSome ? AccessRole.Tree : AccessRole.Grid,
            Grid = new AccessGrid { RowCount = hasFooter ? footer + 1 : footer, ColumnCount = count },
        };
        Func<Option<int>, View> number = CodeView.Numbers(Numbered ? rows.Filter(static row => row.Item.IsRight).Count : 0, context.Format.Culture);
        Seq<View> Gutter(Option<int> at) => Numbered ? [number(at) with {
            Style = new(StyleRole.Gutter),
            BoxSizing = new BoxSizing(Sizing.Content, Sizing.Fill) { Sticks = PhysicalAxis.Horizontal },
        }] : [];

        Grid Ruled(int index, Seq<View> cells) => new(tracks, [Gutter(None) + cells]) {
            Style = new(StyleRole.ListRow),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Row, Grid = new AccessGrid { RowIndex = index } },
        };
        Grid Header(Func<View, Key, View> member)
            => Ruled(0, shown.Map((held, index) => member(Head(context, held, index + offset), held.Column.Key)));
        View header = Sort.IsSome || Layout.IsSome
            ? new Opening(new Part.Choose(shown.Map(static held => held.Column.Key), Sorting(context, shown)) { Order = Arranging }.Drawn(Header),
                new Lazy<View>(() => Menu)) {
                Trigger = new Trigger.Secondary(),
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            }
            : Header(static (cell, _) => cell);
        return new Scroll(PhysicalAxis.Horizontal, new Flex(PhysicalAxis.Vertical,
            Seq(header, Divider(PhysicalAxis.Vertical), Rows.Drawn(_ => Body()))
            + (hasFooter ? Seq(Divider(PhysicalAxis.Vertical), Ruled(footer, shown.Map<View>((held, index) => Framed(held,
                held.Column.Footer.Map(draw => draw(filtered)).IfNone(static () => new Layers()), AccessRole.GridCell, footer, index + offset)))) : [])) {
            Spoken = grid,
        }.Grown()) {
            Style = Look.None with { States = [StyleState.Borderless] },
        }.Grown();

        View Body() {
            HashMap<Key, (OutlineRow<Either<(Key Key, Seq<T> Rows), T>> Row, int Index, int Number)> indexed = toHashMap(rows.Offsets(
                (Index: 1, Number: 1), static (at, row) => (Index: at.Index + 1, Number: row.Item.IsRight ? at.Number + 1 : at.Number),
                static (row, at) => (row.Key, (row, at.Index, at.Number))));
            View Line(Key key) => indexed.Find(key).Map(entry => {
                (OutlineRow<Either<(Key Key, Seq<T> Rows), T>> row, int index, int ordinal) = entry;
                Seq<View> lead = Children.IsSome || Group.IsSome ? row.Indented(at => Open.Filter(static open => open.Settable)
                    .Map(open => open.Edited(new Edit<HashSet<Key>>(EditPhase.Commit, held => held.SymmetricExcept([at]))))) : [];
                View body = row.Item.Match<View>(
                    Left: group => new Flex(PhysicalAxis.Horizontal, lead.Add(GroupFace.Map(face => face(group.Key, group.Rows)).IfNone(() =>
                        new Flex(PhysicalAxis.Horizontal, new Text(group.Key.Identifier) { MaxLines = 1 },
                            new Text(group.Rows.Count.ToString(context.Format.Culture)) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }) {
                            Align = UnitPoint.Leading,
                            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                        }))) {
                        Style = new(StyleRole.Header),
                        BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
                    },
                    Right: datum => new Grid(tracks, [Gutter(ordinal) + shown.Map<View>((held, column) => {
                        View cell = Content(context, held.Column, datum);
                        return Framed(held, column is 0 && !lead.IsEmpty ? new Flex(PhysicalAxis.Horizontal, lead.Add(cell)) : cell,
                            Children.IsSome ? None : Some(AccessRole.GridCell), index, column + offset);
                    })]) {
                        BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                    });
                return body with {
                    Key = key,
                    Behavior = Behavior.None with {
                        Menu = row.Item.Match(Left: static _ => Seq<Command<Unit>>(), Right: Actions),
                        Drop = Moved.Map(moved => Drop.Of<Transfer.Keys>((transfer, target, placement) => target.ToFin(Fault.Of(SkiaReason.Missing, key))
                            .Bind(over => moved(transfer.Paths.Choose(static path => path.Last), over, placement))) with { Nests = Children.IsSome }),
                    },
                    Spoken = Accessible.Derived with {
                        Role = Children.IsSome ? AccessRole.TreeItem : AccessRole.Row,
                        Expanded = row.Disclosure.Expanded,
                        Grid = new AccessGrid { RowIndex = index, ColumnSpan = row.Item.IsLeft ? count : 1 },
                        Collection = new AccessSet { Level = Children.IsSome || Group.IsSome ? row.Depth + 1 : None },
                    },
                };
            }).IfNone(static () => new Layers());

            List list = Chosen.IsSome || Hovered.IsSome || Activated.IsSome
                ? new Part.Choose(keys, Chosen) { Hovered = Hovered, Activated = Activated }.Listed(PhysicalAxis.Vertical, Line)
                : new List(PhysicalAxis.Vertical, keys, Line);
            return new Scroll(PhysicalAxis.Vertical, list with {
                VariableExtent = Group.IsSome || Children.IsSome || Estimate.IsSome,
                Estimate = Estimate,
                Anchor = Selection.Of(Chosen).Lead,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Behavior = list.Behavior with { Lift = Moved.Map(static _ => Lift.Of(static moving => new Transfer.Keys(moving.Map(static key => Seq(key))))) },
                Spoken = grid,
            }) { KeepsEnd = Follows }.Grown();
        }
    }

    // --- [ROWS]

    private Seq<OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> Flattened(Seq<T> sorted, Func<Seq<T>, Seq<T>> sort, Func<T, bool> matches) {
        HashSet<Key> opened = Open.Bind(static open => open.Value).IfNone([]);
        bool Expanded(Key key) => !Find.Terms.IsEmpty || opened.Contains(key);
        static Either<(Key Key, Seq<T> Rows), T> Datum(T row) => row;
        return OutlineRow<Either<(Key Key, Seq<T> Rows), T>>.Flatten(
            Group.Map(of => toSeq(sorted.GroupBy(of)).Map(static group => Either.Left<(Key Key, Seq<T> Rows), T>((group.Key, toSeq(group)))))
                .IfNone(() => sorted.Map(Datum)),
            item => item.Match(Left: static group => group.Rows, Right: row => Children.Map(children => children(row))
                .Map(rows => Expanded(Identity(row)) ? sort(rows) : rows).IfNone([])).Map(Datum),
            item => item.Match(Left: static group => group.Key, Right: Identity),
            (_, key) => Expanded(key),
            Find.Terms.IsEmpty && Group.IsNone ? None : Some<Func<Either<(Key Key, Seq<T> Rows), T>, bool>>(item => item.ToOption().Exists(matches)));
    }

    private Func<Seq<T>, Seq<T>> Sorter(Context context, Seq<(Column<T> Column, ColumnLayout Layout)> shown) {
        int Compare(Option<string> left, Option<string> right)
            => (from first in left
                from second in right
                select context.Format.Culture.CompareInfo.Compare(first, second, CompareOptions.NumericOrdering))
                .IfNone(() => right.IsSome.CompareTo(left.IsSome));
        Seq<Func<System.Collections.Generic.IEnumerable<T>, IOrderedEnumerable<T>>> orders = Sorts.Choose(entry => shown.Find(held => held.Column.Key == entry.Column)
            .Bind(held => held.Column.Order.Map(order => Ordered(entry.Direction, identity, order))
                || Printed(context, held.Column).Map(text => Ordered(entry.Direction, text, Compare)))).Strict();
        return orders.IsEmpty ? identity : rows => toSeq(orders.Tail.Fold(orders[0](rows), static (held, order) => order(held)));
    }

    private static Func<System.Collections.Generic.IEnumerable<T>, IOrderedEnumerable<T>> Ordered<TOrder>(ListSortDirection direction, Func<T, TOrder> key, Comparison<TOrder> compare) {
        System.Collections.Generic.Comparer<TOrder> comparer = System.Collections.Generic.Comparer<TOrder>.Create(compare);
        return rows => rows is IOrderedEnumerable<T> sorted
            ? sorted.CreateOrderedEnumerable(key, comparer, direction is ListSortDirection.Descending)
            : direction switch {
                ListSortDirection.Ascending => rows.OrderBy(key, comparer),
                ListSortDirection.Descending => rows.OrderByDescending(key, comparer),
            };
    }

    // --- [CELLS]

    private View Content(Context context, Column<T> column, T row)
        => (column.Cell.Map(cell => cell(row))
            || column.Field.Map(field => Form.Control(field, Held(context, row)))
            || column.Text.Map<View>(text => {
                string value = text(row);
                return new Text(Find.Marked(value, context.Format.Culture)) {
                    MaxLines = 1,
                    Behavior = Behavior.None with {
                        Part = column.Renamed.Map(renamed => (Part)new Part.Enter(new Bound<string>(column.Key,
                            column.Name, Some(value), edit => renamed(row, edit)) { Settable = true, Format = context.Format }, new TextRules())),
                    },
                    Spoken = column.Renamed.Map(_ => Accessible.Derived with {
                        Role = AccessRole.TextBox,
                        Label = column.Name,
                        Value = new AccessValue.Text(value),
                    }).IfNone(Accessible.Derived),
                };
            })).IfNone(static () => new Layers());

    private static Layers Framed((Column<T> Column, ColumnLayout Layout) held, View content, Option<AccessRole> role,
        int rowIndex, int colIndex, Option<View> grip = default)
        => new(Seq(new Layers(), new Flex(PhysicalAxis.Horizontal, content) { Align = new UnitPoint(held.Column.Align, Fraction.Half) }.Grown())
            + grip.Map(static view => new Flex(PhysicalAxis.Horizontal, view) { Align = UnitPoint.Trailing }.Grown()).ToSeq()) {
            Key = held.Column.Key,
            Style = new(StyleRole.Cell),
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill) { Sticks = held.Layout.Pinned ? Some(PhysicalAxis.Horizontal) : None },
            Spoken = Accessible.Derived with {
                Role = role,
                Label = rowIndex is 0 ? Some(held.Column.Name) : None,
                Grid = new AccessGrid { RowIndex = rowIndex, ColumnIndex = colIndex, IsHeader = rowIndex is 0 },
            },
        };

    private Snapshot<T> Held(Context context, T row)
        => new([row], (property, edit) => Edited.Map(edited => edited(Identity(row), edit)).IfNone(() => IO.fail<Unit>(Fault.Of(SkiaReason.Derived, property.Key)))) {
            Format = context.Format,
        };

    private Option<Func<T, Option<string>>> Printed(Context context, Column<T> column)
        => column.Text.Map<Func<T, Option<string>>>(static text => row => text(row))
            || column.Field.Map<Func<T, Option<string>>>(field => row => field.Read(new Writing(Held(context, row))));

    // --- [HEADER]

    private Layers Head(Context context, (Column<T> Column, ColumnLayout Layout) held, int colIndex)
        => Framed(held, Rank(held.Column.Key).Match(
            Some: entry => new Flex(PhysicalAxis.Horizontal, Seq(held.Column.Header, new Layers { Style = new(StyleRole.Sorter) { States = Direction(entry.Direction) } })
                + (Sorts.Count > 1
                    ? Seq<View>(new Text((entry.Index + 1).ToString(context.Format.Culture)) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }) : [])),
            None: () => held.Column.Header), AccessRole.GridCell, rowIndex: 0, colIndex, Resizing(context, held.Column));

    private Option<View> Resizing(Context context, Column<T> column)
        => from sized in Sized.Filter(static sized => sized.Settable)
           let rest = column.Width.Definite(context.Theme)
           from width in Widths.Find(column.Key) || rest
           let limits = column.Width.Limits.Solved(context.Theme)
           from range in AxisRange.Validated(limits.Least, float.Min(limits.Most, float.Max(limits.Least, float.Max(width, context.Width)))).ToOption()
           let plane = new PlotPlane.Track(PhysicalAxis.Horizontal, new Axis.Linear(range))
           select (Form.Resizer(sized, column.Key, column.Name, width, rest, plane) with {
               Face = static (_, _) => new Layers { Style = new(StyleRole.Grip) }.Stretched(PhysicalAxis.Vertical),
           }).Drawn(plane) with {
               Key = Editing.Key.Slot.Handle.Under(column.Key),
               BoxSizing = new BoxSizing(Sizing.Content, Sizing.Fill),
           };

    private View Menu
        => new Flex(PhysicalAxis.Vertical, Columns.Map(column => (View)new Flex(PhysicalAxis.Horizontal,
            Layout.Map(layout => (View)new Toggle(Flag(layout, column, static placed => !placed.Hidden,
                static (placed, shown) => placed with { Hidden = !shown })) {
                Key = new Key.Named(nameof(ColumnLayout.Hidden)).Under(column.Key),
                Content = [column.Header],
            }).IfNone(column.Header).Cons(
                Sort.Filter(_ => column.Order.IsSome || column.Text.IsSome || column.Field.IsSome).Map(sort => (View)new Layers {
                    Key = new Key.Named(nameof(Sort)).Under(column.Key),
                    Style = new(StyleRole.Sorter) { States = Rank(column.Key).Map(static rank => Direction(rank.Direction)).IfNone([]).Union(sort.Settable ? [] : [StyleState.Disabled]) },
                    Behavior = Behavior.None with { Part = sort.Settable ? Some<Part>(new Part.Press(_ => sort.Write(EditPhase.Commit, Cycled(column.Key)))) : None },
                    Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = column.Name },
                }).ToSeq()
                + Layout.Map(layout => (View)new Toggle(Flag(layout, column, static placed => placed.Pinned, static (placed, pinned) => placed with { Pinned = pinned })) {
                    Key = new Key.Named(nameof(StyleRole.Pin)).Under(column.Key),
                    Form = ControlForm.Button,
                    Content = [new Layers { Style = new(StyleRole.Pin) }],
                }).ToSeq())) {
            Key = column.Key,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        })) {
            Style = new(StyleRole.Menu),
            Spoken = Accessible.Derived with { Role = AccessRole.List },
        };

    // --- [ARRANGEMENT]

    private Selection Sorted => new Selection.Many(Sorts.Map(static entry => entry.Column)) { Anchor = Sorts.Head.Map(static entry => entry.Column) };

    private Bound<Selection> Sorting(Context context, Seq<(Column<T> Column, ColumnLayout Layout)> shown)
        => new(new Key.Path(shown.Map(static held => held.Column.Key)),
            context.Format.Culture.TextInfo.Listed(shown.Map(static held => held.Column.Name)), Some(Sorted), edit => Sort
            .Filter(_ => edit.Phase == EditPhase.Commit)
            .Map(sort => IO.lift(edit.Change(Sorted)).Bind(next => sort.Write(EditPhase.Commit, Ranked(next, shown.Map(static held => held.Column.Key)))))
            .IfNone(unitIO)) {
            Settable = Sort.Exists(static sort => sort.Settable),
        };

    private Option<Bound<Seq<Key>>> Arranging
        => Layout.Map(layout => (layout with { Value = layout.Value.IfNone([]) }).Focused<Seq<Key>>(
            placed => Layouted(placed).Map(static held => held.Column),
            (placed, order) => {
                Seq<ColumnLayout> all = Layouted(placed).Strict();
                HashMap<Key, ColumnLayout> indexed = toHashMap(all.Map(static column => (column.Column, column)));
                HashSet<Key> visible = toHashSet(order);
                return order.Choose(indexed.Find) + all.Filter(held => !visible.Contains(held.Column));
            }));

    private Bound<bool> Flag(Bound<Seq<ColumnLayout>> layout, Column<T> column, Func<ColumnLayout, bool> read, Func<ColumnLayout, bool, ColumnLayout> write)
        => (layout with { Value = layout.Value.IfNone([]) }).Focused<bool>(
            placed => read(placed.Find(held => held.Column == column.Key).IfNone(() => new ColumnLayout(column.Key))),
            (placed, value) => Layouted(placed).Map(held => held.Column == column.Key ? write(held, value) : held)) with {
            Key = column.Key,
            Name = column.Name,
        };

    private Seq<ColumnLayout> Layouted(Seq<ColumnLayout> placed) {
        HashSet<Key> keys = toHashSet(Columns.Map(static column => column.Key));
        return toSeq(placed.Filter(held => keys.Contains(held.Column)).UnionBy(Columns.Map(static column => new ColumnLayout(column.Key)), static held => held.Column));
    }

    private Option<(int Index, ListSortDirection Direction)> Rank(Key key)
        => Sorts.Map(static (entry, index) => (entry.Column, Index: index, entry.Direction)).Find(held => held.Column == key).Map(static held => (held.Index, held.Direction));

    private static HashSet<StyleState> Direction(ListSortDirection direction)
        => direction switch {
            ListSortDirection.Descending => [StyleState.Descending],
            ListSortDirection.Ascending => [StyleState.Chosen],
        };

    private Seq<(Key Column, ListSortDirection Direction)> Cycled(Key key)
        => Rank(key).Match(
            Some: held => held.Direction switch {
                ListSortDirection.Descending => Sorts.Filter(entry => entry.Column != key),
                ListSortDirection.Ascending => toSeq(Sorts.Replace(held.Index, (key, ListSortDirection.Descending))),
            },
            None: () => Sorts.Add((key, ListSortDirection.Ascending)));

    private Seq<(Key Column, ListSortDirection Direction)> Ranked(Selection next, Seq<Key> keys) {
        HashSet<Key> visible = toHashSet(keys);
        HashMap<Key, ListSortDirection> directions = toHashMap(Sorts);
        return next.Ordered.Filter(visible.Contains).Strict() switch {
            [var only] when next.Lead == Some(only) => Sorts.ForAll(entry => entry.Column == only) ? Cycled(only) : [(only, ListSortDirection.Ascending)],
            var held => held.Map(key => (key, directions.Find(key).IfNone(ListSortDirection.Ascending))),
        };
    }

    // --- [READERS]

    private sealed record Writing(Snapshot<T> Held) : FieldReader<T, Option<string>> {
        public override Option<string> Read<TValue>(Field<T, TValue> field) {
            Bound<TValue> bound = field.Member.In(Held);
            return TextField.Masked(bound.Domain, field.Form) ? None : bound.Text;
        }

        public override Option<string> Read<TItem>(Items<T, TItem> items) => items.Member.In(Held).Text;
    }
}
