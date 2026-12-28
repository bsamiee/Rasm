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
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;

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

internal sealed record Table<T>(CollectionView<T> Collection, CollectionRows<T> Rows, Interaction.Choose Choice) : View.Component where T : notnull {
    private static readonly Key s_sharedColumns = new Key.Named(nameof(Table<>) + nameof(CollectionView<>.Columns));

    private Option<Bound<HashMap<Key, float>>> Sized
        => Collection.Sized || Collection.Layout.Map(layout => layout.Sized(Collection.Unfolding(new Key.Named(nameof(SessionLayout.Sized)))));

    private HashMap<Key, float> Widths => Sized.Bind(static sized => sized.Value).IfNone([]);

    public override View Build(BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        Seq<(Column<T> Column, ColumnLayout Layout)> shown = Collection.Shown;
        HashMap<Key, float> widths = Widths;
        Tracks tracks = new((Collection.Numbered ? Seq(Sizing.Content) : [])
            + shown.Map(held => widths.Find(held.Column.Key).Bind(static width => StyleLength.Validated(width).ToOption())
                .Map<Sizing>(width => new Sizing.Fixed(width) { Limits = held.Column.Width.Limits }).IfNone(held.Column.Width))) {
            Shared = Collection.Key.Map(s_sharedColumns.Under).IfNone(s_sharedColumns),
        };
        int footer = Rows.Keys.Count + 1;
        bool foots = shown.Exists(static held => held.Column.Footer.IsSome);
        int offset = Collection.Numbered ? 1 : 0;
        Func<Option<int>, View> number = LineNumbers.Of(Collection.Numbered ? Rows.Keys.Count : 0, culture);
        return new Scroll(PhysicalAxis.Horizontal, new Flex(PhysicalAxis.Vertical, [
            Header(),
            Divider(PhysicalAxis.Vertical),
            Collection.Arriving(Rows, culture, Body),
            .. foots ? Seq(Divider(PhysicalAxis.Vertical), Ruled(footer, shown.Map<View>((held, index) => Framed(held,
                held.Column.Footer.Map(draw => draw(Rows.Found)).IfNone(Empty), AccessibilityRole.GridCell, footer, index + offset)))) : [],
        ]) {
            Accessibility = Collection.CollectionSpeech(Choice, Collection.Hierarchical ? AccessibilityRole.Tree : AccessibilityRole.Grid, PhysicalAxis.Vertical) with {
                Grid = new AccessibilityGrid { RowCount = foots ? footer + 1 : footer, ColumnCount = shown.Count + offset },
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
            Seq<Key> visible = shown.Map(static held => held.Column.Key).Strict();
            return Collection.Sort.IsNone && Collection.ColumnLayouts.IsNone ? Heads(static (cell, _) => cell)
                : new Opening(new Interaction.Choose(visible, Sorting(context, shown)) {
                    Order = Collection.ColumnLayouts.Map(layout => (layout with { Value = layout.Value.IfNone([]) }).Focused<Seq<Key>>(
                        _ => visible,
                        (placed, order) => Keyed.Reordered(CollectionView<T>.Placed(placed, Collection.Fields), static held => held.Column, toHashSet(visible), order))),
                    Pinned = toHashSet(shown.Filter(static held => held.Layout.Pinned).Map(static held => held.Column.Key)),
                }.Drawn(Heads), () => Menu(culture)) { Trigger = new Trigger.Secondary(), Width = Sizing.Fill };

            Grid Heads(Func<View, Key, View> member) => Ruled(0, shown.Map((held, index) => member(Head(context, held, index + offset), held.Column.Key)));
        }

        View Body() => new Scroll(PhysicalAxis.Vertical, Choice.Drawn(member => Collection.Windowed(Rows, culture,
            (row, _) => member(Line(row), row.Key), (_, _) => context.Theme.Control, context.Theme.Control) with {
            Anchor = Selection.Of(Collection.Chosen).Lead,
        }) with { Accessibility = AccessibilityProperties.Empty }) { KeepsEnd = Collection.Follows, Behavior = Collection.Transfers(Rows) }.Grown();

        View Line(OutlineRow<CollectionItem<T>> row) {
            int index = Rows.ByKey[row.Key].Index + 1;
            ItemViews<T> item = new(Collection, Rows, row, culture);
            Option<string> name = row.Item.Index.Texts.Head;
            Seq<View> lead = Collection.Hierarchical ? row.Indented(key => Collection.Toggling(key).Filter(_ => Collection.Asked.Terms.IsEmpty), name) : [];
            Grid cells = new(tracks, [Gutter(index) + shown.Map<View>((held, column) => {
                View cell = Cell(held.Column, item, culture);
                return Framed(held, column is 0 && !lead.IsEmpty ? new Flex(PhysicalAxis.Horizontal, lead.Add(cell)) : cell,
                    Collection.Hierarchical ? None : Some(AccessibilityRole.GridCell), index, column + offset, row.Item.Match.Filter(_ => column is 0).Map(static match => match.Meter));
            })]) { Width = Sizing.Fill };
            Option<Drop> drop = Collection.Receiving(Rows, row.Key);
            return (drop.IsSome ? new Flex(PhysicalAxis.Vertical, cells) { Width = Sizing.Fill } : (View)cells) with {
                Behavior = Behavior.None with { Menu = item.Menu, Drop = drop, Help = row.Item.Match.Bind(match => match.Reasons(Collection.Asked, culture)) },
                Accessibility = row.Placed(Collection.Hierarchical, Collection.Selected.Contains(row.Key)) with {
                    Role = Collection.Hierarchical ? AccessibilityRole.TreeItem : AccessibilityRole.Row,
                    Label = name,
                    Expanded = row.Disclosure.Expanded,
                    Grid = new AccessibilityGrid { RowIndex = index },
                },
            };
        }
    }

    // --- [CELLS]

    private View Cell(Column<T> column, ItemViews<T> item, CultureInfo culture) {
        T row = item.Row.Item.Item;
        return (column.Cell.Map(cell => cell(row))
            || column.Field.Map(field => Form.Control(field, item.Held))
            || column.Text.Map<View>(text => {
                string value = text(row);
                View written = new Text(Collection.Asked.Marked(value, culture)) { MaxLines = 1 };
                return column.Renamed.Map(renamed => TextField.Inline(written, new Bound<string>(column.Key, column.Name, Some(value), edit => renamed(row, edit)) {
                    Settable = true,
                    Format = item.Held.Format,
                })).IfNone(written);
            })).IfNone(Empty);
    }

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

    private Layers Head(BuildContext context, (Column<T> Column, ColumnLayout Layout) held, int colIndex)
        => Framed(held, Rank(held.Column.Key).Match(
            Some: entry => new Flex(PhysicalAxis.Horizontal, Seq(held.Column.Header, new Layers { Style = new(StyleRole.Sorter) { States = Direction(entry.Direction) } })
                + (Collection.Sorts.Count > 1 ? Seq(CommandAppearance.Badge(context.Format.Culture.Figure(entry.Index + 1))) : [])),
            None: () => held.Column.Header), AccessibilityRole.GridCell, rowIndex: 0, colIndex, Resizing(context, held.Column));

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

    private Flex Menu(CultureInfo culture)
        => new(PhysicalAxis.Vertical, Collection.Fields.Map(View (column) => {
            Option<ListSortDirection> sorted = Rank(column.Key).Map(static rank => rank.Direction);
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

    private Bound<Selection> Sorting(BuildContext context, Seq<(Column<T> Column, ColumnLayout Layout)> shown) {
        Seq<(Key Column, ListSortDirection Direction)> sorts = Collection.Sorts;
        HashSet<Key> sortable = toHashSet(shown.Filter(static held => held.Column.Sortable).Map(static held => held.Column.Key));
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
            (placed, value) => CollectionView<T>.Placed(placed, Collection.Fields).Map(held => held.Column == column.Key ? write(held, value) : held)) with {
            Key = column.Key,
            Name = column.Name,
        };

    private Option<(int Index, ListSortDirection Direction)> Rank(Key key)
        => Collection.Sorts.Map(static (entry, index) => (entry.Column, Index: index, entry.Direction)).Find(held => held.Column == key).Map(static held => (held.Index, held.Direction));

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
