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
    internal Option<Func<T, Key, Seq<Command<Unit>>>> RowActions { get; init; }
    public Option<Func<Key, Edit<T>, IO<Unit>>> Edited { get; init; }
    internal Func<Key, bool> Editable { get; init; } = static _ => true;
    public Search Find { get; init; } = Search.Everything;
    public Option<Func<T, Seq<T>>> Children { get; init; }
    public bool ScopeDescendants { get; init; }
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
        BoxSizing fillWidth = BoxSizing.Content with { Width = Sizing.Fill };
        HashMap<Key, Column<T>> columns = Keyed.Index(Columns.Map(static column => (column.Key, column)));
        Seq<(Column<T> Column, ColumnLayout Layout)> shown = toSeq(Layouted(Layout.Bind(static layout => layout.Value).IfNone([]))
            .Filter(static layout => !layout.Hidden).Choose(layout => columns.Find(layout.Column).Map(column => (Column: column, Layout: layout)))
            .OrderByDescending(static held => held.Layout.Pinned)).Strict();
        HashMap<Key, float> widths = Widths;
        Seq<Sizing> sizes = shown.Map(held => widths.Find(held.Column.Key).Bind(static width => Metric.Points.Validated(width).ToOption())
            .Map<Sizing>(width => new Sizing.Fixed(width) { Limits = held.Column.Width.Limits }).IfNone(held.Column.Width));
        Tracks tracks = new((Numbered ? Seq(Sizing.Content) : []) + sizes) { Shared = Key.Map(s_sharedColumns.Under).IfNone(s_sharedColumns) };
        HashMap<Key, Func<T, Option<string>>> printed = Keyed.Index(columns.Values.Choose(column =>
            (column.Field.Map<Func<T, Option<string>>>(field => row => field.Read(new Writing(new Snapshot<T>([row], static (_, _) => unitIO) { Format = context.Format })))
                || column.Text.Map<Func<T, Option<string>>>(static text => row => text(row))).Map(read => (column.Key, read))));
        Seq<Func<T, Option<string>>> readers = shown.Choose(held => printed.Find(held.Column.Key)).Strict();
        Func<Seq<T>, Seq<T>> sort = Sorter(context, columns, printed);
        Seq<T> sorted = sort(Rows.Current.IfNone([])).Strict();
        bool Matches(T row) => Find.Terms.IsEmpty || readers.Exists(read => read(row).Exists(text => Find.Matches(text, context.Format.Culture)));
        Seq<T> filtered = sorted.Filter(Matches).Strict();
        bool hierarchical = Children.IsSome || Group.IsSome;
        Seq<OutlineRow<Either<(Key Key, Seq<T> Rows), T>>> rows = !hierarchical
            ? OutlineRow<Either<(Key Key, Seq<T> Rows), T>>.Listed(filtered.Map(static row => Either.Right<(Key Key, Seq<T> Rows), T>(row)),
                row => row.Match(Left: static group => group.Key, Right: Identity))
            : toSeq(Flattened(sorted, sort, Matches).DistinctBy(static row => row.Key)).Strict();
        Seq<Key> keys = rows.Map(static row => row.Key).Strict();
        int footer = keys.Count + 1;
        bool hasFooter = shown.Exists(static held => held.Column.Footer.IsSome);
        int offset = Numbered ? 1 : 0;
        int count = shown.Count + offset;
        Accessible grid = Accessible.Derived with {
            Role = Children.IsSome ? AccessRole.Tree : AccessRole.Grid,
            Grid = new AccessGrid { RowCount = hasFooter ? footer + 1 : footer, ColumnCount = count },
            Collection = new AccessSet { SetSize = rows.Count, MultiSelectable = Chosen.Bind(static bound => bound.Value).Exists(static selection => selection is Selection.Many) },
        };
        Func<Option<int>, View> number = CodeView.Numbers(Numbered ? rows.Filter(static row => row.Item.IsRight).Count : 0, context.Format.Culture);
        Seq<View> Gutter(Option<int> at) => Numbered ? [number(at) with {
            Style = new(StyleRole.Gutter),
            BoxSizing = new BoxSizing(Sizing.Content, Sizing.Fill) { Sticks = PhysicalAxis.Horizontal },
        }] : [];

        Grid Ruled(int index, Seq<View> cells) => new(tracks, [Gutter(None) + cells]) {
            Style = new(StyleRole.ListRow),
            BoxSizing = fillWidth,
            Spoken = Accessible.Derived with { Role = AccessRole.Row, Grid = new AccessGrid { RowIndex = index } },
        };
        Grid Header(Func<View, Key, View> member)
            => Ruled(0, shown.Map((held, index) => member(Head(context, held, index + offset), held.Column.Key)));
        Seq<Key> visibleColumns = shown.Map(static held => held.Column.Key).Strict();
        HashSet<Key> sortable = toHashSet(visibleColumns.Filter(key => printed.ContainsKey(key) || columns[key].Order.IsSome));
        View header = Sort.IsSome || Layout.IsSome
            ? new Opening(new Part.Choose(visibleColumns, Sorting(context, shown, sortable)) {
                Order = Layout.Map(layout => (layout with { Value = layout.Value.IfNone([]) }).Focused<Seq<Key>>(
                    _ => visibleColumns,
                    (placed, order) => Keyed.Reordered(Layouted(placed), static held => held.Column, toHashSet(visibleColumns), order))),
                Pinned = toHashSet(shown.Filter(static held => held.Layout.Pinned).Map(static held => held.Column.Key)),
            }.Drawn(Header),
                new Lazy<View>(() => Menu(context.Format.Culture))) { Trigger = new Trigger.Secondary(), BoxSizing = fillWidth }
            : Header(static (cell, _) => cell);
        return new Scroll(PhysicalAxis.Horizontal, new Flex(PhysicalAxis.Vertical,
            Seq(header, Divider(PhysicalAxis.Vertical), Rows.Drawn(_ => Body()))
            + (hasFooter ? Seq(Divider(PhysicalAxis.Vertical), Ruled(footer, shown.Map<View>((held, index) => Framed(held,
                held.Column.Footer.Map(draw => draw(filtered)).IfNone(static () => new Layers()), AccessRole.GridCell, footer, index + offset)))) : [])) {
            Spoken = grid,
        }.Grown()) { Style = Look.None with { States = [StyleState.Borderless] } }.Grown();

        View Body() {
            HashMap<Key, (OutlineRow<Either<(Key Key, Seq<T> Rows), T>> Row, int Index, int Number)> indexed = Keyed.Index(rows.Offsets(
                (Index: 1, Number: 1), static (at, row) => (Index: at.Index + 1, Number: row.Item.IsRight ? at.Number + 1 : at.Number),
                static (row, at) => (row.Key, (row, at.Index, at.Number))));
            Selection selection = Selection.Of(Chosen);
            HashSet<Key> selected = toHashSet(selection.Ordered);
            View Line(OutlineRow<Either<(Key Key, Seq<T> Rows), T>> row, int index, int ordinal) {
                Option<string> label = row.Item.Match(Left: static group => Some(group.Key.Identifier), Right: datum => readers.Head.Bind(read => read(datum)));
                Key target = row.Item.Match(Left: static group => group.Key, Right: _ => row.Key);
                Seq<View> lead = hierarchical ? row.Indented(_ => Open.Filter(open => open.Settable && Find.Terms.IsEmpty)
                    .Map(open => open.Edited(new Edit<HashSet<Key>>(EditPhase.Commit, held => held.SymmetricExcept([target])))), label) : [];
                View body = row.Item.Match<View>(
                    Left: group => new Flex(PhysicalAxis.Horizontal, lead.Add(GroupFace.Map(face => face(group.Key, group.Rows)).IfNone(() =>
                        new Flex(PhysicalAxis.Horizontal, new Text(group.Key.Identifier) { MaxLines = 1 }.Cons(row.Count(context.Format.Culture).ToSeq())) {
                            Align = UnitPoint.Leading,
                            BoxSizing = fillWidth,
                        }))) { Style = new(StyleRole.Header), BoxSizing = fillWidth with { Sticks = PhysicalAxis.Vertical } },
                    Right: datum => new Grid(tracks, [Gutter(ordinal) + shown.Map<View>((held, column) => {
                        View cell = Content(context, held.Column, datum, row.Key);
                        return Framed(held, column is 0 && !lead.IsEmpty ? new Flex(PhysicalAxis.Horizontal, lead.Add(cell)) : cell,
                            Children.IsSome ? None : Some(AccessRole.GridCell), index, column + offset);
                    })]) { BoxSizing = fillWidth });
                Option<Drop> drop = Moved.Map(moved => Drop.Of<Transfer.Keys>((transfer, _, placement) => moved(
                    transfer.Paths.Filter(static path => !path.IsEmpty).Map(path => Keyed.Address(path, ScopeDescendants)), target, placement)) with { Nests = Children.IsSome });
                return (drop.IsSome ? new Flex(PhysicalAxis.Vertical, body) { BoxSizing = fillWidth with { Sticks = body.BoxSizing.Sticks } } : body) with {
                    Key = row.Key,
                    Behavior = body.Behavior with {
                        Menu = row.Item.ToOption().Map(datum => RowActions.Map(actions => actions(datum, row.Key)).IfNone(() => Actions(datum))).IfNone([]),
                        Drop = drop,
                    },
                    Spoken = Accessible.Derived with {
                        Role = Children.IsSome ? AccessRole.TreeItem : AccessRole.Row,
                        Label = label,
                        Expanded = row.Disclosure.Expanded,
                        Grid = new AccessGrid { RowIndex = index, ColumnSpan = row.Item.IsLeft ? count : 1 },
                        Collection = row.Access(hierarchical, selected.Contains(row.Key)),
                    },
                };
            }

            Seq<Key> selectable = rows.Filter(static row => row.Item.IsRight).Map(static row => row.Key).Strict();
            Part.Choose choose = new(selectable, Chosen) {
                Hovered = Hovered,
                Activated = Activated,
                Lifted = Moved.Map<Func<Seq<Key>, IO<Transfer>>>(_ => moving => IO.pure<Transfer>(new Transfer.Keys(moving.Choose(key =>
                    indexed.Find(key).Map(entry => Group.IsSome ? entry.Row.Path.Tail : entry.Row.Path))))),
            };
            View Listed(Func<View, Key, View> wrap) => new List(PhysicalAxis.Vertical, keys, key => indexed.Find(key)
                .Map(entry => entry.Row.Item.IsRight ? wrap(Line(entry.Row, entry.Index, entry.Number), key) : Line(entry.Row, entry.Index, entry.Number))
                .IfNone(static () => new Layers())) {
                VariableExtent = hierarchical || Estimate.IsSome,
                Estimate = Estimate,
                Anchor = selection.Lead,
                BoxSizing = fillWidth,
            };
            View content = Chosen.IsSome || Hovered.IsSome || Activated.IsSome || Moved.IsSome
                ? choose.Drawn(Listed) with { Spoken = Accessible.Derived }
                : Listed(static (view, _) => view);
            return new Scroll(PhysicalAxis.Vertical, content) { KeepsEnd = Follows }.Grown();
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
            item => item.Match(Left: static group => group.Rows, Right: row => Children.Map(children => sort(children(row))).IfNone([])).Map(Datum),
            item => item.Match(Left: static group => new Key.Named(nameof(Group)).Under(group.Key), Right: Identity),
            (item, key) => Expanded(item.Match(Left: static group => group.Key, Right: _ => key)),
            Find.Terms.IsEmpty && Group.IsNone ? None : Some<Func<Either<(Key Key, Seq<T> Rows), T>, bool>>(item => item.ToOption().Exists(matches)),
            ScopeDescendants ? Some<Func<Either<(Key Key, Seq<T> Rows), T>, Seq<Key>, Key>>((item, path) =>
                item.Match(Left: _ => path[^1], Right: _ => Keyed.Address(Group.IsSome ? path.Tail : path, scopeDescendants: true))) : None);
    }

    private Func<Seq<T>, Seq<T>> Sorter(Context context, HashMap<Key, Column<T>> columns, HashMap<Key, Func<T, Option<string>>> printed) {
        Func<System.Collections.Generic.IEnumerable<T>, IOrderedEnumerable<T>> OrderBy<TOrder>(Func<T, TOrder> key, Comparison<TOrder> compare) {
            System.Collections.Generic.Comparer<TOrder> comparer = System.Collections.Generic.Comparer<TOrder>.Create(compare);
            return rows => rows is IOrderedEnumerable<T> sorted ? sorted.CreateOrderedEnumerable(key, comparer, descending: false) : rows.OrderBy(key, comparer);
        }

        Seq<Func<System.Collections.Generic.IEnumerable<T>, IOrderedEnumerable<T>>> orders = Sorts.Choose(entry => {
            bool reversed = entry.Direction is ListSortDirection.Descending;
            return columns.Find(entry.Column)
                .Bind(column => column.Order.Map(order => OrderBy(identity, (left, right) => reversed ? order(right, left) : order(left, right)))
                    || printed.Find(column.Key).Map(read => OrderBy(read, Compare)));

            int Compare(Option<string> left, Option<string> right)
                => (from first in left
                    from second in right
                    select context.Format.Culture.CompareInfo.Compare(reversed ? second : first, reversed ? first : second, CompareOptions.NumericOrdering))
                    .IfNone(() => right.IsSome.CompareTo(left.IsSome));
        }).Strict();
        return orders.IsEmpty ? identity : rows => toSeq(orders.Tail.Fold(orders[0](rows), static (held, order) => order(held)));
    }

    // --- [CELLS]

    private View Content(Context context, Column<T> column, T row, Key key)
        => (column.Cell.Map(cell => cell(row))
            || column.Field.Map(field => Form.Control(field, Held(context, row, key)))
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
        int rowIndex, int colIndex, Option<View> handle = default)
        => new([new Flex(PhysicalAxis.Horizontal, content) { Align = new UnitPoint(held.Column.Align, Fraction.Half) }, .. handle.ToSeq()]) {
            Key = held.Column.Key,
            Align = UnitPoint.Trailing,
            Style = new(StyleRole.Cell),
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill) { Sticks = held.Layout.Pinned ? Some(PhysicalAxis.Horizontal) : None },
            Spoken = Accessible.Derived with {
                Role = role,
                Label = rowIndex is 0 ? Some(held.Column.Name) : None,
                Grid = new AccessGrid { RowIndex = rowIndex, ColumnIndex = colIndex, HeaderAxis = rowIndex is 0 ? PhysicalAxis.Horizontal : None },
            },
        };

    private Snapshot<T> Held(Context context, T row, Key key)
        => new([row], (property, edit) => Edited.Map(edited => edited(key, edit)).IfNone(() => IO.fail<Unit>(Fault.Of(SkiaReason.Derived, property.Key)))) {
            Format = context.Format,
            Locked = Edited.IsSome && Editable(key) ? [] : [new Key.Path([])],
        };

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
           let least = column.Width.Limits.Clamped(rest.Fold(context.Theme.Control, float.Min), context.Theme)
           let most = column.Width.Limits.Clamped(float.Max(width, context.Width), context.Theme)
           where least < most
           from range in (context.RightToLeft ? AxisRange.Validated(most, least) : AxisRange.Validated(least, most)).ToOption()
           let plane = new PlotPlane.Track(PhysicalAxis.Horizontal, new Axis.Linear(range))
           select (Form.Resizer(sized, column.Key, column.Name, width, rest, plane) with {
               Face = static (_, _) => new Layers(new Layers { Style = new(StyleRole.Grip) }) {
                   Style = Look.Styled(StyleRole.Handle, ViewStyle.Unpainted with { States = [(StyleState.Changed, ViewStyle.Unpainted)] }),
               }.Grown(),
           }).Drawn(plane) with {
               Key = Editing.Key.Slot.Handle.Under(column.Key),
               BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Icons(1f)), Sizing.Fill),
           };

    private Flex Menu(CultureInfo culture) {
        Messages messages = Messages.Of(typeof(View).Assembly);
        return new Flex(PhysicalAxis.Vertical, Columns.Map(column => (View)new Flex(PhysicalAxis.Horizontal,
            Layout.Map(layout => (View)new Toggle(Flag(layout, column, static placed => !placed.Hidden,
                static (placed, shown) => placed with { Hidden = !shown })) {
                Key = new Key.Named(nameof(ColumnLayout.Hidden)).Under(column.Key),
                Content = [column.Header],
            }).IfNone(column.Header).Cons(
                Sort.Filter(_ => column.Order.IsSome || column.Text.IsSome || column.Field.IsSome).Map(sort => (View)new Layers {
                    Key = new Key.Named(nameof(Sort)).Under(column.Key),
                    Style = new(StyleRole.Sorter) { States = Rank(column.Key).Map(static rank => Direction(rank.Direction)).IfNone([]).Union(sort.Settable ? [] : [StyleState.Disabled]) },
                    Behavior = Behavior.None with {
                        Part = sort.Settable ? Some<Part>(new Part.Press(_ => sort.Edited(new Edit<Seq<(Key Column, ListSortDirection Direction)>>(
                            EditPhase.Commit, current => Cycled(current, column.Key)) { Value = Sorts }))) : None,
                    },
                    Spoken = Accessible.Derived with {
                        Role = AccessRole.Button,
                        Label = messages.Write(culture, "Table.Sort", ("column", column.Name), ("direction", Rank(column.Key).Map(static rank => rank.Direction switch {
                            ListSortDirection.Ascending => "ascending",
                            ListSortDirection.Descending => "descending",
                        }).IfNone("none"))),
                    },
                }).ToSeq()
                + Layout.Map(layout => (View)new Toggle(Flag(layout, column, static placed => placed.Pinned, static (placed, pinned) => placed with { Pinned = pinned }) with {
                    Name = messages.Write(culture, "Table.Pin", ("column", column.Name)),
                }) {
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
    }

    // --- [ARRANGEMENT]

    private Bound<Selection> Sorting(Context context, Seq<(Column<T> Column, ColumnLayout Layout)> shown, HashSet<Key> sortable) {
        Seq<(Key Column, ListSortDirection Direction)> sorts = Sorts;
        Selection selected = new Selection.Many(sorts.Map(static entry => entry.Column)) { Anchor = sorts.Head.Map(static entry => entry.Column) };
        return new(new Key.Path(shown.Map(static held => held.Column.Key)), context.Format.Culture.TextInfo.Listed(shown.Map(static held => held.Column.Name)),
            Some(selected), edit => Sort.Filter(_ => edit.Phase == EditPhase.Commit).Map(sort => IO.lift(edit.Change(selected))
                .Bind(next => next.Lead.ForAll(sortable.Contains) ? sort.Write(EditPhase.Commit, Ranked(sorts, next, sortable)) : unitIO)).IfNone(unitIO)) {
            Settable = Sort.Exists(static sort => sort.Settable),
        };
    }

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

    private static Seq<(Key Column, ListSortDirection Direction)> Cycled(Seq<(Key Column, ListSortDirection Direction)> sorts, Key key)
        => sorts.Map(static (entry, index) => (entry.Column, entry.Direction, Index: index)).Find(held => held.Column == key).Match(
            Some: held => held.Direction switch {
                ListSortDirection.Descending => sorts.Filter(entry => entry.Column != key),
                ListSortDirection.Ascending => toSeq(sorts.Replace(held.Index, (key, ListSortDirection.Descending))),
            },
            None: () => sorts.Add((key, ListSortDirection.Ascending)));

    private static Seq<(Key Column, ListSortDirection Direction)> Ranked(Seq<(Key Column, ListSortDirection Direction)> sorts, Selection next, HashSet<Key> visible) {
        HashMap<Key, ListSortDirection> directions = Keyed.Index(sorts);
        return next.Ordered.Filter(visible.Contains).Strict() switch {
            [var only] when next.Lead == Some(only) => sorts.ForAll(entry => entry.Column == only) ? Cycled(sorts, only) : [(only, ListSortDirection.Ascending)],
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
