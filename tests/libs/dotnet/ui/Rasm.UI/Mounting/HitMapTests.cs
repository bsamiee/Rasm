using Rasm.UI.Editing;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Mounting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class HitMapTests {

    [Fact]
    public void PanesBehindAModalStayInertAndTakeNoHit() {
        using Shaping shaping = new();
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        SKSize size = new(200f, 100f);
        Key below = new Key.Named("pane");
        Key modal = new Key.Named("modal");
        View left = new View.Layers {
            Key = new Key.Named("left"),
            Style = new(StyleRole.Button),
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(80f)), new Sizing.Fixed(new Metric.Points(40f))),
        };
        View dialog = new View.Layers {
            Key = new Key.Named("dialog"),
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(40f)), new Sizing.Fixed(new Metric.Points(40f))),
        };

        PaneTree under = Reconciliation.Of(None, new PaneContent(below, new Place.Panel(), Tier.Panel, new View.Layers(left)),
            Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel), size, new LayoutPass([], [], shaping, theme.Host.Format, Tier.Panel, size.Width)).ThrowIfFail().Tree;
        PaneTree over = Reconciliation.Of(None, new PaneContent(modal, new Place.Modal(), Tier.Modal, dialog), Cascade.Root(theme, theme.Over(Tier.Modal, None), Tier.Modal),
            new SKSize(40f, 40f), new LayoutPass([], [], shaping, theme.Host.Format, Tier.Modal, 40f)).ThrowIfFail().Tree;
        HitMap map = new([
            (new PaneFrame(modal, SKRect.Create(80f, 30f, 40f, 40f), PanePlane.Above, Side.Near), over),
            (new PaneFrame(below, SKRect.Create(size), PanePlane.Docked, Side.Near), under),
        ]);

        Assert.True(map.Inert(below));
        Assert.DoesNotContain(Seq<Key>(below, new Key.Named("left")), map.Hit(below, new SKPoint(10f, 10f)));
    }
}
