using Rasm.UI.Editing;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;
using Xunit.Sdk;

namespace Rasm.UI.Tests.Mounting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DamageTests {

    [Fact]
    public void ReconciliationDamagesOnlyChangedNodesAndSampledGrowsByGlassReach() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        Cascade root = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel);
        LayoutPass pass = new([], [], shaping, theme.Host.Format, Tier.Panel, 200f);
        SKSize size = new(200f, 100f);
        Key pane = new Key.Named("pane");
        View left = new View.Layers {
            Key = new Key.Named("left"),
            Style = new(StyleRole.Button),
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(80f)), new Sizing.Fixed(new Metric.Points(40f))),
        };
        View right = new View.Layers {
            Key = new Key.Named("right"),
            Style = new(StyleRole.Button),
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(80f)), new Sizing.Fixed(new Metric.Points(40f))),
        };
        View row = new View.Flex(PhysicalAxis.Horizontal, left, right) { Key = new Key.Named("row"), Style = new(StyleRole.Panel) };

        Reconciliation initial = Reconciliation.Of(None, new PaneContent(pane, new Place.Panel(), Tier.Panel, row), root, size, pass).ThrowIfFail();
        View updatedRow = new View.Flex(PhysicalAxis.Horizontal, left, right.WithState(StyleState.Chosen)) { Key = new Key.Named("row"), Style = new(StyleRole.Panel) };
        Reconciliation changed = Reconciliation.Of(Some(initial.Tree), new PaneContent(pane, new Place.Panel(), Tier.Panel, updatedRow), root, size,
            pass with { Prior = initial.Tree.Index, Shown = initial.Tree.Shown }).ThrowIfFail();
        Assert.NotEmpty(changed.Damage.Areas);
        SKRect leftFrame = changed.Tree.Frame([pane, new Key.Named("left")]).IfNone(static () => throw FailException.ForFailure("expected left frame"));
        Assert.True(changed.Damage.Areas.ForAll(rect => !rect.IntersectsWith(leftFrame)));

        View under = new View.Layers {
            Key = new Key.Named("under"),
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(100f)), new Sizing.Fixed(new Metric.Points(100f))),
        };
        View glass = new View.Layers {
            Key = new Key.Named("glass"),
            Style = new(StyleRole.Panel) { Rules = new StyleSheet(HashMap((StyleRole.Panel, new ViewStyle { Backdrop = new Backdrop.Glass(GlassStyle.Regular) }))) },
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(50f)), new Sizing.Fixed(new Metric.Points(50f))),
        };
        Reconciliation glassy = Reconciliation.Of(None, new PaneContent(pane, new Place.Panel(), Tier.Panel, new View.Layers(under, glass)), root, size, pass)
            .ThrowIfFail();
        Seq<SKRect> propagated = new Damage([SKRect.Create(52f, 10f, 10f, 10f)]).Sampled(glassy.Tree).Areas;
        Assert.True(propagated.Count >= 2);
    }
}
