using Eto;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Extensions.Time.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RasterPaneHostTests {

    internal sealed record Inspector(bool Expanded, double Amount);

    [Fact]
    public Task EscapeGivesAnActiveOperationPriorityOverClosingItsPane()
        => Application.Instance.InvokeAsync(static () => {
            FakeTimeProvider time = new();
            using RasterPaneHost host = new(time);
            using Form owner = new() { Content = host.Docked, ClientSize = new Size(480, 360), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            try {
                Atom<bool> active = Atom(true);
                StateSource<Inspector> source = StateSource.Held(new Inspector(true, 3d));
                using Store<Inspector> store = Store.Open(source, host.Appearance.Run().Format).Run();
                Pane<Inspector> inspector = new("Inspector", new Place.Floating(UnitPoint.Center),
                    new Group<Inspector>(new Field<Inspector, double>(Property.Of(static (Inspector state) => state.Amount)))) {
                    Open = Some(new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))),
                };
                Interface<Inspector> declared = new() {
                    Panes = [inspector],
                    Theme = static (_, theme) => theme with { Motion = MotionLevel.None },
                    Cancel = (_, _, unhide) => active.Value ? Some(active.SwapIO(static _ => false).Map(static _ => unit)) : unhide,
                };
                using InterfaceSession<Inspector> session = InterfaceSession.Open(host, store, StateSource.Held(new SessionLayout(new Key.Named("edit"))), declared, time).Run();
                Key pane = new Key.Named(inspector.Name);
                Assert.Contains(session.Mounted.Run().Panes, mounted => mounted.Pane == pane);
                _ = host.Apply([new PaneChange.Focused(Some(pane))]).Run();
                Control.ICallback callbacks = (Control.ICallback)((ICallbackSource)host.Docked).Callback;
                callbacks.OnKeyDown(host.Docked, new KeyEventArgs(Keys.Escape, KeyEventType.KeyDown));

                Assert.False(active.Value);
                Assert.True(Assert.Single(source.Read.Run()).Expanded);
                callbacks.OnKeyDown(host.Docked, new KeyEventArgs(Keys.Escape, KeyEventType.KeyDown));
                Assert.False(Assert.Single(source.Read.Run()).Expanded);
            } finally {
                owner.Content = null;
                owner.Close();
            }
        });

    [Fact]
    public Task ClosingThePanelLeavesTheIndependentPicturePaneVisible()
        => Application.Instance.InvokeAsync(static () => {
            FakeTimeProvider time = new();
            using RasterPaneHost host = new(time);
            using Form owner = new() { Content = host.Docked, ClientSize = new Size(560, 420), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            try {
                using Store<Inspector> store = Store.Open(StateSource.Held(new Inspector(true, 2d)), host.Appearance.Run().Format).Run();
                Tool<Inspector> tool = new("Edit", new Group<Inspector>(new Field<Inspector, bool>(Property.Of(static (Inspector state) => state.Expanded))));
                Pane<Inspector> pane = new("Picture", new Place.Floating(UnitPoint.Start),
                    new Group<Inspector>(new Field<Inspector, double>(Property.Of(static (Inspector state) => state.Amount)))) { WhileHidden = true };
                Interface<Inspector> declared = new(tool) {
                    Panes = [pane],
                    Theme = static (_, theme) => theme with { Motion = MotionLevel.None },
                };
                StateSource<SessionLayout> layout = StateSource.Held(new SessionLayout(tool.Key) { Panel = PanelState.Undocked });
                using InterfaceSession<Inspector> session = InterfaceSession.Open(host, store, layout, declared, time).Run();
                Assert.True(session.Mounted.Run().Panes.Count > 1);
                _ = session.Show(static state => state with { Layout = state.Layout with { Panel = PanelState.Closed } }).Run();

                Assert.Equal<Key>(new Key.Named(pane.Name), Assert.Single(session.Mounted.Run().Panes).Pane);
                _ = session.Show(static state => state with { Hidden = true }).Run();
                Assert.Equal<Key>(new Key.Named(pane.Name), Assert.Single(session.Mounted.Run().Panes).Pane);
            } finally {
                owner.Content = null;
                owner.Close();
            }
        });


    [Theory]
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
    public Task DisposingAHostWithAnAbovePaneTwiceClosesItsWindowOnce()
        => Application.Instance.InvokeAsync(static () => {
            RasterPaneHost host = new(new FakeTimeProvider());
            using Form owner = new() { Content = host.Docked, ClientSize = new Size(100, 80), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            try {
                Key.Named pane = new("pane");
                host.Apply([
                    new PaneChange.Opened(pane, PanePlane.Above),
                    new PaneChange.Moved(pane, None, SKRect.Create(55f, 35f), SKRect.Create(55f, 35f), 1f),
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
