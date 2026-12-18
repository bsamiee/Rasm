using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Settings;
using Rhino;
using Rhino.Render;
using Rasm.Traversals;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

public sealed class RenderSettingsTests(Fixtures fixtures) {
    [Fact]
    public async Task AFailedNestedRenderRestoresEachCallersImageSizeAndPrintUnits() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        IO<(bool UseViewportSize, Size ImageSize, double ImageDpi, UnitSystem ImageUnitSystem)> live = IO.lift(() => {
            using RenderSettings settings = doc.RenderSettings;
            return (settings.UseViewportSize, settings.ImageSize, settings.ImageDpi, settings.ImageUnitSystem);
        });
        (bool UseViewportSize, Size ImageSize, double ImageDpi, UnitSystem ImageUnitSystem) prior = await RhinoHost.RunAsync(live.OnMainThread);
        RenderSize.Fixed proof = new(new Size(864, 576)) { Print = Some((144d, UnitSystem.Inches)) };
        RenderSize.Fixed detail = new(new Size(901, 601)) { Print = Some((300d, UnitSystem.Millimeters)) };
        Error stopped = Fault.Of(RhinoReason.Declined, detail);
        IO<Unit> failed = RenderSettingsSource.Within(doc, [detail.Chosen],
            live.Bind(actual => {
                Assert.Equal((false, detail.Pixels, 300d, UnitSystem.Millimeters), actual);
                return IO.fail<Unit>(stopped);
            }));
        IO<Unit> nested = RenderSettingsSource.Within(doc, [proof.Chosen],
            failed.Ensuring(live.Map(actual => {
                Assert.Equal((false, proof.Pixels, 144d, UnitSystem.Inches), actual);
                return unit;
            })));

        Assert.Equal(stopped, await nested.OnMainThread.RequireFailureAsync());
        Assert.Equal(prior, await RhinoHost.RunAsync(live.OnMainThread));
    }
}
