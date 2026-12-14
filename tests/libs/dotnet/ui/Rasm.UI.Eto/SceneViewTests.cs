using Eto;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Extensions.Time.Testing;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Eto.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Trait("Platform", "macOS")]
public sealed class SceneViewTests {

    // --- [DRAWING]

    [Theory]
    [InlineData(0, 4)]
    [InlineData(5, 0)]
    [InlineData(-1, 4)]
    [InlineData(5, -1)]
    public Task EmptyLogicalExtentLeavesDestinationUntouched(int width, int height)
        => Application.Instance.InvokeAsync(() => {
            SKImageInfo format = new(6, 4, SKColorType.Rgba8888, SKAlphaType.Premul);
            using SKSurface surface = SKSurface.Create(format);
            surface.Canvas.Clear(SKColors.Red);
            using Bitmap destination = new(6, 4, PixelFormat.Format32bppRgba);
            using Graphics graphics = new(destination);
            graphics.Clear(Colors.Blue);
            using SceneView.Backing backing = new(format);

            backing.Blit(graphics, surface, new RectangleF(0f, 0f, width, height), new Size(width, height), 1f).ThrowIfFail();
            graphics.Flush();

            Assert.Equal(Colors.Blue.ToArgb(), destination.GetPixel(2, 2).ToArgb());
        });

    [Fact]
    public Task BlitPreservesRowsChannelsAndLogicalExtentAtDoubleScale()
        => Application.Instance.InvokeAsync(static () => {
            using Bitmap destination = new(5, 4, PixelFormat.Format32bppRgba);
            SKImageInfo format;
            using (BitmapData probe = destination.Lock()) {
                format = new(6, 4, (probe.TranslateArgbToData(Colors.Red.ToArgb()) & 0xFF) is 0xFF ? SKColorType.Rgba8888 : SKColorType.Bgra8888,
                    probe.PremultipliedAlpha ? SKAlphaType.Premul : SKAlphaType.Unpremul);
            }

            using SKSurface surface = SKSurface.Create(format);
            using SKPaint blue = new() { Color = SKColors.Blue };
            surface.Canvas.Clear(SKColors.Red);
            surface.Canvas.DrawRect(SKRect.Create(0f, 2f, 6f, 2f), blue);
            using SceneView.Backing backing = new(format);
            using (Graphics graphics = new(destination)) {
                graphics.Clear(Colors.Green);
                backing.Blit(graphics, surface, new RectangleF(0f, 0f, 3f, 2f), new Size(3, 2), 2f).ThrowIfFail();
            }

            Assert.Equal(Colors.Red.ToArgb(), destination.GetPixel(1, 0).ToArgb());
            Assert.Equal(Colors.Blue.ToArgb(), destination.GetPixel(1, 1).ToArgb());
            Assert.Equal(Colors.Green.ToArgb(), destination.GetPixel(3, 1).ToArgb());
        });

    // --- [ENTRIES]

    [Fact]
    public Task NativeEntryReportsChangesAndCommitsOnEnterAndFocusLoss()
        => Application.Instance.InvokeAsync(static () => {
            using SceneView view = Create();
            using Form owner = new() { ClientSize = new Size(120, 80), Content = view, ShowActivated = false, ShowInTaskbar = false };
            Atom<Seq<Edit<string>>> changes = Atom(Seq<Edit<string>>());
            owner.Show();
            try {
                view.Show(new View.Text(["initial"]) {
                    Key = new Key.Named("entry"),
                    Placeholder = "Type here",
                    Edited = Some<Func<Edit<string>, IO<Unit>>>(edit => IO.lift(() => {
                        changes.Swap(prior => prior.Add(edit));
                        return unit;
                    })),
                }).Run();
                TextBox entry = Assert.Single(owner.Children.OfType<TextBox>());
                Assert.Equal("initial", entry.Text);
                Assert.Equal("Type here", entry.PlaceholderText);

                entry.Text = "changed";
                Control.ICallback callbacks = (Control.ICallback)((ICallbackSource)entry).Callback;
                KeyEventArgs enter = new(Keys.Enter, KeyEventType.KeyDown);
                callbacks.OnKeyDown(entry, enter);
                callbacks.OnLostFocus(entry, EventArgs.Empty);

                Assert.True(enter.Handled);
                Assert.Equal([Edit.Of(EditPhase.Step, "changed"), Edit.Of(EditPhase.Commit, "changed"), Edit.Of(EditPhase.Commit, "changed")], changes.Value);
            } finally {
                owner.Content = null;
                owner.Close();
            }
        });

    // --- [LIFECYCLE]

    [Fact]
    public Task RightButtonReleasePreservesAnActivePrimaryCapture()
        => Application.Instance.InvokeAsync(static () => {
            using SceneView view = Create();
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
    public Task DisposingASceneWithAPopupTwiceReleasesTheWindowOnce()
        => Application.Instance.InvokeAsync(static () => {
            SceneView view = Create();
            using Form owner = new() { Content = view, ClientSize = new Size(100, 80), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            try {
                view.Show(new View.Overlay(new View.Box(), [
                    new View.Layer(new View.Box {
                        Width = new Sizing.Fixed(55f),
                        Height = new Sizing.Fixed(35f),
                    }) { Key = new Key.Named("popup"), Anchor = None, Flips = false, Side = UnitPoint.Bottom, Gap = 12f },
                ])).Run();
                Mount mount = view.Current.IfNone(static () => throw new InvalidOperationException("Scene was not mounted."));
                Assert.Single(mount.Hosted.OfType<Hosted.Popup>());
                FloatingForm popup = Assert.Single(Application.Instance.Windows.OfType<FloatingForm>());
                Assert.Same(owner, popup.Owner);
                Assert.Equal(new Size(55, 35), popup.ClientSize);
                owner.Content = null;

                view.Dispose();
                Assert.True(popup.IsDisposed);
                Assert.DoesNotContain(popup, Application.Instance.Windows);
                view.Dispose();
                Assert.True(view.IsDisposed);
            } finally {
                owner.Content = null;
                view.Dispose();
                owner.Close();
            }
        });

    private static SceneView Create()
        => new(StyleSheet.Empty, new FakeTimeProvider(), static (_, _) => IO.pure<Func<bool, IO<Unit>>>(static _ => IO.pure(unit)), static error => throw new InvalidOperationException(error.Message));
}
