using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;

namespace Rasm.Skia.Tests.Layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LayoutTests(RasterFixture ui) {

    // --- [PANELS]

    private static View.Layers Cell(Key key, float width, float height)
        => new() {
            Key = key,
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
            BoxSizing = new(Fixed(width), Fixed(height)),
        };

    private Mount Mounted(View view, SKSize size, CultureInfo? culture = null) {
        HostAppearance host = ui.Host;
        SolvedTheme theme = culture is null ? ui.Solved : ui.Solved.Theme.Solved(host with { Format = new QuantityFormat(culture) }).ThrowIfFail();
        return ui.Stage(SKRect.Create(size), theme).Show([Panel(view)], NodaTime.Duration.Zero).ThrowIfFail().Next;
    }

    [Fact]
    public void APanelDockedAboveOrBelowLaysAcrossAndOneBesideLaysDown() {
        SKRect bounds = SKRect.Create(1200f, 900f);
        SKRect tall = SKRect.Create(900f, 40f, 300f, 700f);
        SKRect wide = SKRect.Create(40f, 640f, 900f, 260f);
        Stage Docked(UnitPoint edge, SKRect frame) => new(bounds, 2f) { Panel = Some((edge, frame)) };

        Assert.Equal(Some(PhysicalAxis.Horizontal), Docked(UnitPoint.Bottom, tall).PanelAxis);
        Assert.Equal(Some(PhysicalAxis.Horizontal), Docked(UnitPoint.Top, tall).PanelAxis);
        Assert.Equal(Some(PhysicalAxis.Vertical), Docked(UnitPoint.Trailing, wide).PanelAxis);
        Assert.Equal(Some(PhysicalAxis.Vertical), Docked(UnitPoint.Leading, wide).PanelAxis);
        Assert.Equal(Option<PhysicalAxis>.None, new Stage(bounds, 2f).PanelAxis);
    }

    [Fact]
    public void DuplicateSiblingsReportTheAmbiguousAddress() {
        Key repeated = new Key.Named("note");
        View row = Cell(repeated, 40f, 20f);
        PaneContent panel = new(RasterFixture.Pane, new Place.Panel(), Tier.Panel, new View.Flex(PhysicalAxis.Vertical, row, row));
        SKRect bounds = SKRect.Create(320f, 240f);
        Mount empty = ui.Stage(bounds);

        Fault<SkiaReason> failure = Expect.FailedReason(empty.Show([panel], NodaTime.Duration.Zero), SkiaReason.Repeated);

        Assert.Equal<Key>([RasterFixture.Pane, repeated], Assert.IsType<Seq<Key>>(failure.Subject));
    }

    [Fact]
    public void WeightedTracksShareTheirEdgesThroughoutMotion() {
        TrackPartition first = TrackPartition.Weighted([Fraction.MaxValue, Fraction.Half, Fraction.Half]);
        TrackPartition last = TrackPartition.Weighted([Fraction.Half, Fraction.Half, Fraction.MaxValue]);

        Assert.Equal([(0f, 0.5f), (0.5f, 0.75f), (0.75f, 1f)], first.Spans);
        Assert.Equal([(0f, 0.375f), (0.375f, 0.625f), (0.625f, 1f)], first.Toward(last, 0.5f).Map(static tracks => tracks.Spans).IfNone([]));
        Assert.Equal(0.25f, first.Distance(last));
        Assert.True(first.Toward(TrackPartition.Weighted([Fraction.MaxValue]), 0.5f).IsNone);
    }

    [Fact]
    public void EmptyAndWeightlessTracksHaveDefinedExtents() {
        Assert.Empty(TrackPartition.Weighted([]).Spans);
        Assert.Equal([(0f, 0.5f), (0.5f, 1f)], TrackPartition.Weighted([Fraction.MinValue, Fraction.MinValue]).Spans);
        Assert.Equal([(0f, 0f), (0f, 1f)], TrackPartition.Weighted([Fraction.MinValue, Fraction.MaxValue]).Spans);
    }

    [Fact]
    public void AnimatedSlicesShareEveryPixelBoundary()
        => Gen.Int[2, 32].Select(Gen.Int[1, 4096], Gen.Int[0, 1000]).Sample((count, pixels, time) => {
            const float Origin = 0.25f;
            TrackPartition open = TrackPartition.Focused(count, count - 1, Fraction.MaxValue);
            TrackPartition position = TrackPartition.Equal(count).Toward(open, time / 1000f).IfNone(open);
            Seq<(float Start, float End)> spans = position.PixelSpans(Origin, pixels);
            Assert.Equal(count, spans.Count);
            Assert.Equal(0f, spans[0].Start);
            Assert.Equal(1f, spans[^1].End);
            Assert.All(spans, span => Assert.InRange(span.End, span.Start, 1f));
            Assert.All(spans.Zip(spans.Tail), pair => {
                Assert.Equal(pair.First.End, pair.Second.Start);
                float edge = pair.First.End * pixels + Origin;
                if (pair.First.End is > 0f and < 1f) Assert.Equal(float.Round(edge, MidpointRounding.ToEven), edge, 3);
            });
        });

    // --- [FLOW]

    [Fact]
    public void TwoItemsWrapOnlyBelowTheirCombinedWidth()
        => Gen.Int[20, 100].Select(Gen.Int[20, 100], Gen.Int[-1, 1]).Sample((first, second, extra) => {
            Key left = new Key.Ordinal(0);
            Key right = new Key.Ordinal(1);
            View pair = new View.Flex(PhysicalAxis.Horizontal, Cell(left, first, 20f), Cell(right, second, 20f)) { Wraps = true };
            Mount panel = Mounted(pair, new SKSize(first + second + ui.Solved.Points(Gap.Cell) + extra, 100f));

            SKRect a = Framed(panel, left);
            SKRect b = Framed(panel, right);
            Assert.Equal(extra >= 0, a.Top.CompareTo(b.Top) is 0);
            Assert.False(a.IntersectsWith(b));
        }, iter: 32, threads: 1);

    [Theory]
    [InlineData(119f, 1u)]
    [InlineData(120f, 0u)]
    public void TheFirstAlternativeReplacesTheCompactOneAsSoonAsItFits(float width, uint chosen) {
        View fitted = new View.Fitted(Cell(new Key.Ordinal(0), 120f, 20f), Cell(new Key.Ordinal(1), 80f, 20f));
        Mount panel = Mounted(fitted, new SKSize(width, 100f));

        Assert.Equal(new Key.Path([RasterFixture.Pane, new Key.Ordinal(chosen)]), Assert.Single(panel.Spoken[RasterFixture.Pane].Flattened).Key);
    }

    [Fact]
    public void AOneLineWrappedColumnStartsWhereAnUnwrappedColumnStartsInRightToLeftText() {
        Key wrapped = new Key.Ordinal(0);
        Key single = new Key.Ordinal(1);
        static View Column(Key key, bool wraps) => new View.Flex(PhysicalAxis.Vertical, Cell(key, 20f, 20f)) { Wraps = wraps, BoxSizing = new(Sizing.Fill, Sizing.Content) };
        Mount panel = Mounted(new View.Flex(PhysicalAxis.Vertical, Column(wrapped, wraps: true), Column(single, wraps: false)), new SKSize(300f, 100f), CultureInfo.GetCultureInfo("fa-IR"));
        Assert.True(Framed(panel, single).Left > 150f);

        Assert.Equal(Framed(panel, single).Left, Framed(panel, wrapped).Left);
    }

    // --- [GRID]

    [Fact]
    public void AVerticalSpanReservesItsColumnAndTheLastCellFillsTheRest() {
        Key tall = new Key.Ordinal(0);
        Key top = new Key.Ordinal(1);
        Key bottom = new Key.Ordinal(2);
        Key end = new Key.Ordinal(3);
        static View Tile(Key key) => Cell(key, 0f, 30f) with { BoxSizing = new(Sizing.Fill, Fixed(30f)) };
        View grid = new View.Grid(new Tracks(Fixed(100f), Fixed(100f), Fixed(100f)), [
            [Tile(tall) with { BoxSizing = new(Sizing.Fill, Fixed(60f)) { Span = new CellSpan(1, 2) } }, Tile(top)],
            [Tile(bottom), Tile(end)],
        ]);
        Mount panel = Mounted(grid, new SKSize(300f, 120f));
        SKRect side = Framed(panel, tall);
        SKRect above = Framed(panel, top);
        SKRect below = Framed(panel, bottom);

        Assert.Equal(side.Right, below.Left);
        Assert.Equal(side.Bottom, below.Bottom);
        Assert.Equal(below.Left, above.Left);
        Assert.Equal(Framed(panel, end).Right, above.Right);
        Assert.Equal(2f * side.Width, above.Width);
    }

    [Fact]
    public void RowsReadRightToLeftWhileThePlotKeepsItsPhysicalDirection() {
        Key shortCell = new Key.Ordinal(0);
        Key longCell = new Key.Ordinal(1);
        View row = new View.Flex(PhysicalAxis.Horizontal, Cell(shortCell, 20f, 25f), Cell(longCell, 50f, 25f));
        View plot = new View.Plotted(PlotPlane.Cartesian.Unit, new Pinned(new Vector2(0.5f), row) { Span = new Vector2(1f, 0f) });
        SKSize room = new(180f, 120f);
        CultureInfo persian = CultureInfo.GetCultureInfo("fa-IR");
        Mount text = Mounted(new View.Grid(new Tracks(Fixed(20f), Fixed(50f)), [[Cell(shortCell, 20f, 25f), Cell(longCell, 50f, 25f)]]), room, persian);
        Mount data = Mounted(plot, room, persian);

        Assert.True(Framed(text, shortCell).Left >= Framed(text, longCell).Right);
        Assert.True(Framed(data, shortCell).Right <= Framed(data, longCell).Left);
    }

    [Fact]
    public void ASharedColumnUsesTheWidestLabelAcrossBothGrids() {
        Key shared = new Key.Named("label");
        Key upper = new Key.Ordinal(0);
        Key lower = new Key.Ordinal(1);
        View Grid(Key key, float width)
            => new View.Grid(new Tracks(Sizing.Content, Sizing.Fill) { Shared = shared }, [[
                new View.Layers { BoxSizing = new(Fixed(width), Fixed(20f)) },
                Cell(key, 20f, 20f) with { BoxSizing = new(Sizing.Fill, Fixed(20f)) },
            ]]);

        Mount panel = Mounted(new View.Flex(PhysicalAxis.Vertical, Grid(upper, 30f), Grid(lower, 150f)), new SKSize(300f, 120f));

        Assert.True(Framed(panel, upper).Left >= 150f);
        Assert.Equal(Framed(panel, upper).Left, Framed(panel, lower).Left);
    }

    // --- [SCROLLING]

    [Fact]
    public void ScrollingReplacesDistantRowsWithTheVisibleWindowAndItsNeighbours() {
        Seq<Key> keys = toSeq(Range(0, 100)).Map(static index => (Key)new Key.Ordinal((uint)index)).Strict();
        View.List list = new(PhysicalAxis.Vertical, keys, static key => Cell(key, 80f, 20f)) { Extent = new Metric.Points(20f) };
        Mount start = Mounted(new View.Scroll(PhysicalAxis.Vertical, list), new SKSize(200f, 100f));
        InputEvent.Scroll wheel = new(EditPhase.Step, new SKPoint(40f, 40f), new Vector2(0f, -600f)) { Precise = true };
        Mount moved = start.Receive(RasterFixture.Pane, wheel, NodaTime.Duration.FromMilliseconds(10)).Next;
        Seq<AccessibilityNode> rows = moved.Spoken[RasterFixture.Pane].Flattened.Filter(static node => node.Role == AccessRole.Group);

        Key distant = new Key.Path([RasterFixture.Pane, new Key.Position(0), keys[0]]);
        Assert.DoesNotContain(rows, node => distant.Equals(node.Key));
        Assert.Contains(rows, static node => node.Frame.Top <= 50f && node.Frame.Bottom >= 50f);
        Assert.Contains(rows, static node => node.Frame.Bottom <= 0f);
        Assert.Contains(rows, static node => node.Frame.Top >= 100f);
        Assert.True(rows.Count < keys.Count / 2);
    }

    [Fact]
    public void ARightToLeftRowRealizesTheItemsDrawnUnderItsViewport() {
        Seq<Key> keys = toSeq(Range(0, 100)).Map(static index => (Key)new Key.Ordinal((uint)index)).Strict();
        View.List list = new(PhysicalAxis.Horizontal, keys, static key => Cell(key, 20f, 20f)) { Extent = new Metric.Points(20f) };
        Mount panel = Mounted(new View.Scroll(PhysicalAxis.Horizontal, list), new SKSize(100f, 60f), CultureInfo.GetCultureInfo("fa-IR"));
        Seq<AccessibilityNode> cells = panel.Spoken[RasterFixture.Pane].Flattened.Filter(static node => node.Role == AccessRole.Group);

        Assert.Contains(cells, static node => node.Frame.Left <= 50f && node.Frame.Right >= 50f);
        Assert.True(cells.Count < keys.Count / 2);
    }

    [Fact]
    public void AZeroPitchRetainsAllOverlappingRows() {
        Seq<Key> items = [new Key.Ordinal(0), new Key.Ordinal(1), new Key.Ordinal(2)];
        View.List list = new(PhysicalAxis.Vertical, items, static key => Cell(key, 100f, 0f)) { Extent = new Metric.Points(0f) };
        Mount panel = Mounted(list, new SKSize(200f, 100f));

        Assert.Equal<Key>(items.Map(static key => key.Under(RasterFixture.Pane)), panel.Spoken[RasterFixture.Pane].Flattened.Map(static node => node.Key));
    }

    [Fact]
    public void TheNextStickyHeaderPushesThePreviousHeaderOutOfTheViewport() {
        Key first = new Key.Named("first");
        Key next = new Key.Named("next");
        static View Header(Key key) => Cell(key, 120f, 20f) with { BoxSizing = new(Sizing.Fill, Fixed(20f)) { Sticks = PhysicalAxis.Vertical } };
        View body = new View.Layers { BoxSizing = new(Sizing.Fill, Fixed(80f)) };
        View scroll = new View.Scroll(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Vertical, Header(first), body, Header(next), body));
        Mount panel = Mounted(scroll, new SKSize(200f, 100f));
        float distance = Framed(panel, next).Top - 10f;
        InputEvent.Scroll wheel = new(EditPhase.Step, new SKPoint(40f, 40f), new Vector2(0f, -distance)) { Precise = true };

        Mount moved = panel.Receive(RasterFixture.Pane, wheel, NodaTime.Duration.FromMilliseconds(10)).Next;

        Assert.Equal(10f, Framed(moved, next).Top, 1e-3f);
        Assert.Equal(Framed(moved, next).Top, Framed(moved, first).Bottom, 1e-3f);
    }

    // --- [TRACKS]

    private static Limits Within(float least, float most) => new(Some<Metric>(new Metric.Points(least)), Some<Metric>(new Metric.Points(most)));

    [Fact]
    public void AnInvertedMaximumCannotShrinkATrackBelowItsMinimum()
        => Gen.Int[1, 200].Sample(least => {
            Sizing track = Sizing.Content with { Limits = Within(least, least - 1) };
            Assert.Equal(least, Assert.Single(Sizing.Shared([track], [least * 2f], least * 3f, ui.Solved)));
            Assert.Equal(least, Assert.Single(Sizing.Shared([(least, least - 1f, 1f)], least * 3f)));
        });

    [Theory]
    [InlineData(170f, 80f, 30f)]
    [InlineData(120f, 50f, 10f)]
    [InlineData(35f, 20f, 10f)]
    public void ADeficitShrinksGrowTracksBeforeFitTracksAndStopsAtTheirMinima(float width, float fit, float grow) {
        SolvedTheme theme = ui.Solved;
        Seq<Sizing> sizes = [
            Fixed(60f),
            Sizing.Content with { Limits = Within(20f, 100f) },
            Sizing.Fill with { Limits = Within(10f, 200f) },
        ];
        Seq<float> content = [60f, 80f, 80f];

        Expect.Close([60f, fit, grow], Sizing.Shared(sizes, content, width, theme).ToArray(), 1e-3f);
    }

    [Fact]
    public void SurplusIsDistributedInWeightRatioAfterTheFirstTrackHitsItsCap()
        => Gen.Int[15, 70].Select(Gen.Int[1, 14]).Sample((units, cap) => {
            Seq<Sizing> sizes = [
                Sizing.Fill with { Limits = Within(0f, cap) },
                Sizing.Fill,
                new Sizing.Grow(Factor.Validated(2f).ThrowIfFail()),
            ];
            float room = cap + 3f * units;
            Seq<float> allocated = Sizing.Shared(sizes, [0f, 0f, 0f], room, ui.Solved);

            Expect.Close([cap, units, 2f * units], allocated.ToArray(), 1e-4f);
            Seq<float> weighted = Sizing.Shared([(0f, cap, 1f), (0f, float.PositiveInfinity, 1f), (0f, float.PositiveInfinity, 2f)], room);
            Expect.Close([cap, units, 2f * units], weighted.ToArray(), 1e-4f);
        }, threads: 1);

    [Fact]
    public void AnUnboundedShareUsesContentWidthWithoutLosingItsNeighbours() {
        SolvedTheme theme = ui.Solved;
        Seq<Sizing> sizes = [Fixed(40f), Sizing.Content, new Sizing.Share(Fraction.Half)];
        Seq<float> result = Sizing.Shared(sizes, [0f, 25f, 30f], float.PositiveInfinity, theme);
        Assert.Equal([40f, 25f, 30f], result);
    }

    // --- [REGIONS]

    [Fact]
    public void AMenuFlipsAboveAnAnchorAtTheBottomOfTheStage() {
        Key anchor = new Key.Named("anchor");
        SKPoint point = new(100f, 90f);
        Stage stage = new(SKRect.Create(200f, 100f), 1f) { Targets = [(anchor, point)] };
        PaneContent menu = new(RasterFixture.Pane, new Place.Beside(Some(anchor)), Tier.Menu, new View.Layers()) { Width = Fixed(80f), Height = Fixed(40f) };

        Mount open = ui.Over(stage).Show([menu], NodaTime.Duration.Zero).ThrowIfFail().Next;
        MountedPane placed = Assert.Single(open.Advance(NodaTime.Duration.FromSeconds(5)).Next.Panes);

        Assert.True(placed.Frame.Bottom < point.Y);
        Assert.Equal(PanePlane.Framed, placed.Plane);
    }

    [Fact]
    public void APaneSkipsAnOccupiedRegionWithoutLosingTheOtherCopy() {
        Key blocked = new Key.Ordinal(0);
        Key free = new Key.Ordinal(1);
        SKRect occupied = SKRect.Create(200f, 160f);
        SKRect available = SKRect.Create(220f, 30f, 200f, 160f);
        Stage stage = new(SKRect.Create(450f, 300f), 1f) {
            Regions = [new StageRegion(blocked, occupied) { Occupied = [occupied] }, new StageRegion(free, available)],
        };
        PaneContent pane = new(RasterFixture.Pane, new Place.Floating(UnitPoint.Center) { Region = Region.Each }, Tier.Panel, new View.Layers()) {
            Width = Fixed(80f), Height = Fixed(40f),
        };

        Mount open = ui.Over(stage).Show([pane], NodaTime.Duration.Zero).ThrowIfFail().Next;
        MountedPane placed = Assert.Single(open.Advance(NodaTime.Duration.FromSeconds(5)).Next.Panes);

        Assert.Equal(Some(free), placed.Region);
        Assert.Equal(new SKPoint(available.MidX, available.MidY), new SKPoint(placed.Frame.MidX, placed.Frame.MidY));
    }
}
