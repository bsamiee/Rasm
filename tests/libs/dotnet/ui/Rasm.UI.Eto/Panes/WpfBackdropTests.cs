using System.Runtime.InteropServices;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Extensions.Time.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Hosting;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.UI.Eto.Tests.Panes;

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

    public static TheoryData<bool, float, int, int> Floated
        => new() {
            { true, 8f, 3, 2 },
            { false, 4f, 1, 3 },
        };

    [Theory]
    [MemberData(nameof(Floated))]
    public Task AFloatingPaneTakesTheSystemBackdropAndCornerItsShapesAsk(bool blurred, float radius, int backdrop, int corner)
        => Application.Instance.InvokeAsync(() => {
            using RasterPaneHost host = new(new FakeTimeProvider());
            using Form owner = new() { Content = host.Docked, ClientSize = new Size(320, 240), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            try {
                Key pane = new Key.Ordinal(1u);
                SKRect frame = SKRect.Create(40f, 30f, 160f, 120f);
                Backdrop behind = blurred ? new Backdrop.Blur(new Metric.Points(20f)) : new Backdrop.Solid();
                host.Apply([
                    new PaneChange.Opened(pane, PanePlane.Above),
                    new PaneChange.Moved(pane, None, frame, frame, 1f),
                    new PaneChange.Backed(pane, [new BackdropShape(behind, SKRect.Create(frame.Size), Corners.Create(radius, radius, radius, radius),
                        CornerCurve.Continuous, new Unicolour("#202020"))]),
                ]).Run();
                FloatingForm popup = Assert.Single(Application.Instance.Windows.OfType<FloatingForm>(), window => window.Owner == owner);

                Assert.Equal((backdrop, corner), (Read(popup.NativeHandle, SystemBackdrop), Read(popup.NativeHandle, CornerPreference)));
            } finally {
                owner.Content = null;
                owner.Close();
            }
        });
}
