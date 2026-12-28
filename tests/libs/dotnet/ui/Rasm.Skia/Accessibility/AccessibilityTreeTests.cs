using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Skia.Text;
using Rasm.Traversals;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.Tests.Accessibility;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AccessibilityTreeTests(RasterFixture raster) {

    // --- [PROJECTION]

    [Fact]
    public void ADeepLeafKeepsItsCompleteAddressAfterProjection() {
        Key leaf = new Key.Named("leaf");
        Seq<Key> ancestors = toSeq(Range(0, 300)).Map(static depth => (Key)new Key.Ordinal((uint)depth));
        View nested = ancestors.Rev().Fold((View)new View.Text("Deep leaf") { Key = leaf },
            static (inner, ancestor) => new View.Layers(inner) { Key = ancestor });

        AccessibilityTree tree = raster.Open(new View.Layers(nested), new SKSize(300f, 100f)).Accessibility[RasterFixture.Pane];

        Assert.Equal(Some("Deep leaf"), tree.Find(new Key.Path([RasterFixture.Pane, .. ancestors, leaf])).Bind(static node => node.Properties.Label));
    }

    [Fact]
    public void AWideRowProjectsEverySiblingWithoutDeepeningTheStack() {
        Seq<View> siblings = toSeq(Range(0, 1 << 15)).Map(static index => (View)new View.Layers {
            Key = new Key.Ordinal((uint)index),
            Width = RasterFixture.Fixed(1f), Height = RasterFixture.Fixed(1f),
            Accessibility = new() { Role = AccessibilityRole.Image, Label = "tile" },
        });

        AccessibilityTree tree = raster.Open(new View.Layers(siblings), new SKSize(300f, 100f)).Accessibility[RasterFixture.Pane];

        Assert.Equal<Key>(siblings.Choose(static view => view.Key),
            tree.Flattened.Filter(static node => node.Role == AccessibilityRole.Image).Choose(static node => node.Path.Last));
    }

    // --- [FOCUS]

    [Fact]
    public void ReplacingAFocusedButtonWithAPressableSpanAtItsIndexDropsTheFocus() {
        Key group = new Key.Named("entry");
        Key button = new Key.Ordinal(0);
        View row = new View.Layers(new View.Text("Edit") {
            Key = button,
            Accessibility = new() { Role = AccessibilityRole.Button },
            Behavior = Behavior.None with { Interaction = new Interaction.Press(static _ => unitIO) },
        }) { Key = group };
        Mount focused = raster.Open(new View.Layers(row), new SKSize(300f, 100f)).Focus(Some(button), NodaTime.Duration.Zero).Next;
        Assert.Equal(new Key.Path([RasterFixture.Pane, group, button]), Assert.Single(focused.Focused.ToSeq()));

        View replaced = new View.Layers(new View.Text(new Span("Read only") { Interaction = new Interaction.Press(static _ => unitIO) }) { Key = group });
        Mount next = RasterFixture.Show(focused, replaced, NodaTime.Duration.FromSeconds(1));

        Assert.Empty(next.Focused.ToSeq());
    }

    [Fact]
    public async Task AssistiveActivationTargetsTheInlineLinkWithoutNamingTheWholeParagraph() {
        Atom<int> activated = Atom(0);
        Span link = new("guide") {
            Role = StyleRole.Link,
            Interaction = new Interaction.Press(_ => activated.SwapIO(static count => count + 1).Map(static _ => unit)),
        };
        Mount mount = raster.Open(new View.Layers(new View.Text("Read ", link, " now")), new SKSize(300f, 100f));
        AccessibilityNode spoken = Assert.Single(mount.Accessibility[RasterFixture.Pane].Flattened, static node => node.Role == AccessibilityRole.Link);
        Assert.Equal(Some("guide"), spoken.Properties.Label);
        Assert.Contains(InputAction.Press, spoken.Actions);

        (_, Dispatch action) = mount.Receive(RasterFixture.Pane, new InputEvent.Perform(InputAction.Press, new EventTarget.Element(spoken.Key)), NodaTime.Duration.Zero);
        await action.Effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(1, activated.Value);
    }

    // --- [SPEECH]

    [Fact]
    public void AButtonCannotTakeItsAccessibleNameFromAMaskedField() {
        View button = new View.Layers(new View.Text("Show"), new TextField(
            new Bound<string>(new Key.Named("password"), "Password", Some("swordfish"), static _ => unitIO)) {
            Kind = ControlKind.Secret,
        }) { Accessibility = new() { Role = AccessibilityRole.Button } };

        AccessibilityTree tree = raster.Open(button, new SKSize(300f, 80f)).Accessibility[RasterFixture.Pane];
        Assert.Equal(Some("Show"), Assert.Single(tree.Flattened, static node => node.Role == AccessibilityRole.Button).Properties.Label);
    }

    [Fact]
    public void APressableMaskedSpanOffersItsActionWithoutReadingTheCharacters() {
        View text = new View.Text(new Span("swordfish") { Interaction = new Interaction.Press(static _ => unitIO) }) {
            Style = new(StyleRole.Field) { Rules = new([(StyleRole.Field, new ViewStyle { TextStyle = new() { Replacement = '•' } })]) },
        };
        AccessibilityTree tree = raster.Open(text, new SKSize(240f, 80f)).Accessibility[RasterFixture.Pane];
        AccessibilityNode button = Assert.Single(tree.Flattened, static node => node.Role == AccessibilityRole.Button);

        Assert.Contains(InputAction.Press, button.Actions);
        Assert.True(button.Properties.Label.IsNone);
    }

    [Fact]
    public void PrintingARangeIncludesItsBoundsWithoutReenteringTheRange() {
        string printed = new AccessibilityRange(4d, -17d, 93d).ToString();

        Assert.Contains("17", printed, StringComparison.Ordinal);
        Assert.Contains("93", printed, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(7d, 5d, 13d, "25‰")]
    [InlineData(5d, 5d, 5d, "0‰")]
    [InlineData(5d, 10d, 0d, "0‰")]
    [InlineData(double.NaN, 0d, 10d, "0‰")]
    public void ASliderSpeaksItsLocalizedShareOfAValidRangeAndZeroOtherwise(double value, double minimum, double maximum, string expected) {
        CultureInfo culture = new("en-US") { NumberFormat = { PercentPositivePattern = 1, PercentSymbol = "‰" } };
        Assert.Equal(expected, new AccessibilityProperties { Range = new AccessibilityRange(value, minimum, maximum) }.Text(new QuantityFormat(culture)));
    }

    [Fact]
    public void SpokenAxesKeepTheirUnitsAndDecimalSeparator() {
        QuantityFormat german = new(CultureInfo.GetCultureInfo("de-DE"));
        PlotPlane.Track track = new(PhysicalAxis.Horizontal, new Axis.Continuous(AxisRange.Validated(0f, 100f).ThrowIfFail(), new Notation.Number(1) { Suffix = " mm" }));
        Axis share = new Axis.Continuous(AxisRange.Unit, new Notation.Number(2));
        Bound<float> stop = new(new Key.Named("stop"), "Stop", Some(25.5f), static _ => unitIO) { Settable = true };
        View slider = new Interaction.Drag<float>(stop, Grips.Along(PhysicalAxis.Horizontal, Lens.identity<float>())).Drawn(track) with {
            Width = RasterFixture.Fixed(200f),
            Height = RasterFixture.Fixed(20f),
        };

        Mount shown = RasterFixture.Show(raster.Over(new Stage(SKRect.Create(300f, 100f), 1f), (raster.Host with { Format = german }).Solved().ThrowIfFail()),
            new View.Layers(slider), NodaTime.Duration.Zero);

        Assert.Equal(Some("25,5 mm"), Assert.Single(shown.Accessibility[RasterFixture.Pane].Flattened, static node => node.Role == AccessibilityRole.Slider).Properties.Value);
        Assert.Equal("0,50; 0,25", new PlotPlane.Cartesian(share, share).Spoken(new Vector2(0.5f, 0.25f), german));
    }
}
