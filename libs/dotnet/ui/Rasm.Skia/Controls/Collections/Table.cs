using System.ComponentModel;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColumnLayout(Key Column) {
    public bool Hidden { get; init; }
    public bool Pinned { get; init; }
}

[Description("One column of a table. It sorts by its order, else by the number of its field, else by its text with the digits in it counted as numbers")]
public sealed record Column<T>(Key Key, string Name) where T : notnull {
    private sealed record Reading(QuantityFormat Format) : FieldReader<T, Func<T, CellValue>> {
        public override Func<T, CellValue> Read<TValue>(Field<T, TValue> field) => Of(field.Member, field.Kind);

        public override Func<T, CellValue> Read<TItem>(Items<T, TItem> items) => Of(items.Member, items.Kind);

        private Func<T, CellValue> Of<TValue>(Property<T, TValue> member, Option<ControlKind> kind) where TValue : notnull
            => row => (from value in member.Read(row)
                       let domain = member.Domain(row)
                       where !TextField.Masked(domain, kind)
                       select new CellValue(CellValue.Ordered(value), Some(domain.Written(Format, value)))).IfNone(CellValue.Blank);
    }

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

    internal bool Sortable => Order.IsSome || Field.IsSome || Text.IsSome;

    internal View Header => new View.Flex(PhysicalAxis.Horizontal, Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq().Add(new View.Text(Name) { Role = TypeRole.Label, MaxLines = 1 }));

    internal Option<Func<T, CellValue>> Values(QuantityFormat format)
        => Field.Map(field => field.Read(new Reading(format))) || Text.Map<Func<T, CellValue>>(static text => row => new CellValue(None, Some(text(row))));
}

internal sealed record CellValue(Option<IComparable> Order, Option<string> Text) {
    internal static CellValue Blank { get; } = new(None, None);

    private int Rank => (Order.IsSome, Text.IsSome) switch { (true, _) => 0, (false, true) => 1, (false, false) => 2 };

    internal static Option<IComparable> Ordered<TValue>(TValue value) where TValue : notnull {
        return Domain.Number(value).Filter(static number => !double.IsNaN(number)).Map<IComparable>(static number => number)
            || (value is IOptional optional ? optional.MatchUntyped(Own, static () => Option<IComparable>.None) : Own(value));

        static Option<IComparable> Own(object? held) => held is IComparable own and not (string or Enum) ? Some(own) : None;
    }

    internal static Comparison<CellValue> By(ListSortDirection direction, CompareInfo collation) {
        return (left, right) => (
                (from first in left.Order
                 from second in right.Order
                 select Directed(first.CompareTo(second)))
                || (from first in left.Text
                    from second in right.Text
                    where left.Order.IsNone && right.Order.IsNone
                    select Directed(collation.Compare(first, second, CompareOptions.NumericOrdering))))
            .IfNone(() => left.Rank.CompareTo(right.Rank));

        int Directed(int order) => direction switch { ListSortDirection.Ascending => int.Sign(order), ListSortDirection.Descending => -int.Sign(order) };
    }
}

internal sealed record Table<T>(CollectionView<T> Collection, Content<Seq<T>> Rows, Seq<Column<T>> Columns) : View.Component where T : notnull {
    private static readonly Key s_sharedColumns = new Key.Named(nameof(Table<>) + nameof(Columns));

    internal Option<Bound<HashMap<Key, float>>> Sized { get; init; }
    internal Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }
    internal Option<Func<Key, IO<Unit>>> Activated { get; init; }
    internal Func<T, Key, Seq<Command<Unit>>> Actions { get; init; } = static (_, _) => [];
    internal Option<Func<Key, Edit<T>, IO<Unit>>> Edited { get; init; }
    internal Func<Key, bool> Editable { get; init; } = static _ => true;
    internal Option<Func<Seq<Key>, Key, Placement, Fin<IO<Unit>>>> Moved { get; init; }

    private bool Hierarchical => Collection.Children.IsSome || Collection.Grouped.IsSome;

    private Seq<(Key Column, ListSortDirection Direction)> Sorts => Collection.Sort.Bind(static sort => sort.Value).IfNone([]);

    private HashMap<Key, float> Widths => Sized.Bind(static sized => sized.Value).IfNone([]);

    public override View Build(BuildContext context) {
        BoxSizing fillWidth = BoxSizing.Content with { Width = Sizing.Fill };
        HashMap<Key, Column<T>> columns = Keyed.Index(Columns.Map(static column => (column.Key, column)));
        Seq<(Column<T> Column, ColumnLayout Layout)> shown = toSeq(Layouted(Collection.ColumnLayouts.Bind(static layout => layout.Value).IfNone([]))
            .Filter(static layout => !layout.Hidden).Choose(layout => columns.Find(layout.Column).Map(column => (Column: column, Layout: layout)))
            .OrderByDescending(static held => held.Layout.Pinned)).Strict();
        HashMap<Key, float> widths = Widths;
        Seq<Sizing> sizes = shown.Map(held => widths.Find(held.Column.Key).Bind(static width => StyleLength.Validated(width).ToOption())
            .Map<Sizing>(width => new Sizing.Fixed(width) { Limits = held.Column.Width.Limits }).IfNone(held.Column.Width));
        Tracks tracks = new((Collection.Numbered ? Seq(Sizing.Content) : []) + sizes) { Shared = Collection.Key.Map(s_sharedColumns.Under).IfNone(s_sharedColumns) };
        TableRows<T> rows = context.Remembered(new TableContents<T>(Collection.Identity, shown.Map(static held => held.Column).Strict(),
            Sorts.Choose(entry => columns.Find(entry.Column).Map(column => (column, entry.Direction))).Strict(), Collection.Asked, context.Format) {
            Matched = Collection.Matched,
            Children = Collection.Children,
            Group = Collection.Grouped,
            Open = Collection.Open.Bind(static open => open.Value).IfNone([]),
            ScopeDescendants = Collection.ScopeDescendants,
            Items = Rows.Current.IfNone([]),
        }, static contents => new TableRows<T>(contents));
        int footer = rows.Keys.Count + 1;
        bool hasFooter = shown.Exists(static held => held.Column.Footer.IsSome);
        int offset = Collection.Numbered ? 1 : 0;
        int count = shown.Count + offset;
        Accessible grid = Accessible.Derived with {
            Role = Collection.Children.IsSome ? AccessRole.Tree : AccessRole.Grid,
            Grid = new AccessGrid { RowCount = hasFooter ? footer + 1 : footer, ColumnCount = count },
            Collection = new AccessSet { SetSize = rows.Keys.Count, MultiSelectable = Selection.Of(Collection.Chosen) is Selection.Many && Collection.Chosen.IsSome },
        };
        Func<Option<int>, View> number = LineNumbers.Of(Collection.Numbered ? rows.Selectable.Count : 0, context.Format.Culture);
        Seq<View> Gutter(Option<int> at) => Collection.Numbered ? [number(at) with {
            Style = StyleRole.Gutter,
            BoxSizing = new BoxSizing(Sizing.Content, Sizing.Fill) { Sticks = PhysicalAxis.Horizontal },
        }] : [];

        Grid Ruled(int index, Seq<View> cells) => new(tracks, [Gutter(None) + cells]) {
            Style = StyleRole.ListRow,
            BoxSizing = fillWidth,
            Spoken = Accessible.Derived with { Role = AccessRole.Row, Grid = new AccessGrid { RowIndex = index } },
        };
        Grid Header(Func<View, Key, View> member)
            => Ruled(0, shown.Map((held, index) => member(Head(context, held, index + offset), held.Column.Key)));
        Seq<Key> visibleColumns = shown.Map(static held => held.Column.Key).Strict();
        HashSet<Key> sortable = toHashSet(shown.Filter(static held => held.Column.Sortable).Map(static held => held.Column.Key));
        View header = Collection.Sort.IsSome || Collection.ColumnLayouts.IsSome
            ? new Opening(new Interaction.Choose(visibleColumns, Sorting(context, shown, sortable)) {
                Order = Collection.ColumnLayouts.Map(layout => (layout with { Value = layout.Value.IfNone([]) }).Focused<Seq<Key>>(
                    _ => visibleColumns,
                    (placed, order) => Keyed.Reordered(Layouted(placed), static held => held.Column, toHashSet(visibleColumns), order))),
                Pinned = toHashSet(shown.Filter(static held => held.Layout.Pinned).Map(static held => held.Column.Key)),
            }.Drawn(Header),
                new Lazy<View>(() => Menu(context.Format.Culture))) { Trigger = new Trigger.Secondary(), BoxSizing = fillWidth }
            : Header(static (cell, _) => cell);
        View table = new Scroll(PhysicalAxis.Horizontal, new Flex(PhysicalAxis.Vertical,
            Seq(header, Divider(PhysicalAxis.Vertical), Rows.Drawn(_ => (rows.Keys.IsEmpty ? Collection.Query.Unfound(context.Format.Culture) : None).IfNone(Body)))
            + (hasFooter ? Seq(Divider(PhysicalAxis.Vertical), Ruled(footer, shown.Map<View>((held, index) => Framed(held,
                held.Column.Footer.Map(draw => draw(rows.Found)).IfNone(static () => new Layers()), AccessRole.GridCell, footer, index + offset)))) : [])) {
            Spoken = grid,
        }.Grown()) { Style = ElementStyle.None with { States = [StyleState.Borderless] } }.Grown();
        return Collection.Query.Above(table, Keyed.First(rows.Selectable, Activated, Collection.Chosen));

        View Body() {
            Selection selection = Selection.Of(Collection.Chosen);
            HashSet<Key> selected = toHashSet(selection.Ordered);
            View Line(OutlineRow<TableEntry<T>> row, int index, int ordinal) {
                Seq<View> Lead(Key target, Option<string> label)
                    => Hierarchical ? row.Indented(_ => Collection.Open.Filter(_ => Collection.Asked.Terms.IsEmpty).Bind(open => Keyed.Toggled(open, target)), label) : [];
                (Option<string> label, Key target, View body, Seq<Command<Unit>> menu, Option<View> help) = row.Item switch {
                    TableEntry<T>.Heading group => (Some(group.Key.Identifier), group.Key, (View)new Flex(PhysicalAxis.Horizontal,
                        Lead(group.Key, group.Key.Identifier).Add(Collection.GroupFace.Map(face => face(group.Key, group.Rows)).IfNone(() =>
                            new Flex(PhysicalAxis.Horizontal, new Text(group.Key.Identifier) { MaxLines = 1 }.Cons(row.Count(context.Format.Culture).ToSeq())) {
                                Align = UnitPoint.Leading,
                                BoxSizing = fillWidth,
                            }))) { Style = StyleRole.Header, BoxSizing = fillWidth with { Sticks = PhysicalAxis.Vertical } }, Seq<Command<Unit>>(), Option<View>.None),
                    TableEntry<T>.Datum { Value: var datum } => Filled(datum),
                };
                Option<Drop> drop = Moved.Map(moved => new Drop((transfer, _, placement) => Moving(transfer).ToFin(Fault.Of(SkiaReason.Unfit, transfer))
                    .Bind(keys => moved(keys, target, placement))) { Nests = Collection.Children.IsSome });
                return (drop.IsSome ? new Flex(PhysicalAxis.Vertical, body) { BoxSizing = fillWidth with { Sticks = body.BoxSizing.Sticks } } : body) with {
                    Key = row.Key,
                    Behavior = body.Behavior with { Menu = menu, Drop = drop, Help = help },
                    Spoken = Accessible.Derived with {
                        Role = Collection.Children.IsSome ? AccessRole.TreeItem : AccessRole.Row,
                        Label = label,
                        Expanded = row.Disclosure.Expanded,
                        Grid = new AccessGrid { RowIndex = index, ColumnSpan = row.Item is TableEntry<T>.Heading ? count : 1 },
                        Collection = row.Access(Hierarchical, selected.Contains(row.Key)),
                    },
                };

                (Option<string> Label, Key Target, View Body, Seq<Command<Unit>> Menu, Option<View> Help) Filled(T datum) {
                    Option<string> name = rows.Named(datum);
                    Seq<View> lead = Lead(row.Key, name);
                    Option<SearchMatch> match = Collection.Matched.Bind(read => read(datum));
                    return (name, row.Key, new Grid(tracks, [Gutter(ordinal) + shown.Map<View>((held, column) => {
                        View cell = Content(context, held.Column, datum, row.Key);
                        return Framed(held, column is 0 && !lead.IsEmpty ? new Flex(PhysicalAxis.Horizontal, lead.Add(cell)) : cell,
                            Collection.Children.IsSome ? None : Some(AccessRole.GridCell), index, column + offset, match.Filter(_ => column is 0).Map(static found => found.Meter));
                    })]) { BoxSizing = fillWidth }, Actions(datum, row.Key), match.Bind(found => found.Reasons(Collection.Asked, context.Format.Culture)));
                }
            }

            Option<Seq<Key>> Moving(DataTransfer transfer)
                => (transfer.Origin.Filter(rows.ByKey.ContainsKey).Strict(), transfer) switch {
                    ( { IsEmpty: false } own, _) => Some(own),
                    (_, DataTransfer.Keys { Paths: var paths }) => Some(paths.Filter(static path => !path.IsEmpty).Map(path => Keyed.Address(path, Collection.ScopeDescendants)).Strict()),
                    (_, DataTransfer.Files or DataTransfer.Text or DataTransfer.Color) => None,
                };

            Interaction.Choose choose = new(rows.Selectable, Collection.Chosen) {
                Hovered = Hovered,
                Activated = Activated,
            };
            View Listed(Func<View, Key, View> wrap) => new List(PhysicalAxis.Vertical, rows.Keys, key => rows.ByKey.Find(key)
                .Map(entry => entry.Row.Item is TableEntry<T>.Datum ? wrap(Line(entry.Row, entry.Index, entry.Number), key) : Line(entry.Row, entry.Index, entry.Number))
                .IfNone(static () => new Layers())) {
                VariableExtent = Hierarchical || Collection.Estimate.IsSome,
                Estimate = Collection.Estimate,
                Anchor = selection.Lead,
                BoxSizing = fillWidth,
            };
            Behavior transfers = Collection.Transfers(key => rows.ByKey.Find(key).Map(entry => (Collection.Grouped.IsSome ? entry.Row.Path.Tail : entry.Row.Path,
                entry.Row.Above.Add(entry.Row.Item).Choose(static held => held is TableEntry<T>.Datum { Value: var item } ? Some(item) : None))), moves: Moved.IsSome);
            View content = Collection.Chosen.IsSome || Hovered.IsSome || Activated.IsSome || transfers.Lift.IsSome
                ? choose.Drawn(Listed) with { Spoken = Accessible.Derived }
                : Listed(static (view, _) => view);
            return new Scroll(PhysicalAxis.Vertical, content) { KeepsEnd = Collection.Follows, Behavior = transfers }.Grown();
        }
    }

    // --- [CELLS]

    private View Content(BuildContext context, Column<T> column, T row, Key key)
        => (column.Cell.Map(cell => cell(row))
            || column.Field.Map(field => Form.Control(field, Held(context, row, key)))
            || column.Text.Map<View>(text => {
                string value = text(row);
                View written = new Text(Collection.Asked.Marked(value, context.Format.Culture)) { MaxLines = 1 };
                return column.Renamed.Map(renamed => TextField.Inline(written, new Bound<string>(column.Key, column.Name, Some(value), edit => renamed(row, edit)) {
                    Settable = true,
                    Format = context.Format,
                })).IfNone(written);
            })).IfNone(static () => new Layers());

    private static Layers Framed((Column<T> Column, ColumnLayout Layout) held, View content, Option<AccessRole> role,
        int rowIndex, int colIndex, Option<View> beside = default)
        => new([new Flex(PhysicalAxis.Horizontal, content) { Align = new UnitPoint(held.Column.Align, Fraction.Half) }, .. beside.ToSeq()]) {
            Key = held.Column.Key,
            Align = UnitPoint.Trailing,
            Style = StyleRole.Cell,
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill) { Sticks = held.Layout.Pinned ? Some(PhysicalAxis.Horizontal) : None },
            Spoken = Accessible.Derived with {
                Role = role,
                Label = rowIndex is 0 ? Some(held.Column.Name) : None,
                Grid = new AccessGrid { RowIndex = rowIndex, ColumnIndex = colIndex, HeaderAxis = rowIndex is 0 ? PhysicalAxis.Horizontal : None },
            },
        };

    private Snapshot<T> Held(BuildContext context, T row, Key key)
        => Keyed.Held(Seq(row), context.Format, Edited.Filter(_ => Editable(key)).Map<Func<Edit<T>, IO<Unit>>>(edited => edit => edited(key, edit)));

    // --- [HEADER]

    private Layers Head(BuildContext context, (Column<T> Column, ColumnLayout Layout) held, int colIndex)
        => Framed(held, Rank(held.Column.Key).Match(
            Some: entry => new Flex(PhysicalAxis.Horizontal, Seq(held.Column.Header, new Layers { Style = new(StyleRole.Sorter) { States = Direction(entry.Direction) } })
                + (Sorts.Count > 1
                    ? Seq(CommandAppearance.Badge((entry.Index + 1).ToString(context.Format.Culture))) : [])),
            None: () => held.Column.Header), AccessRole.GridCell, rowIndex: 0, colIndex, Resizing(context, held.Column));

    private Option<View> Resizing(BuildContext context, Column<T> column)
        => from sized in Sized.Filter(static sized => sized.Settable)
           let rest = column.Width.Definite(context.Theme)
           from width in Widths.Find(column.Key) || rest
           let least = column.Width.Limits.Clamped(rest.Fold(context.Theme.Control, float.Min), context.Theme)
           let most = column.Width.Limits.Clamped(float.Max(width, context.Width), context.Theme)
           where least < most
           from range in (context.RightToLeft ? AxisRange.Validated(most, least) : AxisRange.Validated(least, most)).ToOption()
           let plane = new PlotPlane.Track(PhysicalAxis.Horizontal, range)
           select (View)new ResizeHandle(sized, column.Key, width, plane) {
               Name = Readout.Words.Write(context.Format.Culture, "Item.Resize", ("item", column.Name)),
               Rest = rest,
               Face = new Layers(new Layers { Style = StyleRole.Grip }) {
                   Style = ElementStyle.Styled(StyleRole.Handle, ViewStyle.Unpainted with { States = [(StyleState.Changed, ViewStyle.Unpainted)] }),
               }.Grown(),
               Key = View.Handle.Under(column.Key),
               BoxSizing = new BoxSizing(new Sizing.Fixed(new StyleLength { Icons = 1f }), Sizing.Fill),
           };

    private Flex Menu(CultureInfo culture) {
        return new Flex(PhysicalAxis.Vertical, Columns.Map(column => (View)new Flex(PhysicalAxis.Horizontal,
            Collection.ColumnLayouts.Map(layout => (View)new Toggle(Flag(layout, column, static placed => !placed.Hidden,
                static (placed, shown) => placed with { Hidden = !shown })) {
                Key = new Key.Named(nameof(ColumnLayout.Hidden)).Under(column.Key),
                Content = [column.Header],
            }).IfNone(column.Header).Cons(
                Collection.Sort.Filter(_ => column.Sortable).Map<View>(sort => Buttons.Pressable([], sort.Settable
                    ? Some<Interaction>(new Interaction.Press(_ => sort.Edited(new Edit<Seq<(Key Column, ListSortDirection Direction)>>(
                        EditPhase.Commit, current => Cycled(current, column.Key)) { Value = Sorts })))
                    : None, Accessible.Derived with {
                        Label = Readout.Words.Write(culture, "Table.Sort", ("column", column.Name), ("direction", Rank(column.Key).Map(static rank => rank.Direction switch {
                            ListSortDirection.Ascending => "ascending",
                            ListSortDirection.Descending => "descending",
                        }).IfNone("none"))),
                    }, Rank(column.Key).Map(static rank => Direction(rank.Direction)).IfNone([]), StyleRole.Sorter) with {
                    Key = new Key.Named(nameof(Collection.Sort)).Under(column.Key),
                }).ToSeq()
                + Collection.ColumnLayouts.Map(layout => (View)new Toggle(Flag(layout, column, static placed => placed.Pinned, static (placed, pinned) => placed with { Pinned = pinned }) with {
                    Name = Readout.Words.Write(culture, "Table.Pin", ("column", column.Name)),
                }) {
                    Key = new Key.Named(nameof(StyleRole.Pin)).Under(column.Key),
                    Kind = ControlKind.Button,
                    Content = [new Layers { Style = StyleRole.Pin }],
                }).ToSeq())) {
            Key = column.Key,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        })) {
            Style = StyleRole.Menu,
            Spoken = Accessible.Derived with { Role = AccessRole.List },
        };
    }

    // --- [ARRANGEMENT]

    private Bound<Selection> Sorting(BuildContext context, Seq<(Column<T> Column, ColumnLayout Layout)> shown, HashSet<Key> sortable) {
        Seq<(Key Column, ListSortDirection Direction)> sorts = Sorts;
        Selection selected = new Selection.Many(sorts.Map(static entry => entry.Column)) { Anchor = sorts.Head.Map(static entry => entry.Column) };
        return new(new Key.Path(shown.Map(static held => held.Column.Key)), context.Format.Listed(shown.Map(static held => held.Column.Name)),
            Some(selected), edit => Collection.Sort.Filter(_ => edit.Phase == EditPhase.Commit).Map(sort => IO.lift(edit.Change(selected))
                .Bind(next => next.Lead.ForAll(sortable.Contains) ? sort.Write(EditPhase.Commit, Ranked(sorts, next, sortable)) : unitIO)).IfNone(unitIO)) {
            Settable = Collection.Sort.Exists(static sort => sort.Settable),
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
}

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
