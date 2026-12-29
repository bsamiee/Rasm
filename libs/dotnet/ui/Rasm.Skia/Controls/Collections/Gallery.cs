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
    private sealed record Columns(int Count, float Width, float Gap, Func<int, float> HeightOf) {
        internal Sizing Track { get; init; } = Sizing.Fill;
        internal bool Captioned { get; init; } = true;

        internal SKSize Covered(TrackSpan span) => new(Extent(Width, span.Columns), span.Rows is 1 ? HeightOf(span.Columns) : Extent(HeightOf(1), span.Rows));

        internal float Extent(float size, int count) => count * size + (count - 1) * Gap;
    }

    private sealed record Band(Seq<(GridCell<OutlineRow<CollectionItem<T>>> Cell, SKSize Size)> Cells, Tracks Tracks, float Height) {
        internal Key Key { get; } = Cells[0].Cell.Item.Key.Under(Slots.Grid);
    }

    private sealed record Contents(CollectionRows<T> Rows, Arrangement.Gallery Layout, SolvedTheme Theme, float Width,
        Factor Aspect, Option<Func<T, TrackSpan>> Span, Option<Func<T, Factor>> Proportion, bool Searched) {
        internal Bands Banded() {
            Columns columns = Layout.Fit.Filter(_ => !Rows.Rows.IsEmpty).Map(fit => {
                int items = Rows.Rows.Count;
                float gap = Spacing;
                float room = Theme.Points(fit.Height);
                float caption = Theme.Points(fit.Caption);
                float aspect = (float)fit.Aspect;
                int cross = Across(1) < Down(1) ? 1 : Crossing(1, items);
                (int tracks, float width) = Seq(1, (items - 1) / Lines(cross) + 1, cross, int.Min(items, cross + 1)).Distinct()
                    .Map(count => (Count: count, Width: float.Max(0f, float.Min(Across(count), Down(count)))))
                    .MaxBy(static grid => grid.Width);
                return new Columns(tracks, width, gap, _ => width / aspect + caption) {
                    Track = new Sizing.Fixed(new StyleLength(width)),
                    Captioned = caption > 0f,
                };

                int Lines(int count) => (items - 1) / count + 1;
                float Across(int count) => Extents.WithoutGaps(Width, gap, count) / count;
                float Down(int count) => (Extents.WithoutGaps(room, gap, Lines(count)) / Lines(count) - caption) * aspect;
                int Crossing(int low, int high) {
                    int middle = low + (high - low + 1) / 2;
                    return low == high ? low : Across(middle) >= Down(middle) ? Crossing(middle, high) : Crossing(low, middle - 1);
                }
            }).IfNone(Filled);
            return new(columns, Rows.Sections.Map(section => (section,
                Proportion.Map(proportion => Justified(section.Rows, proportion, columns, Width)).IfNone(() => Gridded(section.Rows, columns)))).Strict());
        }

        private float Spacing => Theme.Points(Layout.Spacing.IfNone(Gap.Group));

        private Columns Filled() {
            float gap = Spacing;
            float least = Layout.Tile is Sizing.Share { Of: var share } ? (float)share * (Width + gap) - gap
                : Layout.Tile.Based(Theme.Control * (float)Aspect, Width, Theme);
            int count = least > 0f ? int.Clamp(int.CreateSaturating((Width + gap) / (least + gap)), 1, int.Max(1, Rows.Rows.Count)) : 1;
            float width = float.Max(1f, Extents.WithoutGaps(Width, gap, count) / count);
            return new(count, width, gap, Layout.RowHeight.Map<Func<int, float>>(height => span => Theme.Points(height(span)))
                .IfNone(() => _ => float.Max(1f, width / (float)Aspect)));
        }

        private Seq<Band> Gridded(Seq<OutlineRow<CollectionItem<T>>> rows, Columns columns) {
            Tracks tracks = new(toSeq(Enumerable.Repeat(columns.Track, columns.Count)));
            bool leads = Span.IsNone && Layout.FillOdd && columns.Count >= 2 && (int.IsOddInteger(rows.Count) || Searched);
            return (Span.IsNone && !leads
                ? toSeq(rows.AsEnumerable().Chunk(columns.Count)).Map((line, at) => toSeq(line).Map((row, column) => new GridCell<OutlineRow<CollectionItem<T>>>(at, column, row)).Strict())
                : toSeq(GridCell<OutlineRow<CollectionItem<T>>>.Packed([rows], columns.Count,
                    (row, at) => Span.Map(span => span(row.Item.Item)).IfNone(() => leads && at is 0 ? new TrackSpan(2, 1) : TrackSpan.Single))
                    .GroupAdjacent(static cell => cell.Band, static (_, cells) => toSeq(cells).Strict())))
                .Map(cells => {
                    Seq<(GridCell<OutlineRow<CollectionItem<T>>> Cell, SKSize Size)> sized = cells.Map(cell => (Cell: cell, Size: columns.Covered(cell.Span))).Strict();
                    return new Band(sized, tracks, float.Max(columns.Extent(columns.HeightOf(1), cells.Max(static cell => cell.End) - cells[0].Line), sized.Max(static cell => cell.Size.Height)));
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
                return new Band(line.Map((cell, column) => (new GridCell<OutlineRow<CollectionItem<T>>>(at, column, cell.Row), new SKSize(cell.Share * height, height))).Strict(),
                    new Tracks(line.Map<Sizing>(cell => new Sizing.Fixed(new StyleLength(cell.Share * height)))), height);
            }).Strict();
        }
    }

    private sealed class Bands(Columns columns, Seq<(CollectionSection<T> Section, Seq<Band> Bands)> sections) {
        internal Columns Columns { get; } = columns;
        internal Seq<(CollectionSection<T> Section, Seq<Band> Bands)> Sections { get; } = sections;
        internal HashMap<Key, Band> ByKey { get; } = Keyed.Index(sections.Bind(static section => section.Bands).Map(static band => (band.Key, band)));
        internal HashMap<Key, Key> Entries
            => field = field.IsEmpty ? Keyed.Index(Sections.Bind(static section => section.Bands).Bind(static band => band.Cells.Map(placed => (placed.Cell.Item.Key, band.Key)))) : field;
    }

    internal View Build(BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        Bands bands = context.Remembered(new Contents(Rows, Layout, context.Theme, context.Width,
            Collection.Aspect, Collection.Span, Collection.Proportion, !Collection.Asked.Terms.IsEmpty), static contents => contents.Banded());
        Columns columns = bands.Columns;
        bool fixedHeight = Layout.Fit.IsSome || Layout.RowHeight.IsSome || Collection.Proportion.IsSome;
        ElementStyle spacing = ElementStyle.Styled(StyleRole.Flex, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Gap, new StyleLength(columns.Gap))] });
        bool spatial = Collection.Span.IsSome && Collection.Proportion.IsNone && bands.Sections.Count is 1 && !bands.ByKey.IsEmpty;
        Interaction.Choose choose = Collection.Chooser(Rows) with { Entry = key => bands.Entries.Find(key).IfNone(key) };
        AccessibilityProperties speech = Collection.CollectionSpeech(choose, spatial ? AccessibilityRole.Grid : AccessibilityRole.List, PhysicalAxis.Vertical);
        return choose.Drawn(member => new View.Scroll(PhysicalAxis.Vertical, Collection.Lined(
            bands.Sections.Map(static section => (section.Section, section.Bands.Map(static band => band.Key))), culture,
            key => bands.ByKey.Find(key).Map<View>(band => new View.Grid(band.Tracks, band.Cells.Map(placed => member(Carded(placed.Cell, placed.Size), placed.Cell.Item.Key))) {
                Style = spacing,
                Align = UnitPoint.Center,
                Width = Sizing.Fill,
            }),
            key => bands.ByKey.Find(key).Map(static band => band.Height), context.Theme.Control) with {
            Anchor = Selection.Of(Collection.Chosen).Lead.Bind(lead => bands.Entries.Find(lead)),
            Style = spacing,
            Align = UnitPoint.Center,
        }) {
            KeepsEnd = Collection.Follows,
            Behavior = Collection.Transfers(Rows),
            Accessibility = spatial ? speech with {
                Grid = new AccessibilityGrid { RowCount = bands.Sections[0].Bands.Bind(static band => band.Cells).Max(static placed => placed.Cell.End), ColumnCount = columns.Count },
            } : speech,
        }.Grown());

        View Carded(GridCell<OutlineRow<CollectionItem<T>>> cell, SKSize size) {
            View card = new Card<T>(Collection, Rows, cell.Item) {
                BoxSizing = new BoxSizing(Sizing.Fill, fixedHeight ? new Sizing.Fixed(new StyleLength(size.Height)) : Sizing.Content) {
                    Aspect = fixedHeight ? None : Factor.Validated(size.Width / size.Height).ToOption(),
                    Span = cell.Span,
                },
                Footprint = size,
                Policy = Layout.Footprint,
                Named = columns.Captioned,
                Valued = columns.Captioned,
                Offers = columns.Captioned,
            }.Drawn(culture);
            return spatial ? card with {
                Accessibility = card.Accessibility with {
                    Role = AccessibilityRole.GridCell,
                    Grid = new AccessibilityGrid { RowIndex = cell.Line, ColumnIndex = cell.Track, RowSpan = cell.Span.Rows, ColumnSpan = cell.Span.Columns },
                },
            } : card;
        }
    }
}
