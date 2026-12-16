using Rasm.Testing;
using Rasm.UI.Editing;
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

    // --- [FIXTURES]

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
}
