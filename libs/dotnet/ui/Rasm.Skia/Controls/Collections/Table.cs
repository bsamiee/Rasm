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
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColumnLayout(Key Column) {
    public bool Hidden { get; init; }
    public bool Pinned { get; init; }
}

public sealed record Column<T>(Key Key, string Name) where T : notnull {
    private sealed record Reading(QuantityFormat Format) : FieldReader<T, Func<T, CellValue>> {
        public override Func<T, CellValue> Read<TValue>(Field<T, TValue> field) => Of(field.Member, field.Kind);
        public override Func<T, CellValue> Read<TItem>(Items<T, TItem> items) => Of(items.Member, items.Kind);

        private Func<T, CellValue> Of<TValue>(Property<T, TValue> member, Option<ControlKind> kind) where TValue : notnull
            => row => (from value in member.Read(row)
                       let domain = member.Domain(row)
                       where !TextField.Masked(domain, kind)
                       select new CellValue(CellValue.Ordered(value), Some(domain.Written(Format, value)))).IfNone(default(CellValue));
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

internal readonly record struct CellValue(Option<IComparable> Order, Option<string> Text) {
    internal static Option<IComparable> Ordered<TValue>(TValue value) where TValue : notnull {
        return Domain.Number(value).Filter(static number => !double.IsNaN(number)).Map<IComparable>(static number => number)
            || (value is IOptional optional ? optional.MatchUntyped(Own, static () => Option<IComparable>.None) : Own(value));

        static Option<IComparable> Own(object? held) => held is IComparable own and not (string or Enum) ? Some(own) : None;
    }

    internal static Comparison<CellValue> By(ListSortDirection direction, CompareInfo collation) {
        return (left, right) => (right.Order.IsSome, right.Text.IsSome).CompareTo((left.Order.IsSome, left.Text.IsSome)) switch {
            0 => direction is ListSortDirection.Descending ? Compare(right, left) : Compare(left, right),
            var rank => rank,
        };

        int Compare(CellValue left, CellValue right)
            => ((left.Order, right.Order).Apply(static (one, two) => one.CompareTo(two)).As()
                || (left.Text, right.Text).Apply((one, two) => collation.Compare(one, two, CompareOptions.NumericOrdering)).As()).IfNone(0);
    }
}

internal sealed record Table<T>(CollectionView<T> Collection, CollectionRows<T> Rows,
    Seq<Column<T>> Fields, Seq<(Column<T> Column, ColumnLayout Layout)> Shown) : View.Component where T : notnull {
    private static readonly Key s_sharedColumns = new Key.Named(nameof(Table<>) + nameof(CollectionView<>.Columns));

    private readonly HashMap<Key, (int Index, ListSortDirection Direction)> _ranks = Keyed.Index(Collection.Sorts.Map(static (entry, index) => (entry.Column, (index, entry.Direction))));

    public override View Build(BuildContext context) {
        CultureInfo culture = Collection.Format.Culture;
        Interaction.Choose choice = Collection.Chooser(Rows) with { Highlighted = toHashSet(Collection.Hover.ToSeq()) };
        Option<Bound<HashMap<Key, float>>> sized = Collection.Sized || Collection.Layout.Map(layout => layout.Sized(Collection.Unfolding(new Key.Named(nameof(SessionLayout.Sized)))));
        HashMap<Key, float> widths = sized.Bind(static held => held.Value).IfNone([]);
        Option<Bound<HashMap<Key, float>>> sizing = sized.Filter(static held => held.Settable);
        Tracks tracks = new((Collection.Numbered ? Seq(Sizing.Content) : [])
            + Shown.Map(held => widths.Find(held.Column.Key).Bind(static width => StyleLength.Validated(width).ToOption())
                .Map<Sizing>(width => new Sizing.Fixed(width) { Min = held.Column.Width.Min, Max = held.Column.Width.Max }).IfNone(held.Column.Width))) {
            Shared = Collection.Key.Map(s_sharedColumns.Under).IfNone(s_sharedColumns),
        };
        int footer = Rows.Keys.Count + 1;
        bool foots = Shown.Exists(static held => held.Column.Footer.IsSome);
        Seq<T> found = foots ? Rows.Sections.Bind(static section => section.Found).Strict() : [];
        int offset = Collection.Numbered ? 1 : 0;
        Func<Option<int>, View> number = LineNumbers.Of(Collection.Numbered ? Rows.Keys.Count : 0, culture);
        return new Scroll(PhysicalAxis.Horizontal, new Flex(PhysicalAxis.Vertical, [
            Header(),
            Divider(PhysicalAxis.Vertical),
            Collection.Arriving(Rows, Body),
            .. foots ? Seq(Divider(PhysicalAxis.Vertical), Ruled(footer, Shown.Map<View>((held, index) => Framed(held,
                held.Column.Footer.Map(draw => draw(found)).IfNone(Empty), AccessibilityRole.GridCell, footer, index + offset)))) : [],
        ]) {
            Accessibility = Collection.CollectionSpeech(choice, Collection.Hierarchical ? AccessibilityRole.Tree : AccessibilityRole.Grid, PhysicalAxis.Vertical) with {
                Grid = new AccessibilityGrid { RowCount = foots ? footer + 1 : footer, ColumnCount = Shown.Count + offset },
            },
        }.Grown()) { Style = ElementStyle.None with { States = [StyleState.Borderless] } }.Grown();

        Seq<View> Gutter(Option<int> at) => Collection.Numbered ? [number(at) with {
            Style = StyleRole.Gutter,
            BoxSizing = new BoxSizing(Sizing.Content, Sizing.Fill) { Sticks = PhysicalAxis.Horizontal },
        }] : [];

        Grid Ruled(int index, Seq<View> cells) => new(tracks, [Gutter(None) + cells]) {
            Style = StyleRole.ListRow,
            Width = Sizing.Fill,
            Accessibility = new() { Role = AccessibilityRole.Row, Grid = new AccessibilityGrid { RowIndex = index } },
        };

        View Header() {
            Seq<Key> visible = Shown.Map(static held => held.Column.Key).Strict();
            return Collection.Sort.IsNone && Collection.ColumnLayouts.IsNone ? Heads(static (cell, _) => cell)
                : new Opening(new Interaction.Choose(visible, Sorting(visible)) {
                    Order = Collection.ColumnLayouts.Map(layout => (layout with { Value = layout.Value.IfNone([]) }).Focused<Seq<Key>>(
                        _ => visible,
                        (placed, order) => Keyed.Reordered(Placed(placed, Fields), static held => held.Column, toHashSet(visible), order))),
                    Pinned = toHashSet(Shown.Filter(static held => held.Layout.Pinned).Map(static held => held.Column.Key)),
                }.Drawn(Heads), () => Menu(culture)) { Trigger = new Trigger.Secondary(), Width = Sizing.Fill };

            Grid Heads(Func<View, Key, View> member) => Ruled(0, Shown.Map((held, index) => member(Head(held, index + offset), held.Column.Key)));
        }

        Layers Head((Column<T> Column, ColumnLayout Layout) held, int colIndex)
            => Framed(held, _ranks.Find(held.Column.Key).Match(
                Some: entry => new Flex(PhysicalAxis.Horizontal, Seq(held.Column.Header, new Layers { Style = new(StyleRole.Sorter) { States = Direction(entry.Direction) } })
                    + (Collection.Sorts.Count > 1 ? Seq(CommandAppearance.Badge(culture.Figure(entry.Index + 1))) : [])),
                None: () => held.Column.Header), AccessibilityRole.GridCell, rowIndex: 0, colIndex, Resizing(held.Column));

        Option<View> Resizing(Column<T> column)
            => from bound in sizing
               let rest = column.Width.Definite(context.Theme)
               from width in widths.Find(column.Key) || rest
               let least = column.Width.Clamped(rest.Fold(context.Theme.Control, float.Min), context.Theme)
               let most = column.Width.Clamped(float.Max(width, context.Width), context.Theme)
               where least < most
               select (View)new ResizeHandle(bound, column.Key, width, (least, most)) {
                   Name = Readout.Words.Write(culture, "Item.Resize", ("item", column.Name)),
                   Rest = rest,
                   Face = new Layers(new Layers { Style = StyleRole.Grip }) {
                       Style = ElementStyle.Styled(StyleRole.Handle, ViewStyle.Unpainted with { States = [(StyleState.Changed, ViewStyle.Unpainted)] }),
                   }.Grown(),
                   Key = Handle.Under(column.Key),
                   BoxSizing = new BoxSizing(new Sizing.Fixed(new StyleLength { Icons = 1f }), Sizing.Fill),
               };

        View Body() => new Scroll(PhysicalAxis.Vertical, choice.Drawn(member => Collection.Windowed(Rows,
            (row, _) => member(Line(row), row.Key), (_, _) => context.Theme.Control, context.Theme.Control) with {
            Anchor = choice.Current.Lead,
        }) with { Accessibility = AccessibilityProperties.Empty }) { KeepsEnd = Collection.Follows, Behavior = Collection.Transfers(Rows) }.Grown();

        View Line(OutlineRow<CollectionItem<T>> row) {
            int index = Rows.ByKey[row.Key].Index + 1;
            ItemViews<T> item = new(Collection, Rows, row);
            Option<string> name = row.Item.Index.Texts.Head;
            Seq<View> lead = Collection.Hierarchical ? row.Indented(key => Collection.Toggling(key), name) : [];
            Grid cells = new(tracks, [Gutter(index) + Shown.Map<View>((held, column) => {
                View cell = item.Cell(held.Column);
                return Framed(held, column is 0 && !lead.IsEmpty ? new Flex(PhysicalAxis.Horizontal, lead.Add(cell)) : cell,
                    Collection.Hierarchical ? None : Some(AccessibilityRole.GridCell), index, column + offset, row.Item.Match.Filter(_ => column is 0).Map(static match => match.Meter));
            })]) { Width = Sizing.Fill };
            Option<Drop> drop = Collection.Receiving(Rows, row.Key);
            return (drop.IsSome ? new Flex(PhysicalAxis.Vertical, cells) { Width = Sizing.Fill } : (View)cells) with {
                Behavior = Behavior.None with { Menu = item.Menu, Drop = drop, Help = row.Item.Match.Bind(match => match.Reasons(Collection.Asked, culture)) },
                Accessibility = row.Placed(Collection.Hierarchical, Collection.Selected.Contains(row.Key)) with {
                    Role = Collection.Hierarchical ? AccessibilityRole.TreeItem : AccessibilityRole.Row,
                    Label = name,
                    Expanded = row.Expanded,
                    Grid = new AccessibilityGrid { RowIndex = index },
                },
            };
        }
    }

    // --- [CELLS]

    private static Layers Framed((Column<T> Column, ColumnLayout Layout) held, View content, Option<AccessibilityRole> role,
        int rowIndex, int colIndex, Option<View> beside = default)
        => new([new Flex(PhysicalAxis.Horizontal, content) { Align = new UnitPoint(held.Column.Align, Fraction.Half) }, .. beside.ToSeq()]) {
            Key = held.Column.Key,
            Align = UnitPoint.Trailing,
            Style = StyleRole.Cell,
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill) { Sticks = held.Layout.Pinned ? Some(PhysicalAxis.Horizontal) : None },
            Accessibility = new() {
                Role = role,
                Label = rowIndex is 0 ? Some(held.Column.Name) : None,
                Grid = new AccessibilityGrid { RowIndex = rowIndex, ColumnIndex = colIndex, HeaderAxis = rowIndex is 0 ? PhysicalAxis.Horizontal : None },
            },
        };

    // --- [HEADER]

    private Flex Menu(CultureInfo culture)
        => new(PhysicalAxis.Vertical, Fields.Map(View (column) => {
            Option<ListSortDirection> sorted = _ranks.Find(column.Key).Map(static rank => rank.Direction);
            return new Flex(PhysicalAxis.Horizontal, [
                .. Collection.Sort.Filter(_ => column.Sortable).Map<View>(sort => Buttons.Pressable([], sort.Settable
                    ? Some<Interaction>(new Interaction.Press(_ => sort.Edited(new Edit<Seq<(Key Column, ListSortDirection Direction)>>(
                        EditPhase.Commit, current => Cycled(current, column.Key)) { Value = Collection.Sorts })))
                    : None, new AccessibilityProperties {
                        Label = Readout.Words.Write(culture, "Table.Sort", ("column", column.Name), ("direction", sorted.Map(static direction => direction switch {
                            ListSortDirection.Ascending => "ascending",
                            ListSortDirection.Descending => "descending",
                        }).IfNone("none"))),
                    }, sorted.Map(Direction).IfNone([]), StyleRole.Sorter) with {
                    Key = new Key.Named(nameof(Collection.Sort)).Under(column.Key),
                }).ToSeq(),
                Collection.ColumnLayouts.Map<View>(layout => new Toggle(Flag(layout, column, static placed => !placed.Hidden,
                    static (placed, shown) => placed with { Hidden = !shown })) {
                    Key = new Key.Named(nameof(ColumnLayout.Hidden)).Under(column.Key),
                    Content = [column.Header],
                }).IfNone(column.Header),
                .. Collection.ColumnLayouts.Map<View>(layout => new Toggle(Flag(layout, column, static placed => placed.Pinned, static (placed, pinned) => placed with { Pinned = pinned }) with {
                    Name = Readout.Words.Write(culture, "Table.Pin", ("column", column.Name)),
                }) {
                    Key = new Key.Named(nameof(StyleRole.Pin)).Under(column.Key),
                    Kind = ControlKind.Button,
                    Content = [new Layers { Style = StyleRole.Pin }],
                }).ToSeq(),
            ]) { Key = column.Key, Width = Sizing.Fill };
        })) {
            Style = StyleRole.Menu,
            Accessibility = new() { Role = AccessibilityRole.List },
        };

    // --- [ARRANGEMENT]

    internal static Seq<ColumnLayout> Placed(Seq<ColumnLayout> stated, Seq<Column<T>> fields)
        => toSeq(stated.IntersectBy(fields.Map(static column => column.Key), static held => held.Column)
            .UnionBy(fields.Map(static column => new ColumnLayout(column.Key)), static held => held.Column));

    private Bound<Selection> Sorting(Seq<Key> visible) {
        Seq<(Key Column, ListSortDirection Direction)> sorts = Collection.Sorts;
        HashSet<Key> sortable = toHashSet(Shown.Filter(static held => held.Column.Sortable).Map(static held => held.Column.Key));
        Selection selected = new Selection.Many(sorts.Map(static entry => entry.Column)) { Anchor = sorts.Head.Map(static entry => entry.Column) };
        return new(new Key.Path(visible), Collection.Format.Listed(Shown.Map(static held => held.Column.Name)),
            Some(selected), edit => Collection.Sort.Filter(_ => edit.Phase == EditPhase.Commit).Map(sort => IO.lift(edit.Change(selected))
                .Bind(next => next.Lead.ForAll(sortable.Contains) ? sort.Write(EditPhase.Commit, Ranked(sorts, next, sortable)) : unitIO)).IfNone(unitIO)) {
            Settable = Collection.Sort.Exists(static sort => sort.Settable),
        };
    }

    private Bound<bool> Flag(Bound<Seq<ColumnLayout>> layout, Column<T> column, Func<ColumnLayout, bool> read, Func<ColumnLayout, bool, ColumnLayout> write)
        => (layout with { Value = layout.Value.IfNone([]) }).Focused<bool>(
            placed => read(placed.Find(held => held.Column == column.Key).IfNone(() => new ColumnLayout(column.Key))),
            (placed, value) => Placed(placed, Fields).Map(held => held.Column == column.Key ? write(held, value) : held)) with {
            Key = column.Key,
            Name = column.Name,
        };

    private static HashSet<StyleState> Direction(ListSortDirection direction)
        => direction switch {
            ListSortDirection.Descending => [StyleState.Descending],
            ListSortDirection.Ascending => [StyleState.Chosen],
        };

    private static Seq<(Key Column, ListSortDirection Direction)> Cycled(Seq<(Key Column, ListSortDirection Direction)> sorts, Key key)
        => sorts.Find(held => held.Column == key).Match(
            Some: held => held.Direction switch {
                ListSortDirection.Descending => sorts.Filter(entry => entry.Column != key),
                ListSortDirection.Ascending => sorts.Map(entry => entry.Column == key ? entry with { Direction = ListSortDirection.Descending } : entry),
            },
            None: () => sorts.Add((key, ListSortDirection.Ascending)));

    private Seq<(Key Column, ListSortDirection Direction)> Ranked(Seq<(Key Column, ListSortDirection Direction)> sorts, Selection next, HashSet<Key> visible)
        => next.Ordered.Filter(visible.Contains).Strict() switch {
            [var only] when next.Lead == Some(only) => sorts.ForAll(entry => entry.Column == only) ? Cycled(sorts, only) : [(only, ListSortDirection.Ascending)],
            var held => held.Map(key => (key, _ranks.Find(key).Map(static rank => rank.Direction).IfNone(ListSortDirection.Ascending))),
        };
}
