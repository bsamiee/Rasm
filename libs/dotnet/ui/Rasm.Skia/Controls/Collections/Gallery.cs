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
    private sealed record Placed(OutlineRow<CollectionItem<T>> Row, int Line, int Column, CellSpan Span, int Band) {
        internal int End => Line + Span.Rows;
    }

    private sealed record Columns(int Count, float Width, float Gap, Func<int, float> HeightOf) {
        internal Sizing Track { get; init; } = Sizing.Fill;
        internal bool Fixed { get; init; }
        internal bool Captioned { get; init; } = true;

        internal SKSize Covered(CellSpan span) => new(Extent(Width, span.Columns), span.Rows is 1 ? HeightOf(span.Columns) : Extent(HeightOf(1), span.Rows));

        internal float Reach(Seq<Placed> band)
            => float.Max(Extent(HeightOf(1), band.Max(static cell => cell.End) - band[0].Line), band.Max(cell => Covered(cell.Span).Height));

        private float Extent(float size, int count) => count * size + (count - 1) * Gap;
    }

    internal View Drawn(Context context) {
        Columns columns = Fitted(context).IfNone(() => Filled(context));
        Tracks tracks = new(toSeq(Enumerable.Repeat(columns.Track, columns.Count)));
        ElementStyle spacing = ElementStyle.Styled(StyleRole.Flex, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Gap, new StyleLength(columns.Gap))] });
        Seq<(Option<string> Name, Key First, Seq<Seq<Placed>> Bands)> sections = Rows.Sections.Map(section =>
            (section.Name, section.Rows[0].Key, Banded(section.Rows, columns.Count))).Strict();
        HashMap<Key, Seq<Placed>> bands = Keyed.Index(sections.Bind(static section => section.Bands).Map(static band => (KeyOf(band), band)));
        Lazy<HashMap<Key, Key>> entries = new(() => Keyed.Index(sections.Bind(static section => section.Bands).Bind(static band => band.Map(cell => (cell.Row.Key, KeyOf(band))))));
        bool spatial = Collection.Span.IsSome && sections.Count is 1;
        Interaction.Choose choose = Collection.Chooser(Rows) with { Entry = key => entries.Value.Find(key).IfNone(key) };
        Accessible speech = Collection.CollectionSpeech(choose, spatial ? AccessRole.Grid : AccessRole.List, PhysicalAxis.Vertical);
        return choose.Drawn(member => new View.Scroll(PhysicalAxis.Vertical, CollectionRows<T>.Lined(
            sections.Map(static section => (section.Name, section.First, section.Bands.Map(KeyOf))), Collection.Addition(context.Format.Culture),
            key => bands.Find(key).Map<View>(band => new View.Grid(tracks, band.Map(cell => member(Carded(cell, columns, spatial, context), cell.Row.Key))) {
                Style = spacing,
                Align = UnitPoint.Center,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            }),
            key => bands.Find(key).Map(band => columns.Reach(band)), context.Theme.Control) with {
            Anchor = Selection.Of(Collection.Chosen).Lead.Bind(lead => entries.Value.Find(lead)),
            Style = spacing,
            Align = UnitPoint.Center,
        }) {
            KeepsEnd = Collection.Follows,
            Behavior = Collection.Transfers(choose),
            Spoken = spatial ? speech with {
                Grid = new AccessGrid { RowCount = sections[0].Bands.Flatten().Max(static cell => cell.End), ColumnCount = columns.Count },
            } : speech,
        }.Grown());

        static Key KeyOf(Seq<Placed> band) => new Key.Named($"{nameof(Slots.Grid)}:{band[0].Row.Key.Identifier}");
    }

    // --- [COLUMNS]

    private float Spacing(Context context) => context.Theme.Points(Layout.Spacing.IfNone(Gap.Group));

    private Columns Filled(Context context) {
        float gap = Spacing(context);
        float least = Layout.Tile is Sizing.Share { Of: var share } ? (float)share * (context.Width + gap) - gap
            : Layout.Tile.Based(context.Theme.Control * (float)Collection.Aspect, context.Width, context.Theme);
        int count = least > 0f ? int.Clamp(int.CreateSaturating((context.Width + gap) / (least + gap)), 1, int.Max(1, Rows.Rows.Count)) : 1;
        float width = float.Max(1f, Extents.WithoutGaps(context.Width, gap, count) / count);
        return new(count, width, gap, Layout.RowHeight.Map<Func<int, float>>(height => span => context.Theme.Points(height(span)))
            .IfNone(() => _ => float.Max(1f, width / (float)Collection.Aspect))) { Fixed = Layout.RowHeight.IsSome };
    }

    private Option<Columns> Fitted(Context context)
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

    // --- [CELLS]

    private Seq<Seq<Placed>> Banded(Seq<OutlineRow<CollectionItem<T>>> rows, int count) {
        bool leads = Collection.Span.IsNone && Layout.FillOdd && count >= 2 && (int.IsOddInteger(rows.Count) || !Collection.Asked.Terms.IsEmpty);
        return Collection.Span.IsNone && !leads
            ? toSeq(rows.AsEnumerable().Chunk(count)).Map((line, at) => toSeq(line).Map((row, column) => new Placed(row, at, column, new CellSpan(1, 1), at)).Strict()).Strict()
            : toSeq(Packed(rows.Map((row, at) => (row, Collection.Span.Map(span => span(row.Item.Item)).IfNone(() => new CellSpan(leads && at is 0 ? 2 : 1, 1)))), count)
                .GroupAdjacent(static cell => cell.Band, static (_, band) => toSeq(band).Strict())).Strict();
    }

    private static Seq<Placed> Packed(Seq<(OutlineRow<CollectionItem<T>> Row, CellSpan Span)> items, int count)
        => items.Fold((Free: HashMap<int, int>(), Line: 0, Column: 0, Band: 0, End: 0, Cells: Seq<Placed>()), (state, entry) => {
            CellSpan span = new(int.Clamp(entry.Span.Columns, 1, count), int.Max(1, entry.Span.Rows));
            int last = count - span.Columns;
            (int line, int column) = state.Column <= last && Available(state.Column) <= state.Line
                ? (state.Line, state.Column)
                : Enumerable.Range(0, last + 1).Min(start => (int.Max(state.Line + (start < state.Column ? 1 : 0), Available(start)), start));
            Placed cell = new(entry.Row, line, column, span, line >= state.End ? line : state.Band);
            return (state.Free.AddOrUpdateRange(Enumerable.Range(column, span.Columns).Select(track => (track, cell.End))),
                line, column + span.Columns, cell.Band, int.Max(state.End, cell.End), state.Cells.Add(cell));

            int Available(int start) => Enumerable.Range(start, span.Columns).Max(track => state.Free.Find(track).IfNone(0));
        }).Cells;

    private View Carded(Placed cell, Columns columns, bool spatial, Context context) {
        SKSize footprint = columns.Covered(cell.Span);
        View card = new Card<T>(Collection, Rows, cell.Row, Rows.ByKey[cell.Row.Key].Index) {
            BoxSizing = new BoxSizing(Sizing.Fill, columns.Fixed ? new Sizing.Fixed(new StyleLength(footprint.Height)) : Sizing.Content) {
                Aspect = columns.Fixed ? None : Factor.Validated(footprint.Width / footprint.Height).ToOption(),
                Span = cell.Span,
            },
            Footprint = footprint,
            Policy = Layout.Footprint,
            Named = columns.Captioned,
            Valued = columns.Captioned,
            Offers = columns.Captioned,
        }.Drawn(context.Format.Culture);
        return spatial ? card with {
            Spoken = card.Spoken with {
                Role = AccessRole.GridCell,
                Grid = new AccessGrid { RowIndex = cell.Line, ColumnIndex = cell.Column, RowSpan = cell.Span.Rows, ColumnSpan = cell.Span.Columns },
            },
        } : card;
    }
}
