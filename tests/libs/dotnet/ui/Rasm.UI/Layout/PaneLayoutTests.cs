using System.Globalization;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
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

public sealed class PaneLayoutTests {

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
}
