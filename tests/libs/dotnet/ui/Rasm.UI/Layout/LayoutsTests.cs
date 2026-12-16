using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;
using Xunit.Sdk;

namespace Rasm.UI.Tests.Layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LayoutsTests {

    [Fact]
    public void APaneUsesExactlyTheToneCellsItOverlaps()
        => Gen.Int[1, 24].Select(Gen.Int[-50, 50]).Sample(static sample => {
            float side = sample.Item1;
            float x = sample.Item2;
            ToneField.Grid field = new(SKRect.Create(x, 7f, 3f * side, 2f * side), 3, 2,
                new (float, float)[] { (0f, 1f), (0.2f, 0.4f), (0.3f, 0.6f), (0f, 1f), (0.1f, 0.5f), (0.3f, 0.7f) },
                Some((0.05f, 0.95f)));
            SKRect inside = SKRect.Create(x + side, 7f + side / 2f, 2f * side, side);
            SKRect beyond = SKRect.Create(inside.Left, inside.Top, inside.Width + 0.25f, side);

            Assert.Equal(Some((0.1f, 0.7f)), field.Over(inside));
            Assert.Equal(Some((0.05f, 0.95f)), field.Over(beyond));
            Assert.True((field with { Outside = None }).Over(SKRect.Create(inside.Right, 7f, side, side)).IsNone);
        });


    private static readonly Key s_pane = new Key.Named("pane");

    private static Sizing.Fixed Fixed(float points) => new(new Metric.Points(points));

    private static (LayoutPass Pass, LayoutNode Layout, Placements Places) Laid(Shaping shaping, View view, SKSize size, HashMap<Seq<Key>, float> offsets = default) {
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        LayoutPass pass = new([], [], shaping, theme.Host.Format, Tier.Panel, size.Width);
        LayoutNode layout = Layouts.Arrange(pass, Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel), s_pane, view, size);
        HashMap<Seq<Key>, LayoutNode> index = HashMap<Seq<Key>, LayoutNode>().AddOrUpdateRange(layout.Preorder.Map(static held => (held.Path, held)));
        return (pass, layout, new Placements(index, offsets, SKRect.Create(size)));
    }

    private static T Require<T>(Option<T> value, string label) => value.IfNone(() => throw FailException.ForFailure($"expected {label}"));

    private static Limits Within(float least, float most) => new(Some<Metric>(new Metric.Points(least)), Some<Metric>(new Metric.Points(most)));

    // --- [STACKS_AND_FITTING]

    [Fact]
    public void FlexWrapBreaksItemsIntoRowsAndFittedPicksFirstFittingAlternative() {
        using Shaping shaping = new();
        SKSize size = new(110f, 200f);
        View wrapped = new View.Flex(PhysicalAxis.Horizontal, [
            new View.Layers { Key = new Key.Named("a"), BoxSizing = new(Fixed(50f), Fixed(20f)) },
            new View.Layers { Key = new Key.Named("b"), BoxSizing = new(Fixed(50f), Fixed(20f)) },
            new View.Layers { Key = new Key.Named("c"), BoxSizing = new(Fixed(50f), Fixed(20f)) },
        ]) { Key = new Key.Named("wrap"), Wraps = true };
        Placements scene = Laid(shaping, wrapped, size).Places;

        SKRect frameA = Require(scene.Frame([s_pane, new Key.Named("a")]), "frame a");
        SKRect frameB = Require(scene.Frame([s_pane, new Key.Named("b")]), "frame b");
        SKRect frameC = Require(scene.Frame([s_pane, new Key.Named("c")]), "frame c");
        Assert.Equal(frameA.Top, frameB.Top, precision: 3);
        Assert.True(frameC.Top >= frameA.Bottom);

        View fitted = new View.Fitted(
            new View.Layers { Key = new Key.Named("wide"), BoxSizing = new(Fixed(200f), Fixed(20f)) },
            new View.Layers { Key = new Key.Named("narrow"), BoxSizing = new(Fixed(80f), Fixed(20f)) });
        Placements chosen = Laid(shaping, fitted, size).Places;
        Assert.True(chosen.Frame([s_pane, new Key.Named("narrow")]).IsSome);
        Assert.True(chosen.Frame([s_pane, new Key.Named("wide")]).IsNone);
    }

    [Fact]
    public void FlexBaselineAlignsTextsOfDifferentFontSizes() {
        using Shaping shaping = new();
        View small = new View.Text([new Span("small")]) { Key = new Key.Named("small"), Style = new Look(StyleRole.Caption) };
        View large = new View.Text([new Span("LARGE")]) { Key = new Key.Named("large"), Style = new Look(StyleRole.Title) };
        View row = new View.Flex(PhysicalAxis.Horizontal, [small, large]) { Baseline = Baseline.First };
        Placements scene = Laid(shaping, row, new SKSize(300f, 100f)).Places;

        SKRect smallFrame = Require(scene.Frame([s_pane, new Key.Named("small")]), "small frame");
        SKRect largeFrame = Require(scene.Frame([s_pane, new Key.Named("large")]), "large frame");
        Assert.True(smallFrame.Top > largeFrame.Top);
    }

    [Fact]
    public void UniqueRejectsDuplicateSiblingKeysWithRepeatedFault() {
        using Shaping shaping = new();
        View duplicate = new View.Flex(PhysicalAxis.Vertical, [
            new View.Layers { Key = new Key.Named("dup"), BoxSizing = new(Fixed(20f), Fixed(20f)) },
            new View.Layers { Key = new Key.Named("dup"), BoxSizing = new(Fixed(20f), Fixed(20f)) },
        ]);
        Expect.FailedReason(Layouts.Unique(Laid(shaping, duplicate, new SKSize(320f, 240f)).Layout, []), UIReason.Repeated);
    }

    // --- [TRACKS_AND_LISTS]

    [Fact]
    public void GridPlacesCellSpansWithoutCollisionAndAutoStretchesTrailingCell() {
        using Shaping shaping = new();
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
        Placements scene = Laid(shaping, grid, new SKSize(300f, 120f)).Places;

        SKRect tall = Require(scene.Frame([s_pane, new Key.Named("tall")]), "tall frame");
        SKRect r0c1 = Require(scene.Frame([s_pane, new Key.Named("r0c1")]), "r0c1 frame");
        SKRect r1c1 = Require(scene.Frame([s_pane, new Key.Named("r1c1")]), "r1c1 frame");
        SKRect r1c2 = Require(scene.Frame([s_pane, new Key.Named("r1c2")]), "r1c2 frame");

        Assert.Equal(0f, tall.Left, precision: 3);
        Assert.Equal(60f, tall.Height, precision: 3);
        Assert.Equal(100f, r0c1.Left, precision: 3);
        Assert.Equal(200f, r0c1.Width, precision: 3);
        Assert.Equal(100f, r1c1.Left, precision: 3);
        Assert.Equal(200f, r1c2.Left, precision: 3);
        Assert.False(SKRect.Intersect(tall, r1c1) is { Width: > 0f, Height: > 0f });
    }

    [Fact]
    public void ListVirtualizesThreeViewportsAndAutoFillsColumns() {
        using Shaping shaping = new();
        Seq<Key> items = toSeq(Range(0, 100)).Map(static i => (Key)new Key.Ordinal((uint)i)).Strict();
        View.List list = new(PhysicalAxis.Vertical, items, static key => new View.Layers { Key = key, BoxSizing = new(Sizing.Content, Fixed(20f)) }) {
            Key = new Key.Named("list"),
            Extent = Some<Metric>(new Metric.Points(20f)),
            Across = new Tracks(Fixed(50f)) { AutoFill = true },
        };
        View scroller = new View.Scroll(PhysicalAxis.Vertical, list) { Key = new Key.Named("scroll") };
        (LayoutPass pass, _, Placements scene) = Laid(shaping, scroller, new SKSize(200f, 100f));

        LayoutNode listNode = scene.Index[Seq(s_pane, new Key.Named("list"))];
        Seq<Key> visible = Layouts.Visible(pass, listNode, list).Map(static row => row.Key);
        Assert.NotEmpty(visible);
        Assert.Contains(items[0], visible);
        Assert.True(visible.Count < items.Count);

        SKRect reserved0 = Require(Layouts.Reserved(listNode, list, items[0]), "reserved 0");
        SKRect reserved4 = Require(Layouts.Reserved(listNode, list, items[4]), "reserved 4");
        Assert.Equal(20f, reserved0.Height, precision: 3);
        Assert.Equal(20f, reserved4.Top - reserved0.Top, precision: 3);
    }

    [Fact]
    public void ListWithZeroExtentAndZeroGapDoesNotOverflowInLineAt() {
        using Shaping shaping = new();
        Seq<Key> items = [new Key.Ordinal(0), new Key.Ordinal(1), new Key.Ordinal(2)];
        View.List list = new(PhysicalAxis.Vertical, items, static key => new View.Layers { Key = key }) {
            Key = new Key.Named("zero-list"),
            Extent = Some<Metric>(new Metric.Points(0f)),
            Across = new Tracks(Fixed(100f)),
        };

        (LayoutPass pass, LayoutNode layout, _) = Laid(shaping, list, new SKSize(200f, 0f));
        Seq<(Key Key, int Index)> visible = Layouts.Visible(pass, layout, list);
        Assert.NotEmpty(visible);
    }

    // --- [PLACES]

    [Fact]
    public void NodePlaceHoldsStickyHeaderWithinScrolledViewportAndTransformInverts() {
        using Shaping shaping = new();
        View sticky = new View.Layers { Key = new Key.Named("header"), BoxSizing = new(Sizing.Fill, Fixed(20f)) { Sticks = PhysicalAxis.Vertical } };
        View body = new View.Layers { Key = new Key.Named("body"), BoxSizing = new(Sizing.Fill, Fixed(300f)) };
        View content = new View.Flex(PhysicalAxis.Vertical, [sticky, body]) { Key = new Key.Named("content") };
        View scroll = new View.Scroll(PhysicalAxis.Vertical, content) { Key = new Key.Named("scroll") };

        Placements scrolled = Laid(shaping, scroll, new SKSize(200f, 100f), HashMap((Seq(s_pane), 60f))).Places;
        SKRect headerFrame = Require(scrolled.Frame([s_pane, new Key.Named("content"), new Key.Named("header")]), "header frame");
        Assert.Equal(0f, headerFrame.Top, precision: 2);

        NodePlace transformed = new(SKPoint.Empty, SKRect.Create(0f, 0f, 100f, 100f), None) {
            Transform = SKMatrix.CreateScaleTranslation(2f, 2f, 10f, 20f),
        };
        SKPoint local = Require(transformed.Local(new SKPoint(30f, 50f)), "inverted local point");
        Assert.Equal(10f, local.X, precision: 3);
        Assert.Equal(15f, local.Y, precision: 3);
    }

    // --- [LIMITS]

    [Fact]
    public void LimitsClampedHoldsValuesWithinMinAndMaxAndRaisesMaxBelowMin() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));

        Limits inverted = Within(10f, 5f);
        Assert.Equal(10f, inverted.Clamped(1f, theme));
        Assert.Equal(10f, inverted.Clamped(100f, theme));

        Limits unbounded = new(Some<Metric>(new Metric.Points(4f)), None);
        Assert.Equal(4f, unbounded.Clamped(1f, theme));
        Assert.Equal(100f, unbounded.Clamped(100f, theme));

        Gen.Float[0f, 50f].Select(Gen.Float[0f, 50f], Gen.Float[-100f, 200f]).Sample((least, span, x) => {
            float clamped = Within(least, least + span).Clamped(x, theme);
            Assert.InRange(clamped, least, least + span);
        });
    }

    // --- [SHARES]

    [Fact]
    public void SizingSharedShrinksGrowTierBeforeFitAndLeavesFixedUnchanged() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Seq<Sizing> sizes = [
            new Sizing.Fixed(new Metric.Points(60f)),
            Sizing.Content with { Limits = Within(20f, 100f) },
            Sizing.Fill with { Limits = Within(10f, 200f) },
        ];
        Seq<float> content = [60f, 80f, 80f];

        Seq<float> mildDeficit = Sizing.Shared(sizes, content, 170f, theme);
        Assert.Equal(60f, mildDeficit[0], precision: 3);
        Assert.Equal(80f, mildDeficit[1], precision: 3);
        Assert.Equal(30f, mildDeficit[2], precision: 3);

        Seq<float> deepDeficit = Sizing.Shared(sizes, content, 120f, theme);
        Assert.Equal(60f, deepDeficit[0], precision: 3);
        Assert.Equal(50f, deepDeficit[1], precision: 3);
        Assert.Equal(10f, deepDeficit[2], precision: 3);
    }

    [Fact]
    public void SizingSharedWaterFillsGrowWeightsRespectingMaxCaps() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Seq<Sizing> sizes = [
            new Sizing.Grow(Factor.Validated(1f).ThrowIfFail()) { Limits = Within(0f, 50f) },
            new Sizing.Grow(Factor.Validated(1f).ThrowIfFail()) { Limits = Within(0f, 200f) },
            new Sizing.Grow(Factor.Validated(2f).ThrowIfFail()) { Limits = Within(0f, 200f) },
        ];
        Seq<float> allocated = Sizing.Shared(sizes, [0f, 0f, 0f], 200f, theme);

        Assert.Equal(50f, allocated[0], precision: 3);
        Assert.Equal(50f, allocated[1], precision: 3);
        Assert.Equal(100f, allocated[2], precision: 3);
    }

    [Fact]
    public void SizingSharedConservesSpaceAndRespectsLimitsAcrossGeneratedInputs() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Gen.Float[1f, 5f].Select(Gen.Float[1f, 5f], Gen.Float[10f, 80f], Gen.Float[10f, 80f], Gen.Float[0f, 200f]).Sample((w1, w2, cap1, cap2, space) => {
            Seq<Sizing> sizes = [
                new Sizing.Grow(Factor.Validated(w1).ThrowIfFail()) { Limits = Within(0f, cap1) },
                new Sizing.Grow(Factor.Validated(w2).ThrowIfFail()) { Limits = Within(0f, cap2) },
            ];
            Seq<float> result = Sizing.Shared(sizes, [0f, 0f], space, theme);
            Assert.InRange(result[0], 0f, cap1 + 1e-3f);
            Assert.InRange(result[1], 0f, cap2 + 1e-3f);
            Assert.Equal(float.Min(space, cap1 + cap2), result[0] + result[1], precision: 2);
        });
    }

    [Fact]
    public void SizingSharedReturnsBasisOnInfiniteSpace() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Seq<Sizing> sizes = [new Sizing.Fixed(new Metric.Points(40f)), Sizing.Content, new Sizing.Share(Fraction.Half)];
        Seq<float> result = Sizing.Shared(sizes, [40f, 25f, 30f], float.PositiveInfinity, theme);
        Assert.Equal([40f, 25f, 30f], result);
    }

    // --- [PANE_LAYOUT]

    [Fact]
    public void PaneLayoutFlipsBesideSourceWhenRoomLacksAndRaisesPaneLeavingDockedPanelToWindow() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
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

    // --- [SCROLLER]

    [Fact]
    public void ScrollerRevealsTargetsSnapsToStopsAndHonorsKeepsEnd() {
        Overflow overflow = new(Content: 500f, Viewport: 100f);
        Assert.Equal(400f, overflow.Max);
        Assert.Equal(0f, overflow.Clamped(-20f));
        Assert.Equal(400f, overflow.Clamped(900f));

        Scroller scroller = new([], [], PhysicalAxis.Vertical, Value: 100f, overflow, ThumbRatio: 1f, Step: 40f) {
            Stops = [0f, 120f, 250f, 400f],
            KeepsEnd = true,
        };

        Assert.Equal(float.PositiveInfinity, scroller.Held(400f));
        Assert.Equal(150f, scroller.Held(150f));

        Assert.Equal(Some(120f), scroller.Navigated(new Bearing(PhysicalAxis.Vertical, 1, Granularity.Step)));
        Assert.Equal(Some(0f), scroller.Navigated(new Bearing(PhysicalAxis.Vertical, -1, Granularity.End)));
        Assert.Equal(Some(400f), scroller.Navigated(new Bearing(PhysicalAxis.Vertical, 1, Granularity.End)));
        Assert.True(scroller.Navigated(new Bearing(PhysicalAxis.Horizontal, 1, Granularity.Step)).IsNone);

        SKRect viewport = SKRect.Create(0f, 100f, 100f, 100f);
        Assert.Equal(-30f, scroller.Revealing(viewport, SKRect.Create(0f, 70f, 100f, 20f)), precision: 3);
        Assert.Equal(0f, scroller.Revealing(viewport, SKRect.Create(0f, 120f, 100f, 20f)), precision: 3);
        Assert.Equal(50f, scroller.Revealing(viewport, SKRect.Create(0f, 230f, 100f, 20f)), precision: 3);

        Assert.True(scroller.Scrolls(new Vector2(2f, 10f)));
        Assert.False(scroller.Scrolls(new Vector2(10f, 2f)));
    }
}
