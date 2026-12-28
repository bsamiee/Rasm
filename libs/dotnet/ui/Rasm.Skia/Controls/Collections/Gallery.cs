using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Gallery<T>(CollectionView<T> Collection, CollectionRows<T> Rows, Arrangement.Gallery Layout) where T : notnull {
    private sealed record Placed(OutlineRow<CollectionItem<T>> Row, int Line, int Column, TrackSpan Span, int Band) {
        internal int End => Line + Span.Rows;
    }

    private sealed record Columns(int Count, float Width, float Gap, Func<int, float> HeightOf) {
        internal Sizing Track { get; init; } = Sizing.Fill;
        internal bool Fixed { get; init; }
        internal bool Captioned { get; init; } = true;

        internal SKSize Covered(TrackSpan span) => new(Extent(Width, span.Columns), span.Rows is 1 ? HeightOf(span.Columns) : Extent(HeightOf(1), span.Rows));

        internal float Extent(float size, int count) => count * size + (count - 1) * Gap;
    }

    private sealed record Band(Seq<(Placed Cell, SKSize Size)> Cells, Tracks Tracks, float Height, bool Fixed) {
        internal Key Key { get; } = new Key.Named($"{nameof(Slots.Grid)}:{Cells[0].Cell.Row.Key.Identifier}");
    }

    internal View Build(BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        Columns columns = Fitted(context).IfNone(() => Filled(context));
        ElementStyle spacing = ElementStyle.Styled(StyleRole.Flex, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Gap, new StyleLength(columns.Gap))] });
        Seq<(Option<View> Heading, Seq<Band> Bands)> sections = Rows.Sections.Map(section => (
            section.Name.Map(name => CollectionRows<T>.Heading(name, section.Rows[0].Key, section.Rows.Count, culture)),
            Collection.Proportion.Map(proportion => Justified(section.Rows, proportion, columns, context.Width)).IfNone(() => Gridded(section.Rows, columns)))).Strict();
        Seq<Band> bands = sections.Bind(static section => section.Bands).Strict();
        HashMap<Key, Band> byKey = Keyed.Index(bands.Map(static band => (band.Key, band)));
        Lazy<HashMap<Key, Key>> entries = new(() => Keyed.Index(bands.Bind(static band => band.Cells.Map(placed => (placed.Cell.Row.Key, band.Key)))));
        bool spatial = Collection.Span.IsSome && Collection.Proportion.IsNone && sections.Count is 1;
        Interaction.Choose choose = Collection.Chooser(Rows) with { Entry = key => entries.Value.Find(key).IfNone(key) };
        AccessibilityProperties speech = Collection.CollectionSpeech(choose, spatial ? AccessibilityRole.Grid : AccessibilityRole.List, PhysicalAxis.Vertical);
        return choose.Drawn(member => new View.Scroll(PhysicalAxis.Vertical, CollectionRows<T>.Lined(
            sections.Map(static section => (section.Heading, section.Bands.Map(static band => band.Key))), Collection.Addition(culture),
            key => byKey.Find(key).Map<View>(band => new View.Grid(band.Tracks, band.Cells.Map(placed => member(Carded(placed.Cell, placed.Size, band.Fixed, columns.Captioned, spatial, culture), placed.Cell.Row.Key))) {
                Style = spacing,
                Align = UnitPoint.Center,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            }),
            key => byKey.Find(key).Map(static band => band.Height), context.Theme.Control) with {
            Anchor = Selection.Of(Collection.Chosen).Lead.Bind(lead => entries.Value.Find(lead)),
            Style = spacing,
            Align = UnitPoint.Center,
        }) {
            KeepsEnd = Collection.Follows,
            Behavior = Collection.Transfers(Rows),
            Accessibility = spatial ? speech with {
                Grid = new AccessibilityGrid { RowCount = bands.Bind(static band => band.Cells).Max(static placed => placed.Cell.End), ColumnCount = columns.Count },
            } : speech,
        }.Grown());
    }

    // --- [COLUMNS]

    private float Spacing(BuildContext context) => context.Theme.Points(Layout.Spacing.IfNone(Gap.Group));

    private Columns Filled(BuildContext context) {
        float gap = Spacing(context);
        float least = Layout.Tile is Sizing.Share { Of: var share } ? (float)share * (context.Width + gap) - gap
            : Layout.Tile.Based(context.Theme.Control * (float)Collection.Aspect, context.Width, context.Theme);
        int count = least > 0f ? int.Clamp(int.CreateSaturating((context.Width + gap) / (least + gap)), 1, int.Max(1, Rows.Rows.Count)) : 1;
        float width = float.Max(1f, Extents.WithoutGaps(context.Width, gap, count) / count);
        return new(count, width, gap, Layout.RowHeight.Map<Func<int, float>>(height => span => context.Theme.Points(height(span)))
            .IfNone(() => _ => float.Max(1f, width / (float)Collection.Aspect))) { Fixed = Layout.RowHeight.IsSome };
    }

    private Option<Columns> Fitted(BuildContext context)
        => Layout.Fit.Filter(_ => !Rows.Rows.IsEmpty).Bind(fit => {
            int items = Rows.Rows.Count;
            float gap = Spacing(context);
            float room = context.Theme.Points(fit.Height);
            float caption = context.Theme.Points(fit.Caption);
            float aspect = (float)fit.Aspect;
            int cross = Across(1) < Down(1) ? 1 : Crossing(1, items);
            return toSeq(Seq(1, (items - 1) / Lines(cross) + 1, cross, int.Min(items, cross + 1)).Distinct()
                .Map(count => (Count: count, Width: float.Max(0f, float.Min(Across(count), Down(count)))))
                .OrderByDescending(static grid => grid.Width)).Head.Map(grid => new Columns(grid.Count, grid.Width, gap, _ => grid.Width / aspect + caption) {
                    Track = new Sizing.Fixed(new StyleLength(grid.Width)),
                    Fixed = true,
                    Captioned = caption > 0f,
                });

            int Lines(int count) => (items - 1) / count + 1;
            float Across(int count) => Extents.WithoutGaps(context.Width, gap, count) / count;
            float Down(int count) => (Extents.WithoutGaps(room, gap, Lines(count)) / Lines(count) - caption) * aspect;
            int Crossing(int low, int high) {
                int middle = low + (high - low + 1) / 2;
                return low == high ? low : Across(middle) >= Down(middle) ? Crossing(middle, high) : Crossing(low, middle - 1);
            }
        });

    // --- [BANDS]

    private Seq<Band> Gridded(Seq<OutlineRow<CollectionItem<T>>> rows, Columns columns) {
        Tracks tracks = new(toSeq(Enumerable.Repeat(columns.Track, columns.Count)));
        bool leads = Collection.Span.IsNone && Layout.FillOdd && columns.Count >= 2 && (int.IsOddInteger(rows.Count) || !Collection.Asked.Terms.IsEmpty);
        return (Collection.Span.IsNone && !leads
            ? toSeq(rows.AsEnumerable().Chunk(columns.Count)).Map((line, at) => toSeq(line).Map((row, column) => new Placed(row, at, column, new TrackSpan(1, 1), at)).Strict())
            : toSeq(Packed(rows.Map((row, at) => (row, Collection.Span.Map(span => span(row.Item.Item)).IfNone(() => new TrackSpan(leads && at is 0 ? 2 : 1, 1)))), columns.Count)
                .GroupAdjacent(static cell => cell.Band, static (_, cells) => toSeq(cells).Strict())))
            .Map(cells => {
                Seq<(Placed Cell, SKSize Size)> sized = cells.Map(cell => (Cell: cell, Size: columns.Covered(cell.Span))).Strict();
                return new Band(sized, tracks, float.Max(columns.Extent(columns.HeightOf(1), cells.Max(static cell => cell.End) - cells[0].Line), sized.Max(static cell => cell.Size.Height)), columns.Fixed);
            }).Strict();
    }

    private static Seq<Band> Justified(Seq<OutlineRow<CollectionItem<T>>> rows, Func<T, Factor> proportion, Columns columns, float room) {
        float tallest = columns.HeightOf(1);
        (Seq<Seq<(OutlineRow<CollectionItem<T>> Row, float Share)>> full, Seq<(OutlineRow<CollectionItem<T>> Row, float Share)> last, _) = rows.Fold(
            (Full: Seq<Seq<(OutlineRow<CollectionItem<T>> Row, float Share)>>(), Line: Seq<(OutlineRow<CollectionItem<T>> Row, float Share)>(), Reach: 0f), (state, row) => {
                float share = (float)proportion(row.Item.Item);
                float reach = state.Reach + (state.Line.IsEmpty ? 0f : columns.Gap) + share * tallest;
                return reach >= room ? (state.Full.Add(state.Line.Add((row, share))), [], 0f) : (state.Full, state.Line.Add((row, share)), reach);
            });
        return (last.IsEmpty ? full : full.Add(last)).Map((line, at) => {
            float height = float.Max(1f, float.Min(tallest, Extents.WithoutGaps(room, columns.Gap, line.Count) / line.Sum(static cell => cell.Share)));
            return new Band(line.Map((cell, column) => (new Placed(cell.Row, at, column, new TrackSpan(1, 1), at), new SKSize(cell.Share * height, height))).Strict(),
                new Tracks(line.Map<Sizing>(cell => new Sizing.Fixed(new StyleLength(cell.Share * height)))), height, Fixed: true);
        }).Strict();
    }

    private static Seq<Placed> Packed(Seq<(OutlineRow<CollectionItem<T>> Row, TrackSpan Span)> items, int count)
        => items.Fold((Free: HashMap<int, int>(), Line: 0, Column: 0, Band: 0, End: 0, Cells: Seq<Placed>()), (state, entry) => {
            TrackSpan span = new(int.Clamp(entry.Span.Columns, 1, count), int.Max(1, entry.Span.Rows));
            int last = count - span.Columns;
            (int line, int column) = state.Column <= last && Available(state.Column) <= state.Line
                ? (state.Line, state.Column)
                : Enumerable.Range(0, last + 1).Min(start => (int.Max(state.Line + (start < state.Column ? 1 : 0), Available(start)), start));
            Placed cell = new(entry.Row, line, column, span, line >= state.End ? line : state.Band);
            return (state.Free.AddOrUpdateRange(Enumerable.Range(column, span.Columns).Select(track => (track, cell.End))),
                line, column + span.Columns, cell.Band, int.Max(state.End, cell.End), state.Cells.Add(cell));

            int Available(int start) => Enumerable.Range(start, span.Columns).Max(track => state.Free.Find(track).IfNone(0));
        }).Cells;

    // --- [CELLS]

    private View Carded(Placed cell, SKSize size, bool isFixed, bool captioned, bool spatial, CultureInfo culture) {
        View card = new Card<T>(Collection, Rows, cell.Row, Rows.ByKey[cell.Row.Key].Index) {
            BoxSizing = new BoxSizing(Sizing.Fill, isFixed ? new Sizing.Fixed(new StyleLength(size.Height)) : Sizing.Content) {
                Aspect = isFixed ? None : Factor.Validated(size.Width / size.Height).ToOption(),
                Span = cell.Span,
            },
            Footprint = size,
            Policy = Layout.Footprint,
            Named = captioned,
            Valued = captioned,
            Offers = captioned,
        }.Drawn(culture);
        return spatial ? card with {
            Accessibility = card.Accessibility with {
                Role = AccessibilityRole.GridCell,
                Grid = new AccessibilityGrid { RowIndex = cell.Line, ColumnIndex = cell.Column, RowSpan = cell.Span.Rows, ColumnSpan = cell.Span.Columns },
            },
        } : card;
    }
}
