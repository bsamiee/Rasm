using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Viewport;
using Rhino.Display;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderJobTests {
    [Fact]
    public async Task ATileStartsAtTheLightTheWholeGradientHasThereAndKeepsColorsThatDoNotChange() {
        Rectangle lower = new(0, 20, 100, 60);
        (Color Top, Color Bottom) backed = await RhinoHost.RunAsync((
            from settings in use(static () => new RenderSettings {
                BackgroundStyle = BackgroundStyle.Gradient, BackgroundColorTop = Color.FromArgb(255, 16, 25), BackgroundColorBottom = Color.FromArgb(0, 16, 25),
            })
            from written in RenderSettingsSource.Edit(new RenderSettingsSource.Detached(settings), RenderJob.Backdrop(new PictureTile(lower, lower), new Size(100, 80), gamma: 1.8f))
            select (settings.BackgroundColorTop, settings.BackgroundColorBottom)).Bracket().OnMainThread);

        Assert.Equal((Color.FromArgb(217, 16, 25), Color.FromArgb(0, 16, 25)), backed);
    }
}
