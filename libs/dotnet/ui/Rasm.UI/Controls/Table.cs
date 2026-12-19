using System.ComponentModel;
using System.Globalization;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SuperLinq;

namespace Rasm.UI.Controls;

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

internal sealed record TableProjection<T>(
    Seq<(Column<T> Column, ColumnLayout Layout)> Shown,
    Seq<OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> Rows,
    HashMap<Key, OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> ByKey,
    HashMap<Key, int> RowOrdinals,
    HashMap<Key, int> Numbers,
    Seq<T> Filtered) where T : notnull;

public sealed record Table<T>(Content<Seq<T>> Rows, Func<T, Key> Identity, Seq<Column<T>> Columns) : View.Component where T : notnull {

    // --- [STATE]

    private static readonly Key s_sharedColumns = new Key.Named("TableColumns");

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

    private Seq<T> Current => Rows.Current.IfNone([]);

    private Seq<(Key Column, ListSortDirection Direction)> Sorts => Sort.Bind(static sort => sort.Value).IfNone([]);

    private Seq<ColumnLayout> Layouts => Layouted(Layout.Bind(static layout => layout.Value).IfNone([]).Filter(placed => Columns.Exists(column => column.Key == placed.Column)));

    private HashMap<Key, float> Widths => Sized.Bind(static sized => sized.Value).IfNone([]);

    private HashSet<Key> Opened => Open.Bind(static open => open.Value).IfNone([]);

    private Seq<(Column<T> Column, ColumnLayout Layout)> Shown {
        get {
            HashMap<Key, Column<T>> keyed = toHashMap(Columns.Map(static column => (column.Key, column)));
            return toSeq(Layouts.Filter(static layout => !layout.Hidden).Choose(layout => keyed.Find(layout.Column).Map(column => (Column: column, Layout: layout)))
                .OrderByDescending(static held => held.Layout.Pinned)).Strict();
        }
    }

    // --- [PROJECTION]

    private TableProjection<T> Project(Context context) {
        Seq<(Column<T> Column, ColumnLayout Layout)> shown = Shown;
        Seq<T> sorted = Sorter(context, shown)(Current).Strict();
        Seq<OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> rows = Flattened(context, shown, sorted).Strict();
        HashMap<Key, OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> byKey = toHashMap(rows.Map(static row => (row.Key, row)));
        HashMap<Key, int> ordinals = toHashMap(rows.Map(static (row, index) => (row.Key, index)));
        HashMap<Key, int> numbers = toHashMap(rows.Filter(static row => row.Item.IsRight).Map(static (row, index) => (row.Key, index + 1)));
        Seq<T> filtered = sorted.Filter(row => Kept(context, shown, row)).Strict();
        return new(shown, rows, byKey, ordinals, numbers, filtered);
    }

    private Tracks ColumnTracks(Seq<(Column<T> Column, ColumnLayout Layout)> shown) {
        Key shared = Key.Map(s_sharedColumns.Under).IfNone(s_sharedColumns);
        Seq<Sizing> columnSizes = shown.Map(held => Widths.Find(held.Column.Key)
            .Bind(static width => Metric.Points.Validated(width).ToOption())
            .Map(width => (Sizing)new Sizing.Fixed(width) { Limits = held.Column.Width.Limits })
            .IfNone(held.Column.Width)).Strict();
        return new Tracks((Numbered ? Seq(Sizing.Content) : []) + columnSizes) { Shared = Some(shared) };
    }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        TableProjection<T> projection = Project(context);
        Tracks tracks = ColumnTracks(projection.Shown);
        Func<Option<int>, Seq<View>> gutter = Gutter(context, projection.Numbers.Count);
        bool hasFooter = projection.Shown.Exists(static held => held.Column.Footer.IsSome);
        int totalRows = projection.Rows.Count + 1 + (hasFooter ? 1 : 0);
        int totalCols = projection.Shown.Count + (Numbered ? 1 : 0);
        return new Scroll(PhysicalAxis.Horizontal, new Flex(PhysicalAxis.Vertical,
            Seq(Header(context, projection.Shown, tracks, gutter),
                Divider(PhysicalAxis.Vertical),
                Rows.Drawn(_ => Body(context, projection, tracks, gutter, totalRows, totalCols)))
            + (hasFooter
                ? Seq(Divider(PhysicalAxis.Vertical), Ruled(tracks, gutter(None), projection.Shown.Map((held, colIndex) => (View)Framed(held,
                    held.Column.Footer.Map(footer => footer(projection.Filtered)).IfNone(static () => new Layers()),
                    Some(AccessRole.GridCell), [], rowIndex: projection.Rows.Count + 1, colIndex: colIndex + (Numbered ? 1 : 0), isHeader: false)),
                    rowIndex: projection.Rows.Count + 1))
                : [])) {
            Spoken = Accessible.Derived with {
                Role = Children.IsSome ? AccessRole.Tree : AccessRole.Grid,
                Grid = new AccessGrid { RowCount = totalRows, ColumnCount = totalCols },
            },
        }.Grown()) {
            Style = Look.None with { States = [StyleState.Borderless] },
        }.Grown();
    }

    private Func<Option<int>, Seq<View>> Gutter(Context context, int count)
        => Numbered
            ? at => [CodeView.Numbers(count, context.Format.Culture)(at) with {
                Style = new(StyleRole.Gutter),
                BoxSizing = new BoxSizing(Sizing.Content, Sizing.Fill) { Sticks = PhysicalAxis.Horizontal },
            }]
            : static _ => [];

    private static Grid Ruled(Tracks tracks, Seq<View> gutter, Seq<View> cells, int rowIndex)
        => new(tracks, [gutter + cells]) {
            Style = new(StyleRole.ListRow),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Row,
                Grid = new AccessGrid { RowIndex = rowIndex },
            },
        };

    // --- [ROWS]

    private Seq<OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> Flattened(Context context, Seq<(Column<T> Column, ColumnLayout Layout)> shown, Seq<T> sorted) {
        Func<Seq<T>, Seq<T>> sorter = Sorter(context, shown);
        return OutlineRow<Either<(Key Key, Seq<T> Rows), T>>.Flatten(
            Group.Map(of => toSeq(sorted.GroupBy(of)).Map(static group => Either.Left<(Key Key, Seq<T> Rows), T>((group.Key, toSeq(group)))))
                .IfNone(() => sorted.Map(static row => Either.Right<(Key Key, Seq<T> Rows), T>(row))),
            item => item.Match(Left: static group => group.Rows, Right: row => Children.Map(children => children(row))
                    .Map(rows => !Find.Terms.IsEmpty || Opened.Contains(Identity(row)) ? sorter(rows) : rows).IfNone([]))
                .Map(static row => Either.Right<(Key Key, Seq<T> Rows), T>(row)),
            Itemized,
            (_, key) => !Find.Terms.IsEmpty || Opened.Contains(key),
            Find.Terms.IsEmpty && Group.IsNone ? None : Some<Func<Either<(Key Key, Seq<T> Rows), T>, bool>>(item =>
                item.ToOption().Exists(row => Kept(context, shown, row))));
    }

    private Key Itemized(Either<(Key Key, Seq<T> Rows), T> item) => item.Match(Left: static group => group.Key, Right: Identity);

    private bool Kept(Context context, Seq<(Column<T> Column, ColumnLayout Layout)> shown, T row)
        => Find.Terms.IsEmpty || shown.Exists(held => Printed(context, held.Column).Exists(text => text(row).Exists(written => Find.Matches(written, context.Format.Culture))));

    private Func<Seq<T>, Seq<T>> Sorter(Context context, Seq<(Column<T> Column, ColumnLayout Layout)> shown)
        => Sorts.Choose(entry => shown.Find(held => held.Column.Key == entry.Column).Bind(held =>
            held.Column.Order.Map(order => Ordered(entry.Direction, static row => row, order))
            || Printed(context, held.Column).Map(text => Ordered(entry.Direction, text, (left, right) =>
                (from written in left
                 from other in right
                 select context.Format.Culture.CompareInfo.Compare(written, other, CompareOptions.NumericOrdering))
                .IfNone(() => right.IsSome.CompareTo(left.IsSome)))))).Strict() switch {
            { IsEmpty: true } => static rows => rows,
                    var orders => rows => toSeq(orders.Fold(rows.OrderBy(static _ => 0), static (held, order) => order(held))),
                };

    private static Func<IOrderedEnumerable<T>, IOrderedEnumerable<T>> Ordered<TOrder>(ListSortDirection direction, Func<T, TOrder> key, Comparison<TOrder> compare)
        => rows => rows.CreateOrderedEnumerable(key, System.Collections.Generic.Comparer<TOrder>.Create(compare), direction is ListSortDirection.Descending);

    private View Body(Context context, TableProjection<T> projection, Tracks tracks, Func<Option<int>, Seq<View>> gutter, int totalRows, int totalCols) {
        Seq<Key> keys = projection.Rows.Map(static row => row.Key).Strict();
        Option<Key> anchor = Chosen.Bind(static chosen => chosen.Value).Bind(static value => value.Lead);
        Func<Key, View> lined = Lined(context, projection, tracks, gutter, totalCols);
        List list = Chosen.IsSome || Hovered.IsSome || Activated.IsSome
            ? new Part.Choose(keys, Chosen) { Hovered = Hovered, Activated = Activated }.Listed(PhysicalAxis.Vertical, lined)
            : new List(PhysicalAxis.Vertical, keys, lined);
        return new Scroll(PhysicalAxis.Vertical, list with {
            VariableExtent = Estimate.IsSome || Group.IsSome || Children.IsSome,
            Estimate = Estimate,
            Anchor = anchor,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = list.Behavior with { Lift = Moved.Map(static _ => Lift.Of(static moving => new Transfer.Keys(moving.Map(static key => Seq(key))))) },
            Spoken = list.Spoken with {
                Role = Children.IsSome ? AccessRole.Tree : AccessRole.Grid,
                Grid = new AccessGrid { RowCount = totalRows, ColumnCount = totalCols },
            },
        }) { KeepsEnd = Follows }.Grown();
    }

    private Func<Key, View> Lined(Context context, TableProjection<T> projection, Tracks tracks, Func<Option<int>, Seq<View>> gutter, int totalCols)
        => key => projection.ByKey.Find(key).Map(row => {
            int rowIndex = projection.RowOrdinals.Find(key).IfNone(0) + 1;
            View body = row.Item.Match<View>(
                Left: group => new Flex(PhysicalAxis.Horizontal, Lead(row).Add(GroupFace.Map(face => face(group.Key, group.Rows)).IfNone(() => new Flex(PhysicalAxis.Horizontal,
                    new Text(group.Key.Identifier) { MaxLines = 1 },
                    new Text(group.Rows.Count.ToString(context.Format.Culture)) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }) {
                    Align = UnitPoint.Leading,
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                }))) {
                    Style = new(StyleRole.Header),
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Sticks = PhysicalAxis.Vertical },
                },
                Right: datum => new Grid(tracks, [gutter(projection.Numbers.Find(key))
                    + projection.Shown.Map((held, index) => (View)Framed(held, Celled(context, held.Column, datum,
                        index is 0 ? Lead(row) : []), Children.IsSome ? None : Some(AccessRole.GridCell), [],
                        rowIndex: rowIndex, colIndex: index + (Numbered ? 1 : 0), isHeader: false))]) {
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                });
            return body with {
                Key = key,
                Behavior = Behavior.None with {
                    Menu = row.Item.Match(Left: static _ => Seq<Command<Unit>>(), Right: Actions),
                    Drop = Moved.Map(moved => Drop.Of<Transfer.Keys>((keys, target, placement) => target.ToFin(Fault.Of(UIReason.Missing, key))
                        .Bind(over => moved(keys.Paths.Choose(static path => path.Last), over, placement))) with {
                        Nests = Children.IsSome,
                    }),
                },
                Spoken = Accessible.Derived with {
                    Role = Children.IsSome ? AccessRole.TreeItem : AccessRole.Row,
                    Expanded = row.Disclosure.Expanded,
                    Grid = new AccessGrid { RowIndex = rowIndex, ColumnSpan = row.Item.IsLeft ? totalCols : 1 },
                    Collection = new AccessCollection { Level = Children.IsSome || Group.IsSome ? row.Depth + 1 : None },
                },
            };
        }).IfNone(static () => new Layers());

    private Seq<View> Lead(OutlineRow<Either<(Key Key, Seq<T> Rows), T>> row)
        => Children.IsSome || Group.IsSome ? row.Indented(key => Open.Filter(static open => open.Settable)
            .Map(open => open.Write(EditPhase.Commit, Opened.SymmetricExcept([key])))) : [];

    // --- [CELLS]

    private View Celled(Context context, Column<T> column, T row, Seq<View> lead)
        => lead.IsEmpty ? Content(context, column, row) : new Flex(PhysicalAxis.Horizontal, lead.Add(Content(context, column, row)));

    private View Content(Context context, Column<T> column, T row)
        => (column.Cell.Map(cell => cell(row))
            || column.Field.Map(field => Form.Control(field, Held(context, row)))
            || column.Text.Map(text => (View)new Text(Find.Marked(text(row), context.Format.Culture)) {
                MaxLines = 1,
                Behavior = Behavior.None with {
                    Part = column.Renamed.Map(renamed => (Part)new Part.Enter(new Bound<string>(column.Key,
                        column.Name, Some(text(row)), edit => renamed(row, edit)) { Settable = true }, new TextRules())),
                },
                Spoken = column.Renamed.Map(_ => Accessible.Derived with {
                    Role = AccessRole.TextBox,
                    Label = column.Name,
                    Value = Some<AccessValue>(new AccessValue.Text(text(row))),
                }).IfNone(Accessible.Derived),
            })).IfNone(static () => new Layers());

    private Layers Framed((Column<T> Column, ColumnLayout Layout) held, View content, Option<AccessRole> role, Seq<View> grips,
        int rowIndex = 0, int colIndex = 0, bool isHeader = false)
        => new(Seq(new Layers(), new Flex(PhysicalAxis.Horizontal, content) { Align = new UnitPoint(held.Column.Align, Fraction.Half) }.Grown())
            + grips.Map(static grip => new Flex(PhysicalAxis.Horizontal, grip) { Align = UnitPoint.Trailing }.Grown())) {
            Key = held.Column.Key,
            Style = new(StyleRole.Cell),
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill) {
                Sticks = held.Layout.Pinned ? Some(PhysicalAxis.Horizontal) : None,
            },
            Spoken = Accessible.Derived with {
                Role = role,
                Grid = new AccessGrid { RowIndex = rowIndex, ColumnIndex = colIndex, IsHeader = isHeader },
            },
        };

    private Snapshot<T> Held(Context context, T row)
        => new([row], (property, edit) => Edited.Map(edited => edited(Identity(row), edit)).IfNone(() => IO.fail<Unit>(Fault.Of(UIReason.Derived, property.Key)))) {
            Format = context.Format,
        };

    private Option<Func<T, Option<string>>> Printed(Context context, Column<T> column)
        => column.Text.Map<Func<T, Option<string>>>(static text => row => text(row))
            || column.Field.Map<Func<T, Option<string>>>(field => row => field.Read(new Writing(Held(context, row))));

    // --- [HEADER]

    private View Header(Context context, Seq<(Column<T> Column, ColumnLayout Layout)> shown, Tracks tracks, Func<Option<int>, Seq<View>> gutter) {
        int colOffset = Numbered ? 1 : 0;
        return Sort.IsSome || Layout.IsSome
            ? new Opening(new Part.Choose(shown.Map(static held => held.Column.Key), Sorting(context, shown)) { Order = Arranging }
                .Drawn(member => Ruled(tracks, gutter(None), shown.Map((held, index) => member(Head(context, held, index + colOffset), held.Column.Key)), rowIndex: 0)),
                new Lazy<View>(() => Menu)) {
                Trigger = new Trigger.Secondary(),
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            }
            : Ruled(tracks, gutter(None), shown.Map((held, index) => (View)Head(context, held, index + colOffset)), rowIndex: 0);
    }

    private Layers Head(Context context, (Column<T> Column, ColumnLayout Layout) held, int colIndex)
        => Framed(held, Sorts.Map(static (entry, rank) => (Entry: entry, Rank: rank)).Find(entry => entry.Entry.Column == held.Column.Key).Match(
            Some: entry => new Flex(PhysicalAxis.Horizontal, Seq(held.Column.Header, new Layers { Style = new(StyleRole.Sorter) { States = Direction(held.Column.Key) } })
                + (Sorts.Count > 1
                    ? Seq<View>(new Text((entry.Rank + 1).ToString(context.Format.Culture)) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }) : [])),
            None: () => held.Column.Header), Some(AccessRole.GridCell), Resizing(context, held.Column).ToSeq(), rowIndex: 0, colIndex: colIndex, isHeader: true) with {
            Spoken = Accessible.Derived with {
                Role = AccessRole.GridCell,
                Label = held.Column.Name,
                Grid = new AccessGrid { RowIndex = 0, ColumnIndex = colIndex, IsHeader = true },
            },
        };

    private Option<View> Resizing(Context context, Column<T> column)
        => from sized in Sized.Filter(static sized => sized.Settable)
           from width in Widths.Find(column.Key) || column.Width.Definite(context.Theme)
           let limits = column.Width.Limits.Solved(context.Theme)
           from range in AxisRange.Validated(limits.Least, float.Min(limits.Most, float.Max(limits.Least, float.Max(width, context.Width)))).ToOption()
           let plane = new PlotPlane.Track(PhysicalAxis.Horizontal, new Axis.Linear(range))
           select (Form.Resizer(sized, column.Key, column.Name, width, column.Width.Definite(context.Theme), plane) with {
               Face = static (_, _) => new Layers { Style = new(StyleRole.Grip) }.Stretched(PhysicalAxis.Vertical),
           }).Drawn(plane) with {
               Key = new Key.Named("Resize").Under(column.Key),
               BoxSizing = new BoxSizing(Sizing.Content, Sizing.Fill),
           };

    private View Menu
        => new Flex(PhysicalAxis.Vertical, Columns.Map(column => (View)new Flex(PhysicalAxis.Horizontal,
            Layout.Map(layout => (View)new Toggle(Flag(layout, column, static placed => !placed.Hidden,
                static (placed, shown) => placed with { Hidden = !shown })) {
                Key = new Key.Named("Visible").Under(column.Key),
                Content = [column.Header],
            }).IfNone(column.Header).Cons(
                Sort.Filter(_ => column.Order.IsSome || column.Text.IsSome || column.Field.IsSome).Map(sort => (View)new Layers {
                    Key = new Key.Named("Sort").Under(column.Key),
                    Style = new(StyleRole.Sorter) { States = Direction(column.Key).Union(sort.Settable ? [] : [StyleState.Disabled]) },
                    Behavior = Behavior.None with { Part = sort.Settable ? Some<Part>(new Part.Press(_ => sort.Write(EditPhase.Commit, Cycled(column.Key)))) : None },
                    Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = column.Name },
                }).ToSeq()
                + Layout.Map(layout => (View)new Toggle(Flag(layout, column, static placed => placed.Pinned, static (placed, pinned) => placed with { Pinned = pinned })) {
                    Key = new Key.Named("Pin").Under(column.Key),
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
        => Layout.Map(layout => new Bound<Seq<Key>>(layout.Key, layout.Name, Some(Layouts.Map(static placed => placed.Column)), edit => layout.Edited(edit.In<Seq<ColumnLayout>>(
            placed => Some(Layouted(placed).Map(static held => held.Column)),
            (placed, order) => {
                Seq<ColumnLayout> all = Layouted(placed).Strict();
                HashMap<Key, ColumnLayout> indexed = toHashMap(all.Map(static column => (column.Column, column)));
                HashSet<Key> visible = toHashSet(order);
                return order.Choose(indexed.Find) + all.Filter(held => !visible.Contains(held.Column));
            }))) {
            Settable = layout.Settable,
        });

    private Bound<bool> Flag(Bound<Seq<ColumnLayout>> layout, Column<T> column, Func<ColumnLayout, bool> read, Func<ColumnLayout, bool, ColumnLayout> write)
        => new(column.Key, column.Name, Layouts.Find(placed => placed.Column == column.Key).Map(read), edit => layout.Edited(edit.In<Seq<ColumnLayout>>(
            placed => Layouted(placed).Find(held => held.Column == column.Key).Map(read),
            (placed, value) => Layouted(placed).Map(held => held.Column == column.Key ? write(held, value) : held)))) {
            Settable = layout.Settable,
        };

    private Seq<ColumnLayout> Layouted(Seq<ColumnLayout> placed)
        => placed + Columns.Filter(column => !placed.Exists(held => held.Column == column.Key)).Map(static column => new ColumnLayout(column.Key));

    private HashSet<StyleState> Direction(Key key)
        => toHashSet(Sorts.Find(entry => entry.Column == key).Map(static entry => entry.Direction switch {
            ListSortDirection.Descending => StyleState.Descending,
            ListSortDirection.Ascending => StyleState.Chosen,
        }).ToSeq());

    private Seq<(Key Column, ListSortDirection Direction)> Cycled(Key key)
        => Sorts.Map(static (entry, rank) => (Entry: entry, Rank: rank)).Find(held => held.Entry.Column == key).Match(
            Some: held => held.Entry.Direction switch {
                ListSortDirection.Descending => Sorts.Filter(entry => entry.Column != key),
                ListSortDirection.Ascending => toSeq(Sorts.Replace(held.Rank, (key, ListSortDirection.Descending))),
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
