using System.ComponentModel;
using System.Globalization;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColumnSort(Key Column, ListSortDirection Direction);

public sealed record ColumnLayout(Key Column) {
    public bool Hidden { get; init; }
    public bool Pinned { get; init; }
}

public sealed record Column<T>(Key Key, string Name) where T : notnull {
    public static Column<T> Of(Field<T> field)
        => new(field.Property.Key, field.Property.Name) {
            Icon = field.Icon,
            Cell = Some<Func<T, View>>(row => Form.Control<T>(field, new Snapshot<T>([row], static (_, _) => unitIO))),
        };

    public Option<Icon> Icon { get; init; }
    public Option<Func<T, string>> Text { get; init; }
    public Option<Func<T, View>> Cell { get; init; }
    public Option<Comparison<T>> Order { get; init; }
    public Option<Func<T, Edit<string>, IO<Unit>>> Renamed { get; init; }
    public Option<Func<Seq<T>, View>> Footer { get; init; }
    public Sizing Width { get; init; } = Sizing.Fill;
    public Fraction Align { get; init; } = Fraction.MinValue;

    internal View Header => new View.Stack(PhysicalAxis.Horizontal, Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq().Add(new View.Text(Name) { Role = TypeRole.Label, Layout = new TextLayout { MaxLines = 1 } }));
}

public sealed record Table<T>(Content<Seq<T>> Rows, Func<T, Key> Identity, Seq<Column<T>> Columns) : View.Component where T : notnull {

    // --- [STATE]

    public Option<Bound<Seq<ColumnSort>>> Sort { get; init; }
    public Option<Bound<Seq<ColumnLayout>>> Layout { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Option<Func<T, Seq<T>>> Children { get; init; }
    public Option<Func<T, Key>> Group { get; init; }
    public Option<Func<Key, Seq<T>, View>> GroupFace { get; init; }
    public Option<Bound<HashSet<Key>>> Open { get; init; }
    public Option<Func<Seq<Key>, Key, Placement, Fin<IO<Unit>>>> Moved { get; init; }
    public bool Numbered { get; init; }
    public bool Follows { get; init; }

    private Seq<ColumnSort> Sorts => Sort.Bind(static sort => sort.Value).IfNone([]);

    private Seq<ColumnLayout> Layouts => Layouted(Layout.Bind(static layout => layout.Value).IfNone([]).Filter(placed => Columns.Exists(column => column.Key == placed.Column)));

    private HashSet<Key> Opened => Open.Bind(static open => open.Value).IfNone([]);

    private Option<AccessRole> CellRole => Children.IsSome ? None : Some(AccessRole.GridCell);

    // --- [DRAWING]

    public override View Drawn(Context context) => Drawn(context, Shown(Layouts), row => Find.Terms.IsEmpty || Shown(Layouts).Exists(column => column.Text.Exists(text => Find.Matches(text(row), context.Format.Culture))));

    private View Drawn(Context context, Seq<(Column<T> Column, ColumnLayout Layout)> shown, Func<T, bool> kept) => Composed(context, shown, kept, Flattened(shown, kept, context.Format.Culture));

    private View Composed(Context context, Seq<(Column<T> Column, ColumnLayout Layout)> shown, Func<T, bool> kept, Seq<OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> rows)
        => new View.Scroll(PhysicalAxis.Horizontal, new View.Stack(PhysicalAxis.Vertical,
            Seq(Header(shown, Gutter(context, rows.Filter(static row => row.Item.IsRight).Count)), View.Divider(PhysicalAxis.Vertical), Rows.Drawn(_ => Body(context, rows, shown)))
            + (shown.Exists(static held => held.Column.Footer.IsSome)
                ? Seq(View.Divider(PhysicalAxis.Vertical), Footer(shown, Rows.Current.IfNone([]).Filter(kept), Gutter(context, 0)))
                : [])).Grown) {
            Style = Style.None with { States = [StyleState.Borderless] },
        }.Grown;

    private Func<Option<int>, Seq<View>> Gutter(Context context, int count)
        => Numbered
            ? at => [CodeView.Numbers(count, context.Format.Culture)(at) with { Style = new(StyleRole.Gutter), Sizing = new BoxSizing(Sizing.Content, Sizing.Fill) { Sticks = PhysicalAxis.Horizontal } }]
            : static _ => [];

    private static Seq<(Column<T> Column, ColumnLayout Layout)> Shown(Seq<ColumnLayout> layouts, Seq<Column<T>> columns)
        => toSeq(layouts.Filter(static layout => !layout.Hidden).Choose(layout => columns.Find(column => column.Key == layout.Column).Map(column => (Column: column, Layout: layout)))
            .OrderByDescending(static held => held.Layout.Pinned)).Strict();

    private Seq<(Column<T> Column, ColumnLayout Layout)> Shown(Seq<ColumnLayout> layouts) => Shown(layouts, Columns);

    // --- [ROWS]

    private Seq<OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> Flattened(Seq<(Column<T> Column, ColumnLayout Layout)> shown, Func<T, bool> kept, CultureInfo culture)
        => Outline.Flatten(
            Group.Map(of => toSeq(Sorted(Rows.Current.IfNone([]), shown, culture).GroupBy(of)).Map(static group => Either.Left<(Key Key, Seq<T> Rows), T>((group.Key, toSeq(group)))))
                .IfNone(() => Sorted(Rows.Current.IfNone([]), shown, culture).Map(static row => Either.Right<(Key Key, Seq<T> Rows), T>(row))),
            item => item.Match(Left: static group => group.Rows, Right: row => Children.Map(children => Sorted(children(row), shown, culture)).IfNone([])).Map(static row => Either.Right<(Key Key, Seq<T> Rows), T>(row)),
            Itemized,
            item => !Find.Terms.IsEmpty || Opened.Contains(Itemized(item)),
            item => item.ToOption().Exists(kept));

    private Seq<T> Sorted(Seq<T> rows, Seq<(Column<T> Column, ColumnLayout Layout)> shown, CultureInfo culture)
        => Orders(shown, culture) switch {
            { IsEmpty: true } => rows,
            var orders => toSeq(orders.Fold(rows.OrderBy(static _ => 0), static (held, order) => order(held))),
        };

    private Seq<Func<IOrderedEnumerable<T>, IOrderedEnumerable<T>>> Orders(Seq<(Column<T> Column, ColumnLayout Layout)> shown, CultureInfo culture)
        => Sorts.Choose(entry => shown.Find(held => held.Column.Key == entry.Column).Bind(held =>
            held.Column.Order.Map(order => Ordered(entry, static row => row, order))
            || held.Column.Text.Map(text => Ordered(entry, row => culture.CompareInfo.GetSortKey(text(row), CompareOptions.NumericOrdering), SortKey.Compare)))).Strict();

    private static Func<IOrderedEnumerable<T>, IOrderedEnumerable<T>> Ordered<TOrder>(ColumnSort entry, Func<T, TOrder> key, Comparison<TOrder> compare)
        => rows => rows.CreateOrderedEnumerable(key, System.Collections.Generic.Comparer<TOrder>.Create(compare), entry.Direction == ListSortDirection.Descending);

    private Key Itemized(Either<(Key Key, Seq<T> Rows), T> item) => item.Match(Left: static group => group.Key, Right: Identity);

    private View Body(Context context, Seq<OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> rows, Seq<(Column<T> Column, ColumnLayout Layout)> shown)
        => Listed(rows, toHashMap(rows.Map(static row => (row.Key, row))), toHashMap(rows.Filter(static row => row.Item.IsRight).Map(static (row, index) => (row.Key, index + 1))), shown, context);

    private View Listed(Seq<OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> rows, HashMap<Key, OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> keyed, HashMap<Key, int> numbers,
        Seq<(Column<T> Column, ColumnLayout Layout)> shown, Context context)
        => new View.Scroll(PhysicalAxis.Vertical, Chosen.Map(chosen => new Part.Choose(rows.Map(static row => row.Key), chosen))
            .Map(choose => choose.Listed(PhysicalAxis.Vertical, key => Lined(keyed[key], numbers, shown, context)))
            .IfNone(() => new View.List(PhysicalAxis.Vertical, rows.Map(static row => row.Key), key => Lined(keyed[key], numbers, shown, context))) with {
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with { Lift = Moved.Map(static _ => Lift.Of(static keys => new Transfer.Keys(keys.Map(static key => Seq(key))))) },
            Spoken = Accessible.Derived with { Role = Children.IsSome ? AccessRole.Tree : AccessRole.Grid },
        }) {
            Rules = new ScrollRules { KeepsEnd = Follows },
        }.Grown;

    private View Lined(OutlineRow<Either<(Key Key, Seq<T> Rows), T>> row, HashMap<Key, int> numbers, Seq<(Column<T> Column, ColumnLayout Layout)> shown, Context context)
        => new View.Stack(PhysicalAxis.Horizontal, row.Item.Match(
            Left: group => Lead(row).Add(GroupFace.Map(face => face(group.Key, group.Rows)).IfNone(() => new View.Stack(PhysicalAxis.Horizontal,
                new View.Text(group.Key.Identifier) { Layout = new TextLayout { MaxLines = 1 } },
                new View.Text(group.Rows.Count.ToString(context.Format.Culture)) { Style = new(StyleRole.Badge) }) {
                Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            })),
            Right: datum => Gutter(context, numbers.Count)(numbers.Find(row.Key)) + shown.Map((held, index) => Cell(held, datum, index is 0 ? Lead(row) : [], context)))) {
            Key = row.Key,
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Drop = Moved.Map(moved => new Drop((transfer, target, placement) => transfer switch {
                    Transfer.Keys keys => target.ToFin(Fault.Of(UIReason.Missing, row.Key)).Bind(over => moved(keys.Paths.Choose(static path => path.Last), over, placement)),
                    Transfer.Files or Transfer.Text or Transfer.Color => Fault.Of(UIReason.Unfit, transfer),
                }) { Nests = Children.IsSome }),
            },
            Spoken = Accessible.Derived with { Role = Children.IsSome ? AccessRole.TreeItem : AccessRole.Row, Expanded = row.Open },
        };

    private Seq<View> Lead(OutlineRow<Either<(Key Key, Seq<T> Rows), T>> row)
        => Children.IsSome || Group.IsSome ? Outline.Lead(row, Open.Filter(static open => open.Settable).Map(open => open.Write(EditPhase.Commit, Opened.SymmetricExcept([row.Key])))) : [];

    // --- [CELLS]

    private View Cell((Column<T> Column, ColumnLayout Layout) held, T row, Seq<View> lead, Context context)
        => Framed(held, lead.IsEmpty ? Content(held.Column, row, context) : new View.Stack(PhysicalAxis.Horizontal, lead.Add(Content(held.Column, row, context))), CellRole);

    private View Content(Column<T> column, T row, Context context)
        => column.Cell.Map(cell => cell(row)).IfNone(() => column.Text.Map(text => column.Renamed.Match(
            Some: renamed => (View)new View.Text(Find.Marked(text(row), context.Format.Culture)) {
                Layout = new TextLayout { MaxLines = 1 },
                Behavior = Behavior.None with { Part = new Part.Enter(new Bound<string>(column.Key, column.Name, Some(text(row)), edit => renamed(row, edit)) { Settable = true }, new TextRules()) },
            },
            None: () => new View.Text(Find.Marked(text(row), context.Format.Culture)) { Layout = new TextLayout { MaxLines = 1 } })).IfNone(static () => new View.Layers()));

    private static View Framed((Column<T> Column, ColumnLayout Layout) held, View content, Option<AccessRole> role)
        => new View.Layers(new View.Layers(), new View.Stack(PhysicalAxis.Horizontal, content) { Align = new UnitPoint(held.Column.Align, Fraction.Half) }.Grown) {
            Key = held.Column.Key,
            Style = new(StyleRole.Cell),
            Sizing = new BoxSizing(held.Column.Width, Sizing.Fill) { Sticks = held.Layout.Pinned ? Some(PhysicalAxis.Horizontal) : None },
            Spoken = Accessible.Derived with { Role = role },
        };

    // --- [HEADER]

    private View Header(Seq<(Column<T> Column, ColumnLayout Layout)> shown, Func<Option<int>, Seq<View>> gutter)
        => new View.Opening(Headed(shown, gutter), new Lazy<View>(() => Menu)) {
            Trigger = new Trigger.Secondary(),
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
        };

    private View Headed(Seq<(Column<T> Column, ColumnLayout Layout)> shown, Func<Option<int>, Seq<View>> gutter)
        => Sorting(shown.Map(static held => held.Column.Key)).Map(sorting => new Part.Choose(shown.Map(static held => held.Column.Key), sorting) { Order = Arranging, Ordered = true })
            .Map(choose => choose.Drawn(member => Ruled(gutter, shown.Map(held => member(Head(held), held.Column.Key)))))
            .IfNone(() => Ruled(gutter, shown.Map(Head)));

    private static View Ruled(Func<Option<int>, Seq<View>> gutter, Seq<View> cells)
        => new View.Stack(PhysicalAxis.Horizontal, gutter(None) + cells) {
            Style = new(StyleRole.ListRow),
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Row },
        };

    private View Head((Column<T> Column, ColumnLayout Layout) held)
        => Framed(held, Sorts.Map(static (entry, rank) => (Entry: entry, Rank: rank)).Find(entry => entry.Entry.Column == held.Column.Key).Match(
            Some: entry => new View.Stack(PhysicalAxis.Horizontal, Seq(held.Column.Header, new View.Layers { Style = new(StyleRole.Sorter) { States = Direction(held.Column.Key) } })
                + (Sorts.Count > 1 ? Seq<View>(new View.Text((entry.Rank + 1).ToString(CultureInfo.InvariantCulture)) { Style = new(StyleRole.Badge) }) : [])),
            None: () => held.Column.Header), None) with {
            Spoken = Accessible.Derived with { Role = AccessRole.GridCell, Label = held.Column.Name },
        };

    private View Footer(Seq<(Column<T> Column, ColumnLayout Layout)> shown, Seq<T> totaled, Func<Option<int>, Seq<View>> gutter)
        => Ruled(gutter, shown.Map(held => Framed(held, held.Column.Footer.Map(footer => footer(totaled)).IfNone(static () => new View.Layers()), None)));

    private View Menu
        => new View.Stack(PhysicalAxis.Vertical, Columns.Map(column => (View)new View.Stack(PhysicalAxis.Horizontal,
            Layout.Map(layout => (View)new Toggle(Flag(layout, column, static placed => !placed.Hidden, static (placed, shown) => placed with { Hidden = !shown })) { Content = [column.Header] }).IfNone(column.Header).Cons(
                Sort.Filter(_ => column.Order.IsSome || column.Text.IsSome).Map(sort => (View)new View.Layers { Style = new(StyleRole.Sorter) { States = Direction(column.Key) }, Behavior = Behavior.None with { Part = new Part.Press(_ => sort.Write(EditPhase.Commit, Cycled(column.Key))) } }).ToSeq()
                + Layout.Map(layout => (View)new Toggle(Flag(layout, column, static placed => placed.Pinned, static (placed, pinned) => placed with { Pinned = pinned })) { Form = ControlForm.Button, Content = [new View.Layers { Style = new(StyleRole.Pin) }] }).ToSeq())) {
            Key = column.Key,
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
        })) {
            Style = new(StyleRole.Menu),
            Spoken = Accessible.Derived with { Role = AccessRole.List },
        };

    // --- [ARRANGEMENT]

    private Option<Bound<Selection>> Sorting(Seq<Key> keys)
        => Sort.Map(sort => new Bound<Selection>(sort.Key, sort.Name, Some<Selection>(new Selection.Many(toHashSet(Sorts.Map(static entry => entry.Column))) { Anchor = Sorts.Head.Map(static entry => entry.Column) }),
            edit => edit.Phase == EditPhase.Commit
                ? sort.Edited(new Edit<Seq<ColumnSort>>(edit.Phase, sorts => edit.Change(new Selection.Many(toHashSet(sorts.Map(static entry => entry.Column)))).Map(next => Ranked(next, keys))))
                : unitIO) {
            Settable = sort.Settable,
        });

    private Option<Bound<Seq<Key>>> Arranging
        => Layout.Map(layout => new Bound<Seq<Key>>(layout.Key, layout.Name, Some(Layouts.Map(static placed => placed.Column)), edit => layout.Edited(edit.In<Seq<ColumnLayout>>(
            placed => Some(placed.Map(static held => held.Column)),
            (placed, order) => order.Choose(key => placed.Find(held => held.Column == key)) + placed.Filter(held => !order.Exists(key => key == held.Column))))) {
            Settable = layout.Settable,
        });

    private Bound<bool> Flag(Bound<Seq<ColumnLayout>> layout, Column<T> column, Func<ColumnLayout, bool> read, Func<ColumnLayout, bool, ColumnLayout> write)
        => new(column.Key, column.Name, Layouts.Find(placed => placed.Column == column.Key).Map(read), edit => layout.Edited(edit.In<Seq<ColumnLayout>>(
            placed => Layouted(placed).Find(held => held.Column == column.Key).Map(read),
            (placed, value) => Layouted(placed).Map(held => held.Column == column.Key ? write(held, value) : held)))) {
            Settable = layout.Settable,
        };

    private Seq<ColumnLayout> Layouted(Seq<ColumnLayout> placed) => placed + Columns.Filter(column => !placed.Exists(held => held.Column == column.Key)).Map(static column => new ColumnLayout(column.Key));

    private HashSet<StyleState> Direction(Key key)
        => toHashSet(Sorts.Find(entry => entry.Column == key).Map(static entry => entry.Direction == ListSortDirection.Descending ? StyleState.Descending : StyleState.Chosen).ToSeq());

    private Seq<ColumnSort> Cycled(Key key)
        => Sorts.Find(entry => entry.Column == key).Match(
            Some: entry => entry.Direction == ListSortDirection.Descending
                ? Sorts.Filter(held => held.Column != key)
                : Sorts.Map(held => held.Column == key ? held with { Direction = ListSortDirection.Descending } : held),
            None: () => Sorts.Add(new ColumnSort(key, ListSortDirection.Ascending)));

    private Seq<ColumnSort> Ranked(Selection next, Seq<Key> keys)
        => keys.Filter(next.Holds).Strict() switch {
            [var only] when next.Lead == Some(only) => Sorts.ForAll(entry => entry.Column == only) ? Cycled(only) : [new ColumnSort(only, ListSortDirection.Ascending)],
            var held => Sorts.Filter(entry => next.Holds(entry.Column)) + held.Filter(key => !Sorts.Exists(entry => entry.Column == key)).Map(static key => new ColumnSort(key, ListSortDirection.Ascending)),
        };
}
