using System.Globalization;
using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Accessibility;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AccessibilityTreeTests {

    // --- [FIXTURES]

    private static PaneContent Floating(Key pane, View content) => new(pane, new Place.Floating(UnitPoint.Center), Tier.Body, content);

    private static Seq<AccessibilityNode> Flattened(Mount mount) => mount.Spoken.Values.ToSeq().Bind(static tree => tree.Flattened);

    private static readonly QuantityFormat s_invariant = new(CultureInfo.InvariantCulture);

    // --- [PROJECTION]

    [Fact]
    public void OfProjectsDeepTreesInlineSpanLinksAndLeavesPanesUnderModalEmpty() {
        using Shaping shaping = new();
        Mount over = Mount.Over(new Stage(SKRect.Create(300f, 100f), 1f), ThemeTests.Solved(ThemeTests.Appearance(shaping)), shaping);
        Key pane = new Key.Named("pane");

        View deep = Range(0, 300).Fold(
            (View)new View.Text("Deep Leaf") { Key = new Key.Named("leaf") },
            static (inner, depth) => new View.Layers(inner) { Key = new Key.Ordinal((uint)depth) });
        Seq<AccessibilityNode> flattened = Flattened(over.Show([Floating(pane, deep)], NodaTime.Duration.Zero).ThrowIfFail().Next);
        Assert.Contains(flattened, static node => node.Spoken.Label == Some("Deep Leaf"));

        Span link = new("docs") { Role = StyleRole.Link, Part = new Part.Press(static _ => unitIO) };
        View inlineLinks = new View.Text("Read ", link, " now") { Key = new Key.Named("paragraph") };
        Seq<AccessibilityNode> linkNodes = Flattened(over.Show([Floating(pane, inlineLinks)], NodaTime.Duration.Zero).ThrowIfFail().Next);
        Assert.Contains(linkNodes, static node => node.Role == AccessRole.Link && node.Spoken.Label == Some("docs"));

        Seq<AccessibilityNode> modalNodes = Flattened(over.Show([
            Floating(pane, new View.Text("Background") { Key = new Key.Named("bg") }),
            new PaneContent(new Key.Named("dlg"), new Place.Modal(), Tier.Modal, new View.Text("Dialog") { Key = new Key.Named("fg") }),
        ], NodaTime.Duration.Zero).ThrowIfFail().Next);
        Assert.DoesNotContain(modalNodes, static node => node.Spoken.Label == Some("Background"));
        Assert.Contains(modalNodes, static node => node.Spoken.Label == Some("Dialog"));
    }

    // --- [SPOKEN]

    [Theory]
    [InlineData(5d, 5d, 5d)]
    [InlineData(7d, 5d, 5d)]
    [InlineData(double.NaN, 0d, 10d)]
    public void RangedSpokenFallsBackToZeroPercentForInvalidRange(double value, double min, double max) {
        AccessValue.Ranged ranged = new(value, min, max);
        string spoken = ranged.Spoken(s_invariant);

        Assert.Equal(0d.ToString("P0", CultureInfo.InvariantCulture), spoken, StringComparer.Ordinal);
    }

    [Fact]
    public void RangedAndPointSpokenFormatDimensionsAndCoordinates() {
        Axis.Linear axis = new(AxisRange.Validated(0f, 100f).ThrowIfFail()) { Dimension = new Dimension.Number(0) { Suffix = " mm" } };
        Assert.Equal("25 mm", new AccessValue.Ranged(axis, 25d).Spoken(s_invariant), StringComparer.Ordinal);
        Assert.Equal("0.5, 0.25", new AccessValue.Point(PlotPlane.Cartesian.Unit, new Vector2(0.5f, 0.25f)).Spoken(s_invariant), StringComparer.Ordinal);
    }
}
