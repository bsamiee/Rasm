using System.Runtime.InteropServices;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Media;
using Rasm.Presentation.Styling;
using SkiaSharp;
using Xunit;

namespace Rasm.Presentation.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed partial class WpfBackdropTests {

    // --- [DWM]

    private const int CornerPreference = 33;
    private const int SystemBackdrop = 38;

    [LibraryImport("dwmapi")]
    private static partial int DwmGetWindowAttribute(nint hwnd, int attribute, out int value, int size);

    private static int Read(nint window, int attribute) {
        Assert.Equal(0, DwmGetWindowAttribute(window, attribute, out int value, sizeof(int)));
        return value;
    }

    // --- [BACKDROPS]

    public static TheoryData<Backdrop, float, int, int> Floated
        => new() {
            { new Backdrop.Blur(new Metric.Points(20f)), 8f, 3, 2 },
            { new Backdrop.Solid(), 4f, 1, 3 },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(Floated))]
    public Task AFloatingPaneTakesTheSystemBackdropAndCornerItsShapesAsk(Backdrop behind, float radius, int backdrop, int corner)
        => Application.Instance.InvokeAsync(() => {
            using RasterPage page = new(new Size(320, 240));
            Key pane = new Key.Ordinal(1u);
            SKRect frame = SKRect.Create(40f, 30f, 160f, 120f);
            page.Host.Apply([
                new PaneChange.Opened(pane, PanePlane.Above),
                new PaneChange.Moved(pane, None, frame, frame, 1f),
                new PaneChange.Backed(pane, [new BackdropShape(behind, SKRect.Create(frame.Size), Corners.Round(radius).ThrowIfFail(),
                    CornerCurve.Continuous, page.Host.Appearance.Run().Palette.Ground)]),
            ]).Run();
            FloatingForm popup = page.Popup;

            Assert.Equal((backdrop, corner), (Read(popup.NativeHandle, SystemBackdrop), Read(popup.NativeHandle, CornerPreference)));
        });
}
