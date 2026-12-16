using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;
using Xunit;
using Xunit.Sdk;

namespace Rasm.UI.Tests.Layout;

public sealed class LayoutsTests(UiLayoutFixture ui) : IClassFixture<UiLayoutFixture> {

    private static Key Pane => UiLayoutFixture.Pane;

    private static Sizing.Fixed Fixed(float points) => new(new Metric.Points(points));

    private (LayoutPass Pass, LayoutNode Layout, Placements Places) Laid(View view, SKSize size, HashMap<Seq<Key>, float> offsets = default, CultureInfo? culture = null) {
        SolvedTheme theme = ui.Theme;
        LayoutPass pass = new([], [], ui.Shaping, culture is null ? theme.Host.Format : new QuantityFormat(culture), Tier.Panel, size.Width);
        LayoutNode layout = Layouts.Arrange(pass, Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel), Pane, view, size);
        HashMap<Seq<Key>, LayoutNode> index = HashMap<Seq<Key>, LayoutNode>().AddOrUpdateRange(layout.Preorder.Map(static held => (held.Path, held)));
        return (pass, layout, new Placements(index, offsets, SKRect.Create(size)));
    }

    private static T Require<T>(Option<T> value, string label) => value.IfNone(() => throw FailException.ForFailure($"expected {label}"));

    private static Limits Within(float least, float most) => new(Some<Metric>(new Metric.Points(least)), Some<Metric>(new Metric.Points(most)));

    [Theory]
    [InlineData(99f, false)]
    [InlineData(100f, true)]
    public void TwoFixedItemsWrapOnlyBelowTheirCombinedWidth(float width, bool sameRow) {
        Key first = new Key.Ordinal(0u);
        Key second = new Key.Ordinal(1u);
        View wrapped = new View.Flex(PhysicalAxis.Horizontal, [
            new View.Layers { Key = first, BoxSizing = new(Fixed(45f), Fixed(20f)) },
            new View.Layers { Key = second, BoxSizing = new(Fixed(55f), Fixed(20f)) },
        ]) { Wraps = true };
        Placements scene = Laid(wrapped, new SKSize(width + ui.Theme.Points(Gap.Cell), 100f)).Places;

        SKRect a = Require(scene.Frame([Pane, first]), nameof(first));
        SKRect b = Require(scene.Frame([Pane, second]), nameof(second));
        Assert.Equal(sameRow, a.Top == b.Top);
        Assert.False(a.IntersectsWith(b));
    }

    [Theory]
    [InlineData(119f, 1u)]
    [InlineData(120f, 0u)]
    public void ALayoutUsesItsFirstAlternativeAsSoonAsItFits(float width, uint chosen) {
        Key full = new Key.Ordinal(0u);
        Key compact = new Key.Ordinal(1u);
        View fitted = new View.Fitted(
            new View.Layers { Key = full, BoxSizing = new(Fixed(120f), Fixed(20f)) },
            new View.Layers { Key = compact, BoxSizing = new(Fixed(80f), Fixed(20f)) });
        Placements scene = Laid(fitted, new SKSize(width, 100f)).Places;

        Assert.True(scene.Frame([Pane, new Key.Ordinal(chosen)]).IsSome);
        Assert.True(scene.Frame([Pane, new Key.Ordinal(1u - chosen)]).IsNone);
    }

    [Fact]
    public void UniqueRejectsDuplicateSiblingKeysWithRepeatedFault() {
        View duplicate = new View.Flex(PhysicalAxis.Vertical, [
            new View.Layers { Key = new Key.Named("dup"), BoxSizing = new(Fixed(20f), Fixed(20f)) },
            new View.Layers { Key = new Key.Named("dup"), BoxSizing = new(Fixed(20f), Fixed(20f)) },
        ]);
        Expect.FailedReason(Layouts.Unique(Laid(duplicate, new SKSize(320f, 240f)).Layout, []), UIReason.Repeated);
    }

    [Fact]
    public void GridPlacesCellSpansWithoutCollisionAndAutoStretchesTrailingCell() {
        Tracks columns = new([Fixed(100f), Fixed(100f), Fixed(100f)]);
        View grid = new View.Grid(columns, [
            [
                new View.Layers { Key = new Key.Named("tall"), BoxSizing = new(Sizing.Fill, Fixed(60f)) { Span = new CellSpan(Columns: 1, Rows: 2) } },
                new View.Layers { Key = new Key.Named("r0c1"), BoxSizing = new(Sizing.Fill, Fixed(30f)) },
            ],
            [
                new View.Layers { Key = new Key.Named("r1c1"), BoxSizing = new(Sizing.Fill, Fixed(30f)) },
                new View.Layers { Key = new Key.Named("r1c2"), BoxSizing = new(Sizing.Fill, Fixed(30f)) },
            ],
        ]);
        Placements scene = Laid(grid, new SKSize(300f, 120f)).Places;

        SKRect tall = Require(scene.Frame([Pane, new Key.Named("tall")]), "tall frame");
        SKRect r0c1 = Require(scene.Frame([Pane, new Key.Named("r0c1")]), "r0c1 frame");
        SKRect r1c1 = Require(scene.Frame([Pane, new Key.Named("r1c1")]), "r1c1 frame");
        SKRect r1c2 = Require(scene.Frame([Pane, new Key.Named("r1c2")]), "r1c2 frame");

        Assert.Equal(0f, tall.Left, precision: 3);
        Assert.Equal(60f, tall.Height, precision: 3);
        Assert.Equal(100f, r0c1.Left, precision: 3);
        Assert.Equal(200f, r0c1.Width, precision: 3);
        Assert.Equal(100f, r1c1.Left, precision: 3);
        Assert.Equal(200f, r1c2.Left, precision: 3);
        Assert.False(SKRect.Intersect(tall, r1c1) is { Width: > 0f, Height: > 0f });
    }

    [Fact]
    public void AScrolledListBuildsOnlyTheVisibleWindowAndItsOverscan() {
        Seq<Key> items = toSeq(Range(0, 100)).Map(static i => (Key)new Key.Ordinal((uint)i)).Strict();
        View.List list = new(PhysicalAxis.Vertical, items, static key => new View.Layers { Key = key, BoxSizing = new(Sizing.Content, Fixed(20f)) }) {
            Key = new Key.Named("list"),
            Extent = Some<Metric>(new Metric.Points(20f)),
            Across = new Tracks(Fixed(50f)) { AutoFill = true },
        };
        View scroller = new View.Scroll(PhysicalAxis.Vertical, list) { Key = new Key.Named("scroll") };
        (LayoutPass pass, _, Placements scene) = Laid(scroller, new SKSize(200f, 100f));
        Seq<Key> listPath = [Pane, list.Key.IfNone(() => throw FailException.ForFailure(nameof(list.Key)))];
        LayoutNode listNode = scene.Index[listPath];
        SKRect viewport = SKRect.Create(0f, 200f, 200f, 100f);
        LayoutPass scrolled = pass with { Shown = HashMap((listPath, viewport)) };

        Seq<Key> visible = Layouts.Visible(scrolled, listNode, list).Map(static row => row.Key);
        Assert.DoesNotContain(items[0], visible);
        Assert.Contains(items[40], visible);
        Assert.Contains(items[56], visible);
        Assert.DoesNotContain(items[99], visible);
    }

    [Fact]
    public void AZeroExtentListDoesNotLoseAnyOverlappingRows() {
        Seq<Key> items = [new Key.Ordinal(0), new Key.Ordinal(1), new Key.Ordinal(2)];
        View.List list = new(PhysicalAxis.Vertical, items, static key => new View.Layers { Key = key }) {
            Key = new Key.Named("zero-list"),
            Extent = Some<Metric>(new Metric.Points(0f)),
            Across = new Tracks(Fixed(100f)),
        };

        (LayoutPass pass, LayoutNode layout, _) = Laid(list, new SKSize(200f, 0f));
        Seq<(Key Key, int Index)> visible = Layouts.Visible(pass, layout, list);
        Assert.Equal<Key>(items, visible.Map(static row => row.Key));
    }

    [Fact]
    public void TheNextStickyHeaderPushesThePreviousHeaderOutOfTheViewport() {
        View sticky = new View.Layers { Key = new Key.Named("header"), BoxSizing = new(Sizing.Fill, Fixed(20f)) { Sticks = PhysicalAxis.Vertical } };
        Key next = new Key.Ordinal(1u);
        View body = new View.Layers { BoxSizing = new(Sizing.Fill, Fixed(80f)) };
        View nextSticky = sticky with { Key = next };
        View scroll = new View.Scroll(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Vertical, [sticky, body, nextSticky, body]));
        float stepGaps = 2f * ui.Theme.Points(Gap.Cell);
        Placements scrolled = Laid(scroll, new SKSize(200f, 100f), HashMap((Seq(Pane), 90f + stepGaps))).Places;

        SKRect header = Require(scrolled.Frame(Assert.Single(scrolled.Index.Keys, path => path.Last == sticky.Key)), nameof(sticky));
        SKRect following = Require(scrolled.Frame(Assert.Single(scrolled.Index.Keys, path => path.Last == Some(next))), nameof(next));
        Assert.Equal(10f, following.Top, 1e-3f);
        Assert.Equal(following.Top, header.Bottom, 1e-3f);
    }

    [Theory]
    [InlineData(10f, 5f, 100f, 10f)]
    [InlineData(10f, 5f, 1f, 10f)]
    [InlineData(10f, 20f, 9f, 10f)]
    [InlineData(10f, 20f, 21f, 20f)]
    public void AnInvertedMaximumActsAsTheMinimumWhenClamping(float least, float most, float offered, float expected)
        => Assert.Equal(expected, Within(least, most).Clamped(offered, ui.Theme));

    [Theory]
    [InlineData(170f, 80f, 30f)]
    [InlineData(120f, 50f, 10f)]
    [InlineData(35f, 20f, 10f)]
    public void ADeficitShrinksGrowTracksBeforeFitTracksAndStopsAtTheirMinima(float width, float fit, float grow) {
        SolvedTheme theme = ui.Theme;
        Seq<Sizing> sizes = [
            new Sizing.Fixed(new Metric.Points(60f)),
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
            Seq<float> allocated = Sizing.Shared(sizes, [0f, 0f, 0f], room, ui.Theme);

            Expect.Close([cap, units, 2f * units], allocated.ToArray(), 1e-4f);
        }, threads: 1);

    [Fact]
    public void SizingSharedReturnsBasisOnInfiniteSpace() {
        SolvedTheme theme = ui.Theme;
        Seq<Sizing> sizes = [new Sizing.Fixed(new Metric.Points(40f)), Sizing.Content, new Sizing.Share(Fraction.Half)];
        Seq<float> result = Sizing.Shared(sizes, [40f, 25f, 30f], float.PositiveInfinity, theme);
        Assert.Equal([40f, 25f, 30f], result);
    }

    [Fact]
    public void PaneLayoutFlipsBesideSourceWhenRoomLacksAndRaisesPaneLeavingDockedPanelToWindow() {
        SolvedTheme theme = ui.Theme;
        SKRect anchor = SKRect.Create(60f, 75f, 80f, 20f);
        Key flipping = new Key.Named("flip-layer");
        Key fixedSide = new Key.Named("noflip-layer");
        PaneAsk ask = new(flipping, new Place.Beside(Some<Key>(new Key.Named("anchor"))), Tier.Menu, Sizing.Content, static _ => new SKSize(80f, 40f)) {
            Source = anchor,
            Side = UnitPoint.Bottom,
            Flips = true,
        };
        Stage window = new(SKRect.Create(200f, 100f), 1f);
        Stage docked = new(SKRect.Create(200f, 300f), 1f) { Panel = Some((UnitPoint.Start, SKRect.Create(200f, 100f))) };

        PaneFrame flipped = Framed(PaneLayout.Of(window, theme, CultureInfo.InvariantCulture, [ask]).Frames, flipping);
        PaneFrame unflipped = Framed(PaneLayout.Of(docked, theme, CultureInfo.InvariantCulture, [ask with { Pane = fixedSide, Flips = false }]).Frames, fixedSide);

        Assert.True(flipped.Frame.Bottom <= anchor.Top + 0.01f);
        Assert.True(unflipped.Frame.Top >= anchor.Bottom - 0.01f);
        Assert.Equal(PanePlane.Window, unflipped.Plane);
    }

    private static PaneFrame Framed(Seq<PaneFrame> frames, Key pane)
        => frames.Find(frame => frame.Pane == pane).IfNone(() => throw FailException.ForFailure($"expected {pane} frame"));

    [Fact]
    public void ARightToLeftGridMirrorsTheSameCellsWithoutChangingTheirSizes() {
        Key narrow = new Key.Ordinal(0u);
        Key broad = new Key.Ordinal(1u);
        View grid = new View.Grid(new Tracks(Fixed(40f), Fixed(90f)), [[
            new View.Layers { Key = narrow, BoxSizing = new(Sizing.Fill, Fixed(25f)) },
            new View.Layers { Key = broad, BoxSizing = new(Sizing.Fill, Fixed(25f)) },
        ]]);
        SKSize room = new(130f, 25f);
        Placements ltr = Laid(grid, room).Places;
        Placements rtl = Laid(grid, room, culture: CultureInfo.GetCultureInfo("fa-IR")).Places;

        Assert.All(new Key[] { narrow, broad }, key => {
            SKRect forward = Require(ltr.Frame([Pane, key]), nameof(ltr));
            SKRect reversed = Require(rtl.Frame([Pane, key]), nameof(rtl));
            Assert.Equal(new SKRect(room.Width - forward.Right, forward.Top, room.Width - forward.Left, forward.Bottom), reversed);
        });
    }

    [Fact]
    public void APlotRetainsItsPhysicalOrientationInARightToLeftInterface() {
        Key left = new Key.Ordinal(0u);
        Key content = new Key.Named(nameof(content));
        View row = new View.Flex(PhysicalAxis.Horizontal, [
            new View.Layers { Key = left, BoxSizing = new(Fixed(20f), Fixed(25f)) },
            new View.Layers { Key = new Key.Ordinal(1u), BoxSizing = new(Fixed(50f), Fixed(25f)) },
        ]) { Key = content };
        View plot = new View.Plotted(PlotPlane.Cartesian.Unit, new Pinned(new Vector2(0.5f), row) { Span = new Vector2(1f, 0f) });
        SKSize room = new(180f, 120f);
        Seq<Key> path = [Pane, content, left];

        SKRect ltr = Require(Laid(plot, room).Places.Frame(path), nameof(ltr));
        SKRect rtl = Require(Laid(plot, room, culture: CultureInfo.GetCultureInfo("fa-IR")).Places.Frame(path), nameof(rtl));

        Assert.Equal(ltr, rtl);
    }

    [Fact]
    public void ASharedColumnUsesTheWidestLabelAcrossBothGrids() {
        Key shared = new Key.Named(nameof(shared));
        Key upper = new Key.Ordinal(0u);
        Key lower = new Key.Ordinal(1u);
        Key field = new Key.Named(nameof(field));
        View Grid(Key key, float labelWidth)
            => new View.Grid(new Tracks(Sizing.Content, Sizing.Fill) { Shared = shared }, [[
                new View.Layers { BoxSizing = new(Fixed(labelWidth), Fixed(20f)) },
                new View.Layers { Key = field, BoxSizing = new(Sizing.Fill, Fixed(20f)) },
            ]]) { Key = key };

        Placements placed = Laid(new View.Flex(PhysicalAxis.Vertical, [Grid(upper, 30f), Grid(lower, 150f)]), new SKSize(300f, 120f)).Places;
        SKRect upperField = Require(placed.Frame([Pane, upper, field]), nameof(upper));
        SKRect lowerField = Require(placed.Frame([Pane, lower, field]), nameof(lower));

        Assert.True(upperField.Left >= 150f);
        Assert.Equal(upperField.Left, lowerField.Left);
    }

    [Fact]
    public void PaneCopiesKeepTheirOwnRegionsWhenOnlyOneHasEnoughRoom() {
        Key blocked = new Key.Ordinal(0u);
        Key open = new Key.Ordinal(1u);
        Key pane = new Key.Named(nameof(Pane));
        Stage stage = new(SKRect.Create(450f, 300f), 1f) {
            Regions = [
                new StageRegion(blocked, SKRect.Create(1f, 1f)),
                new StageRegion(open, SKRect.Create(100f, 30f, 200f, 160f)),
            ],
        };
        PaneAsk request = new(pane, new Place.Floating(UnitPoint.Center) { Region = Region.Each }, Tier.Panel,
            Fixed(80f), static width => new SKSize(width, 40f));

        (Seq<PaneFrame> frames, HashMap<Key, Error> closed) = PaneLayout.Of(stage, ui.Theme, CultureInfo.InvariantCulture, [request]);

        PaneFrame placed = Assert.Single(frames);
        Assert.Equal(Some(open), placed.Region);
        Assert.Equal(new SKPoint(200f, 110f), new SKPoint(placed.Frame.MidX, placed.Frame.MidY));
        Assert.False(closed.ContainsKey(pane));
    }

    [Fact]
    public void AnOccupiedRegionRefusesAFloatWhenNoClearSpaceRemains() {
        Key pane = new Key.Named(nameof(pane));
        SKRect full = SKRect.Create(240f, 160f);
        Stage stage = new(full, 1f) {
            Regions = [new StageRegion(new Key.Ordinal(0u), full) { Occupied = [full] }],
        };
        PaneAsk ask = new(pane, new Place.Floating(UnitPoint.Center) { Region = Region.Active }, Tier.Panel,
            Fixed(80f), static width => new SKSize(width, 30f));

        (Seq<PaneFrame> frames, HashMap<Key, Error> closed) = PaneLayout.Of(stage, ui.Theme, CultureInfo.InvariantCulture, [ask]);

        Assert.Empty(frames);
        Expect.FailedReason<UIReason, Unit>(closed[pane], UIReason.Unfit);
    }
}
