using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Xunit;
using static CsCheck.Gen;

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

    [Theory]
    [InlineData(true, false)]
    [InlineData(false, false)]
    [InlineData(true, true)]
    [InlineData(false, true)]
    public Task ARegionRequiresBothTheMasterSwitchAndItsOwnGuide(bool title, bool enabled)
        => RhinoHost.RunAsync(IO.lift(() => {
            using SafeFrame frame = new() { Enabled = enabled, ActionFrameOn = !enabled || title, TitleFrameOn = !enabled || !title };
            RenderRegion guide = title ? new RenderRegion.Title() : new RenderRegion.Action();
            _ = Expect.FailedReason(guide.Of(new Size(800, 400), frame), RhinoReason.Missing);
        }).OnMainThread);

    [Theory]
    [InlineData(false, false, 6, 7)]
    [InlineData(false, true, 6, 2)]
    [InlineData(true, false, 4, 7)]
    [InlineData(true, true, 4, 2)]
    public Task EachGuideLinksItsOwnAxesIndependently(bool action, bool title, int actionInset, int titleInset)
        => RhinoHost.RunAsync(IO.lift(() => {
            using SafeFrame frame = new() {
                Enabled = true, ActionFrameOn = true, TitleFrameOn = true, ActionFrameLinked = false, TitleFrameLinked = false,
                ActionFrameXScale = 0.5d, ActionFrameYScale = 0.25d, TitleFrameXScale = 0.75d, TitleFrameYScale = 0.125d,
            };
            (frame.ActionFrameLinked, frame.TitleFrameLinked) = (action, title);
            CsCheck.Check.Sample(Int[1, 512].Select(Int[1, 512]), (width, height) => {
                Size size = new(16 * width, 16 * height);
                Assert.Equal(Rectangle.FromLTRB(4 * width, actionInset * height, 12 * width, (16 - actionInset) * height), new RenderRegion.Action().Of(size, frame).ThrowIfFail());
                Assert.Equal(Rectangle.FromLTRB(2 * width, titleInset * height, 14 * width, (16 - titleInset) * height), new RenderRegion.Title().Of(size, frame).ThrowIfFail());
            }, threads: 1);
        }).OnMainThread);

    [Theory]
    [InlineData(int.MaxValue - 1, 0)]
    [InlineData(0, int.MaxValue - 1)]
    public Task ARegionWhoseFarEdgeOverflowsIsOutsideTheImage(int x, int y)
        => RhinoHost.RunAsync(IO.lift(() => {
            using SafeFrame frame = new();
            _ = Expect.FailedReason(new RenderRegion.Pixels(new Rectangle(x, y, 4, 4)).Of(new Size(800, 400), frame), RhinoReason.OutOfRange);
        }).OnMainThread);
}
