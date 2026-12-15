using Eto;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Extensions.Time.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RasterPaneHostTests {

    // --- [COORDINATES]

    [Fact]
    public void AtOffsetsLocalPointerIntoSceneCoordinates()
        => Assert.Equal(new SKPoint(12f, 3f), RasterPaneHost.At(new PointF(17f, -4f), new SKPoint(-5f, 7f)));

    // --- [KEYS]

    [Theory]
    [Trait("Platform", "macOS")]
    [InlineData(Keys.Keypad0)]
    [InlineData(Keys.Keypad9)]
    public Task KeypadDigitsNameNoKey(Keys key)
        => Application.Instance.InvokeAsync(() => Assert.True(RasterPaneHost.Keyed(new KeyEventArgs(key, KeyEventType.KeyDown)).IsNone));

    [Theory]
    [Trait("Platform", "macOS")]
    [InlineData(Keys.None, KeyModifiers.None)]
    [InlineData(Keys.Application, KeyModifiers.Primary)]
    [InlineData(Keys.Alt, KeyModifiers.Option)]
    [InlineData(Keys.Shift, KeyModifiers.Shift)]
    [InlineData(Keys.Control, KeyModifiers.Control)]
    [InlineData(Keys.Application | Keys.Alt | Keys.Shift, KeyModifiers.Primary | KeyModifiers.Option | KeyModifiers.Shift)]
    public Task ModifiersUseMacCommandAndOptionRatherThanControl(Keys keys, KeyModifiers expected)
        => Application.Instance.InvokeAsync(() => Assert.Equal(expected, RasterPaneHost.Modifiers(keys)));

    // --- [DRAWING]

    [Theory]
    [Trait("Platform", "macOS")]
    [InlineData(0, 4)]
    [InlineData(5, 0)]
    [InlineData(-1, 4)]
    [InlineData(5, -1)]
    public Task EmptyLogicalExtentLeavesDestinationUntouched(int width, int height)
        => Application.Instance.InvokeAsync(() => {
            SKImageInfo format = new(6, 4, SKColorType.Rgba8888, SKAlphaType.Premul);
            using Bitmap destination = new(6, 4, PixelFormat.Format32bppRgba);
            using Graphics graphics = new(destination);
            graphics.Clear(Colors.Blue);
            using RasterPaneHost.Backing backing = new(format);

            backing.Drawn(graphics, static canvas => canvas.Clear(SKColors.Red), new RectangleF(0f, 0f, width, height), new Size(width, height), 1f).ThrowIfFail();
            graphics.Flush();

            Assert.Equal(Colors.Blue.ToArgb(), destination.GetPixel(2, 2).ToArgb());
        });

    [Fact]
    [Trait("Platform", "macOS")]
    public Task DrawnPreservesRowsChannelsAndLogicalExtentAtDoubleScale()
        => Application.Instance.InvokeAsync(static () => {
            using Bitmap destination = new(5, 4, PixelFormat.Format32bppRgba);
            SKImageInfo format;
            using (BitmapData probe = destination.Lock()) {
                format = new(6, 4, (probe.TranslateArgbToData(Colors.Red.ToArgb()) & 0xFF) is 0xFF ? SKColorType.Rgba8888 : SKColorType.Bgra8888,
                    probe.PremultipliedAlpha ? SKAlphaType.Premul : SKAlphaType.Unpremul);
            }

            using SKPaint blue = new() { Color = SKColors.Blue };
            using RasterPaneHost.Backing backing = new(format);
            using (Graphics graphics = new(destination)) {
                graphics.Clear(Colors.Green);
                backing.Drawn(
                    graphics,
                    canvas => {
                        canvas.Clear(SKColors.Red);
                        canvas.DrawRect(SKRect.Create(0f, 1f, 3f, 1f), blue);
                    },
                    new RectangleF(0f, 0f, 3f, 2f),
                    new Size(3, 2),
                    2f).ThrowIfFail();
            }

            Assert.Equal(Colors.Red.ToArgb(), destination.GetPixel(1, 0).ToArgb());
            Assert.Equal(Colors.Blue.ToArgb(), destination.GetPixel(1, 1).ToArgb());
            Assert.Equal(Colors.Green.ToArgb(), destination.GetPixel(3, 1).ToArgb());
        });

    // --- [LIFECYCLE]

    [Fact]
    [Trait("Platform", "macOS")]
    public Task RightButtonReleasePreservesAnActivePrimaryCapture()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPaneHost host = new(new FakeTimeProvider());
            Drawable view = host.Docked;
            using Form owner = new() { Content = view, ClientSize = new Size(100, 80), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            try {
                Assert.True(view.CaptureMouse());
                Assert.True(view.IsMouseCaptured);
                Control.ICallback callbacks = (Control.ICallback)((ICallbackSource)view).Callback;
                callbacks.OnMouseUp(view, new MouseEventArgs(MouseButtons.Alternate, Keys.None, new PointF(12f, 15f)));

                Assert.True(view.IsMouseCaptured);
                callbacks.OnMouseUp(view, new MouseEventArgs(MouseButtons.Primary, Keys.None, new PointF(12f, 15f)));
                Assert.False(view.IsMouseCaptured);
            } finally {
                view.ReleaseMouseCapture();
                owner.Content = null;
                owner.Close();
            }
        });

    [Fact]
    [Trait("Platform", "macOS")]
    public Task DisposingAHostWithAnAbovePaneTwiceClosesItsWindowOnce()
        => Application.Instance.InvokeAsync(static () => {
            RasterPaneHost host = new(new FakeTimeProvider());
            using Form owner = new() { Content = host.Docked, ClientSize = new Size(100, 80), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            try {
                Key.Named pane = new("pane");
                host.Apply([
                    new PaneChange.Opened(pane, PanePlane.Above, None),
                    new PaneChange.Moved(pane, SKRect.Create(55f, 35f), SKRect.Create(55f, 35f), 1f),
                ]).Run();
                FloatingForm popup = Assert.Single(Application.Instance.Windows.OfType<FloatingForm>());
                Assert.Same(owner, popup.Owner);
                Assert.Equal(new Size(55, 35), popup.ClientSize);
                owner.Content = null;

                host.Dispose();
                Assert.True(popup.IsDisposed);
                Assert.DoesNotContain(popup, Application.Instance.Windows);
                host.Dispose();
                Assert.True(host.Docked.IsDisposed);
            } finally {
                owner.Content = null;
                host.Dispose();
                owner.Close();
            }
        });
}
