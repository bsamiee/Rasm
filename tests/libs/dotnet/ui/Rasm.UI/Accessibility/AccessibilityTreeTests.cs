using System.Globalization;
using System.Numerics;
using CsCheck;
using Rasm.Traversals;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Rendering;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Accessibility;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AccessibilityTreeTests(RasterFixture raster) {

    // --- [PROJECTION]

    private Mount Shown(Key pane, View content)
        => raster.Over(new Stage(SKRect.Create(300f, 100f), 1f))
            .Show([new PaneContent(pane, new Place.Floating(UnitPoint.Center), Tier.Body, new View.Layers(content))], NodaTime.Duration.Zero).ThrowIfFail().Next;

    [Fact]
    public void ADeepLeafKeepsItsCompleteAddressAfterProjection() {
        Key pane = new Key.Named("pane");
        Key leaf = new Key.Named("leaf");
        Seq<Key> ancestors = toSeq(Range(0, 300)).Map(static depth => (Key)new Key.Ordinal((uint)depth));
        View nested = ancestors.Rev().Fold((View)new View.Text("Deep leaf") { Key = leaf },
            static (inner, ancestor) => new View.Layers(inner) { Key = ancestor });

        AccessibilityTree tree = Shown(pane, nested).Spoken[pane];

        AccessibilityNode node = tree.Find(new Key.Path([pane, .. ancestors, leaf])).IfNone(static () => throw new InvalidOperationException());
        Assert.Equal(Some("Deep leaf"), node.Spoken.Label);
    }

    // --- [FOCUS]

    [Fact]
    public void ReplacingAFocusedButtonWithTextDropsItsOrdinalInsteadOfActivatingASpan()
        => Gen.UInt[1u << 31, uint.MaxValue].Sample(index => {
            Key pane = new Key.Named("selection");
            Key group = new Key.Named("entry");
            Key button = new Key.Ordinal(index);
            View row = new View.Layers(new View.Text("Edit") {
                Key = button,
                Spoken = Accessible.Derived with { Role = AccessRole.Button },
                Behavior = Behavior.None with { Part = new Part.Press(static _ => unitIO) },
            }) { Key = group };
            Mount focused = Shown(pane, row).Focus(Some(button), NodaTime.Duration.Zero).Next;
            Assert.Equal(new Key.Path([pane, group, button]), Assert.Single(focused.Focused.ToSeq()));

            PaneContent replaced = new(pane, new Place.Floating(UnitPoint.Center), Tier.Body,
                new View.Layers(new View.Text("Read only") { Key = group }));
            Mount next = focused.Show([replaced], NodaTime.Duration.FromSeconds(1)).ThrowIfFail().Next;

            Assert.Empty(next.Focused.ToSeq());
        }, iter: 12, threads: 1);

    [Fact]
    public async Task AssistiveActivationTargetsTheInlineLinkWithoutNamingTheWholeParagraph() {
        Key pane = new Key.Named("reading");
        Atom<int> activated = Atom(0);
        Span link = new("guide") {
            Role = StyleRole.Link,
            Part = new Part.Press(_ => activated.SwapIO(static count => count + 1).Map(static _ => unit)),
        };
        Mount mount = Shown(pane, new View.Text("Read ", link, " now"));
        AccessibilityNode spoken = Assert.Single(mount.Spoken[pane].Flattened, static node => node.Role == AccessRole.Link);
        Assert.Equal(Some("guide"), spoken.Spoken.Label);
        Assert.Contains(Act.Press, spoken.Actions);

        (_, Dispatch action) = mount.Receive(pane, new InputEvent.Perform(Act.Press, new Target.Element(spoken.Key)), NodaTime.Duration.Zero);
        await action.Effects.MapM(identity).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(1, activated.Value);
    }

    // --- [SPEECH]

    [Theory]
    [InlineData(5d, 5d, 5d)]
    [InlineData(7d, 5d, 5d)]
    [InlineData(5d, 10d, 0d)]
    [InlineData(double.NaN, 0d, 10d)]
    public void InvalidSliderRangesSpeakLocalizedZero(double value, double minimum, double maximum) {
        CultureInfo culture = new("en-US") { NumberFormat = { PercentPositivePattern = 1, PercentSymbol = "‰" } };
        Assert.Equal("0‰", new AccessValue.Ranged(value, minimum, maximum).Spoken(new QuantityFormat(culture)), StringComparer.Ordinal);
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
