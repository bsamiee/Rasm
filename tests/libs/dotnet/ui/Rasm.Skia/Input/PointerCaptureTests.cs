using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using Rasm.Testing;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.Tests.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PointerCaptureTests(RasterFixture raster) {
    [Fact]
    public void APrimaryDragStaysWithItsPaneOutsideTheHitShapeInThePanesOwnPoints() {
        Key slider = new Key.Named("slider");
        Atom<Seq<Edit<float>>> edits = Atom(Seq<Edit<float>>());
        View track = new Interaction.Drag<float>(new Bound<float>(slider, "Value", Some(20f), DrawnViews.Observe(edits)) { Settable = true },
            Grips.Along(PhysicalAxis.Horizontal, Lens.identity<float>()))
            .Drawn(new PlotPlane.Track(PhysicalAxis.Horizontal, AxisRange.Validated(0f, 100f).ThrowIfFail()), new View.Layers()) with {
            Key = slider,
            Width = RasterFixture.Fixed(200f),
            Height = RasterFixture.Fixed(40f),
            Accessibility = new() { Role = AccessibilityRole.Group },
        };
        Mount shown = raster.Over(new Stage(SKRect.Create(400f, 300f), 1f))
            .Show([new PaneContent(RasterFixture.Pane, new Place.Floating(UnitPoint.Center), Tier.Body, new View.Layers(track)) { Entrance = new Entrance.Cut() }], NodaTime.Duration.Zero)
            .ThrowIfFail().Next;
        Presentation presented = shown.Presenting(shown, Presentation.Empty, [], animates: false);
        PresentedPane pane = Assert.Single(presented.Panes);
        SKRect frame = RasterFixture.Framed(shown, slider);
        SKPoint At(float share, float below) => pane.Staged(new SKPoint(frame.Left + share * frame.Width, frame.MidY + below));

        Seq<InputEvent> sent = [RasterFixture.Pointer(EditPhase.Begin, At(0.2f, 0f)), RasterFixture.Pointer(EditPhase.Preview, At(0.5f, 90f)), RasterFixture.Pointer(EditPhase.Commit, At(0.75f, 90f))];
        _ = sent.Fold(shown, (mount, input) => {
            (Mount next, Dispatch turn) = mount.Received(presented, input, None, NodaTime.Duration.FromMilliseconds(10));
            turn.Effects.Iter(static effect => effect.Run());
            return next;
        });

        Assert.False(pane.Accepts(At(0.75f, 90f), Touches.None));
        Assert.Equal(75f, Assert.Single(edits.Value, static edit => edit.Phase == EditPhase.Commit).Change(20f).ThrowIfFail(), 1e-3f);
    }
}
