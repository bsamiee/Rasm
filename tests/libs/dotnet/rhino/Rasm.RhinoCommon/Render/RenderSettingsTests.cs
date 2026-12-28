using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderSettingsTests {
    [Fact]
    public async Task AFailedNestedRenderRestoresEachCallersImageSizeAndPrintUnits() {
        RenderSize.Fixed proof = new(new Size(864, 576)) { Print = Some(new PrintResolution(144d, UnitSystem.Inches)) };
        RenderSize.Fixed detail = new(new Size(901, 601)) { Print = Some(new PrintResolution(300d, UnitSystem.Millimeters)) };
        Error stopped = Fault.Of(RhinoReason.Declined, detail);
        Atom<Seq<(bool, Size, double, UnitSystem)>> held = Atom(Seq<(bool, Size, double, UnitSystem)>());

        Fin<Unit> outcome = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            IO<Unit> read = IO.lift(() => {
                using RenderSettings settings = doc.RenderSettings;
                _ = held.Swap(rows => rows.Add((settings.UseViewportSize, settings.ImageSize, settings.ImageDpi, settings.ImageUnitSystem)));
            });
            IO<Unit> failing = RenderSettingsSource.Within(doc, [detail.Chosen], read >> IO.fail<Unit>(stopped));
            return from before in read
                   from failed in RenderSettingsSource.Within(doc, [proof.Chosen], failing.Ensuring(read)).Try().Run().As()
                   from after in read
                   select failed;
        }));

        Assert.Equal(stopped, outcome.RequireFailure());
        Assert.Equal([held.Value[0], (false, detail.Pixels, 300d, UnitSystem.Millimeters), (false, proof.Pixels, 144d, UnitSystem.Inches), held.Value[0]], held.Value);
    }

    [Fact]
    public Task ALinkedGuideTakesItsWidthForBothAxesAndLeavesTheOtherGuideItsOwnHeight()
        => RhinoHost.RunAsync(IO.lift(static () => {
            using SafeFrame frame = new() {
                Enabled = true, ActionFrameOn = true, TitleFrameOn = true, ActionFrameLinked = true, TitleFrameLinked = false,
                ActionFrameXScale = 0.5d, ActionFrameYScale = 0.25d, TitleFrameXScale = 0.75d, TitleFrameYScale = 0.125d,
            };
            Size image = new(1600, 800);

            Assert.Equal(Rectangle.FromLTRB(400, 200, 1200, 600), new RenderRegion.Action().Of(image, frame).ThrowIfFail());
            Assert.Equal(Rectangle.FromLTRB(200, 350, 1400, 450), new RenderRegion.Title().Of(image, frame).ThrowIfFail());
        }).OnMainThread);

    [Fact]
    public Task AGuideThatIsOffAndAnAreaPastTheImageAreRefused()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Size image = new(800, 400);
            using SafeFrame frame = new() { Enabled = true, ActionFrameOn = true, TitleFrameOn = false };
            _ = Expect.FailedReason(new RenderRegion.Title().Of(image, frame), RhinoReason.Missing);
            (frame.ActionFrameOn, frame.TitleFrameOn) = (false, true);
            _ = Expect.FailedReason(new RenderRegion.Action().Of(image, frame), RhinoReason.Missing);
            frame.Enabled = false;
            _ = Expect.FailedReason(new RenderRegion.Title().Of(image, frame), RhinoReason.Missing);
            Assert.All(Seq(new Rectangle(int.MaxValue - 1, 0, 4, 4), new Rectangle(0, int.MaxValue - 1, 4, 4)),
                area => Expect.FailedReason(new RenderRegion.Pixels(area).Of(image, frame), RhinoReason.OutOfRange));
        }).OnMainThread);
}
