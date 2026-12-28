using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Mounting;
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

        AccessibilityTree tree = raster.Open(new View.Layers(nested), new SKSize(300f, 100f)).Spoken[RasterFixture.Pane];

        Assert.Equal(Some("Deep leaf"), tree.Find(new Key.Path([RasterFixture.Pane, .. ancestors, leaf])).Bind(static node => node.Spoken.Label));
    }

    [Fact]
    public void AWideRowProjectsEverySiblingWithoutDeepeningTheStack() {
        Seq<View> siblings = toSeq(Range(0, 1 << 15)).Map(static index => (View)new View.Layers {
            Key = new Key.Ordinal((uint)index),
            BoxSizing = new(RasterFixture.Fixed(1f), RasterFixture.Fixed(1f)),
            Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = "tile" },
        });

        AccessibilityTree tree = raster.Open(new View.Layers(siblings), new SKSize(300f, 100f)).Spoken[RasterFixture.Pane];

        Assert.Equal<Key>(siblings.Choose(static view => view.Key),
            tree.Flattened.Filter(static node => node.Role == AccessRole.Image).Choose(static node => node.Path.Last));
    }

    // --- [FOCUS]

    [Fact]
    public void ReplacingAFocusedButtonWithAPressableSpanAtItsIndexDropsTheFocus() {
        Key group = new Key.Named("entry");
        Key button = new Key.Ordinal(0);
        View row = new View.Layers(new View.Text("Edit") {
            Key = button,
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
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
        AccessibilityNode spoken = Assert.Single(mount.Spoken[RasterFixture.Pane].Flattened, static node => node.Role == AccessRole.Link);
        Assert.Equal(Some("guide"), spoken.Spoken.Label);
        Assert.Contains(InputAction.Press, spoken.Actions);

        (_, Dispatch action) = mount.Receive(RasterFixture.Pane, new InputEvent.Perform(InputAction.Press, new EventTarget.Element(spoken.Key)), NodaTime.Duration.Zero);
        await action.Effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(1, activated.Value);
    }

    [Fact]
    public async Task ACommandOfAMenuIsANamedActionAndRunsWithTheMenuClosed() {
        Atom<int> removed = Atom(0);
        Mount mount = raster.Open(new View.Layers(new View.Text("Brick bond")) {
            Key = new Key.Named("row"),
            Spoken = Accessible.Derived with { Role = AccessRole.ListItem },
            Behavior = Behavior.None with {
                Menu = [
                    new Command<Unit>.Run(_ => Fin.Succ(removed.SwapIO(static count => count + 1).Map(static _ => unit))) { Name = "Remove" },
                    new Command<Unit>.Run(static _ => Fin.Fail<IO<Unit>>(Errors.Closed)) { Name = "Restore" },
                ],
            },
        }, new SKSize(300f, 100f));
        AccessibilityNode spoken = Assert.Single(mount.Spoken[RasterFixture.Pane].Flattened, static node => node.Role == AccessRole.ListItem);
        NamedAction action = Assert.Single(spoken.NamedActions.AsEnumerable());

        (Mount next, Dispatch answer) = mount.Receive(RasterFixture.Pane, Assert.Single(spoken.Perform(action).ToSeq()), NodaTime.Duration.Zero);
        await answer.Effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal("Remove", action.Name);
        Assert.Equal(1, removed.Value);
        Assert.Empty(next.Laid.Openings.Open);
    }

    // --- [SPEECH]

    [Fact]
    public void AButtonCannotTakeItsAccessibleNameFromAMaskedField() {
        View button = new View.Layers(new View.Text("Show"), new TextField(
            new Bound<string>(new Key.Named("password"), "Password", Some("swordfish"), static _ => unitIO)) {
            Kind = ControlKind.Secret,
        }) { Spoken = Accessible.Derived with { Role = AccessRole.Button } };

        AccessibilityTree tree = raster.Open(button, new SKSize(300f, 80f)).Spoken[RasterFixture.Pane];
        Assert.Equal(Some("Show"), Assert.Single(tree.Flattened, static node => node.Role == AccessRole.Button).Spoken.Label);
    }

    [Fact]
    public void APressableMaskedSpanOffersItsActionWithoutReadingTheCharacters() {
        View text = new View.Text(new Span("swordfish") { Interaction = new Interaction.Press(static _ => unitIO) }) {
            Style = new(StyleRole.Field) { Rules = new([(StyleRole.Field, new ViewStyle { Face = new() { Replacement = '•' } })]) },
        };
        AccessibilityTree tree = raster.Open(text, new SKSize(240f, 80f)).Spoken[RasterFixture.Pane];
        AccessibilityNode button = Assert.Single(tree.Flattened, static node => node.Role == AccessRole.Button);

        Assert.Contains(InputAction.Press, button.Actions);
        Assert.True(button.Spoken.Label.IsNone);
    }

    [Fact]
    public void PrintingARangeIncludesItsBoundsWithoutReenteringTheRange() {
        string printed = new AccessValue.Ranged(4d, -17d, 93d).ToString();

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
        Assert.Equal(expected, new AccessValue.Ranged(value, minimum, maximum).Spoken(new QuantityFormat(culture)), StringComparer.Ordinal);
    }

    public static TheoryData<AccessValue, string> SpokenValues
        => new() {
            { new AccessValue.Ranged(new Axis.Linear(AxisRange.Validated(0f, 100f).ThrowIfFail()) { Notation = new Notation.Number(1) { Suffix = " mm" } }, 25.5d), "25,5 mm" },
            {
                new AccessValue.Point(new PlotPlane.Cartesian(
                    new Axis.Linear(AxisRange.Unit) { Notation = new Notation.Number(2) },
                    new Axis.Linear(AxisRange.Unit) { Notation = new Notation.Number(2) }), new Vector2(0.5f, 0.25f)),
                "0,50; 0,25"
            },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(SpokenValues))]
    public void SpokenAxesKeepTheirUnitsAndDecimalSeparator(AccessValue value, string expected)
        => Assert.Equal(expected, value.Spoken(new QuantityFormat(CultureInfo.GetCultureInfo("de-DE"))), StringComparer.Ordinal);
}
