using System.Threading.Channels;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RasterPaneHostTests {

    // --- [RASTERIZATION]

    [Fact]
    public Task APartialRedrawRestoresTheUndamagedRowsFromThePreviousPaint()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPage page = new(new Size(160, 100));
            Drawable surface = page.Host.Docked;
            Key pane = new Key.Ordinal(1);
            Stage measured = page.Host.Stage.Run();
            SKRect frame = measured.Bounds;
            Stage stage = measured with { Panel = Some((UnitPoint.Start, frame)) };
            HostAppearance appearance = page.Host.Appearance.Run();
            Mount mount = Mount.Over(stage, UI.Styling.Theme.Of(appearance).Solved(appearance).ThrowIfFail(), page.Host.Shaping);
            Drawable.ICallback callbacks = Assert.IsType<Drawable.ICallback>(((ICallbackSource)surface).Callback, exactMatch: false);
            using Bitmap destination = new(surface.Size, PixelFormat.Format32bppRgba);
            using SKSurface source = SKSurface.Create(new SKImageInfo(surface.Width, surface.Height));
            Assert.NotNull(source);
            using SKPaint blue = new() { Color = SKColors.Blue };
            source.Canvas.Clear(SKColors.Red);
            source.Canvas.DrawRect(SKRect.Create(0f, frame.MidY, frame.Width, frame.Height / 2f), blue);
            using ImageSource.Still bands = new(source.Captured());
            source.Canvas.Clear(SKColors.Lime);
            using ImageSource.Still replacement = new(source.Captured());
            page.Host.Apply([new PaneChange.Opened(pane, PanePlane.Docked), new PaneChange.Moved(pane, None, frame, frame, 1f)]).Run();

            void Paint(ImageSource image, SKRect damage) {
                PaneContent content = new(pane, new Place.Panel(), Tier.Body, new View.Image(image).Grown()) { Entrance = new Entrance.Cut() };
                MountedPane shown = Assert.Single(mount.Show([content], default).ThrowIfFail().Next.Panes);
                page.Host.Apply([new PaneChange.Painted(pane, shown.Painting, [damage])]).Run();
                using Graphics graphics = new(destination);
                graphics.Clear(Colors.Black);
                callbacks.OnPaint(surface, new PaintEventArgs(graphics, new RectangleF(damage.Left, damage.Top, damage.Width, damage.Height)));
            }

            Paint(bands, frame);
            Paint(replacement, SKRect.Create(frame.MidX - 10f, frame.MidY - 10f, 20f, 20f));
            using BitmapData pixels = destination.Lock();
            int x = surface.Width / 2;
            int y = surface.Height / 2;
            Assert.Equal(Colors.Red.ToArgb(), pixels.GetPixel(x, y - 16).ToArgb());
            Assert.Equal(Colors.Lime.ToArgb(), pixels.GetPixel(x, y).ToArgb());
            Assert.Equal(Colors.Blue.ToArgb(), pixels.GetPixel(x, y + 16).ToArgb());
        });

    // --- [CAPTURE]

    [Fact]
    public Task ASecondaryReleaseLeavesThePrimaryDragRoutedToItsPaneOutsideTheHitShape()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPage page = new();
            page.Owner.ShowActivated = true;
            page.Show(new Size(100, 80));
            Drawable view = page.Host.Docked;
            Key pane = new Key.Ordinal(1u);
            SKRect frame = SKRect.Create(17f, 29f, 30f, 20f);
            page.Host.Apply([
                new PaneChange.Opened(pane, PanePlane.Docked),
                new PaneChange.Moved(pane, None, frame, frame, 1f),
                new PaneChange.Touchable(pane, [new TouchShape(SKRect.Create(frame.Size), default, Touches.Press)]),
            ]).Run();
            Atom<Seq<HostSignal.Received>> primary = Atom(Seq<HostSignal.Received>());
            page.Host.Listen(signal => signal is HostSignal.Received { Event: InputEvent.Pointer { Button: var button } } received && button == PointerButton.Primary
                ? primary.SwapIO(prior => prior.Add(received)).Map(static _ => true)
                : IO.pure(value: false)).Run();
            Control.ICallback callbacks = (Control.ICallback)((ICallbackSource)view).Callback;
            PointF press = new(21f, 36f);
#if WINDOWS
            WpfHost.MovePointer(page.Owner, press);
#endif
            try {
                Assert.False(view.IsMouseCaptured);
                callbacks.OnMouseDown(view, new MouseEventArgs(MouseButtons.Primary, Keys.None, press));
                Assert.True(view.IsMouseCaptured);

                callbacks.OnMouseUp(view, new MouseEventArgs(MouseButtons.Alternate, Keys.None, new PointF(90f, 70f)));
                Assert.True(view.IsMouseCaptured);
                callbacks.OnMouseUp(view, new MouseEventArgs(MouseButtons.Primary, Keys.None, new PointF(90f, 70f)));

                Assert.Collection(primary.Value,
                    first => {
                        InputEvent.Pointer down = Assert.IsType<InputEvent.Pointer>(first.Event);
                        Assert.Equal((pane, EditPhase.Begin, new SKPoint(4f, 7f)), (first.Pane, down.Phase, down.At));
                    },
                    last => {
                        InputEvent.Pointer up = Assert.IsType<InputEvent.Pointer>(last.Event);
                        Assert.Equal((pane, EditPhase.Commit, new SKPoint(73f, 41f)), (last.Pane, up.Phase, up.At));
                    });
                Assert.False(view.IsMouseCaptured);
            } finally {
                view.ReleaseMouseCapture();
            }
        });

    // --- [WINDOWS]

    [Fact]
    public Task DisposingTheHostClosesAndReleasesTheWindowItOwns()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPage page = new(new Size(100, 80));
            page.Host.Apply([new PaneChange.Opened(new Key.Ordinal(1u), PanePlane.Above)]).Run();
            FloatingForm popup = page.Popup;
            Atom<int> closed = Atom(0);
            popup.Closed += (_, _) => closed.Swap(static count => count + 1);
            page.Owner.Content = null;

            page.Host.Dispose();

            Assert.Equal((1, true), (closed.Value, popup.IsDisposed));
            Assert.DoesNotContain(popup, Application.Instance.Windows);
        });

    [Fact]
    public Task AWindowPaneWithoutAnOwnerIsRefusedAndCanBeOpenedAfterAttachment()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPage page = new();
            Key pane = new Key.Ordinal(1u);
            PaneChange.Opened open = new(pane, PanePlane.Window);
            Expect.FailedReason(page.Host.Apply([open]).RunSafe(), UIReason.Refused);
            Expect.FailedReason(page.Host.Apply([new PaneChange.Closed(pane)]).RunSafe(), UIReason.Missing);

            page.Show(new Size(100, 80));
            page.Host.Apply([open]).Run();
            FloatingForm opened = page.Popup;
            page.Host.Apply([new PaneChange.Closed(pane)]).Run();

            Assert.DoesNotContain(opened, Application.Instance.Windows);
        });

    // --- [PLAYBACK]

    [Fact(Timeout = 15000)]
    public async Task ChangingToolsCancelsBothVisibleRendersAndDropsTheQueuedFrame() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Channel<(Frame Frame, CancellationToken Lifetime)> started = System.Threading.Channels.Channel.CreateUnbounded<(Frame Frame, CancellationToken Lifetime)>();
        TaskCompletionSource<SKImage> render = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Interface<Sequence> declared = Film((frame, _) => IO.liftAsync(async env => {
            await started.Writer.WriteAsync((frame, env.Token), env.Token);
            return await render.Task.WaitAsync(env.Token);
        })) with { LivePictures = new() { Concurrency = 2 } };
        await using RasterPage page = await RasterPage.ShownAsync(s_client);
        InterfaceSession<Sequence> film = await Application.Instance.InvokeAsync(() =>
            page.Opened(declared, StateSource.Held(new Sequence([new(1), new(2), new(3)])), StateSource.Held(new SessionLayout(declared.Tools[0].Key))));
        try {
            (Frame Frame, CancellationToken Lifetime) first = await started.Reader.ReadAsync(token);
            (Frame Frame, CancellationToken Lifetime) second = await started.Reader.ReadAsync(token);
            Assert.NotEqual(first.Frame, second.Frame);
            Assert.False(first.Lifetime.IsCancellationRequested);
            Assert.False(second.Lifetime.IsCancellationRequested);
            Assert.False(started.Reader.TryRead(out _));

            await Application.Instance.InvokeAsync(() => film.Show(static state => state with { Layout = state.Layout with { Tool = s_details.Key } }).Run());

            Assert.True(first.Lifetime.IsCancellationRequested);
            Assert.True(second.Lifetime.IsCancellationRequested);
        } finally {
            render.TrySetCanceled(token);
        }

        Assert.False(started.Reader.TryRead(out _));
    }

    [Fact(Timeout = 15000)]
    public async Task AVisibleFrameKeepsItsPixelsUntilItsReplacementIsPainted() {
        CancellationToken token = TestContext.Current.CancellationToken;
        TaskCompletionSource originalPainted = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<SKSizeI> replacing = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource replaced = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<SKImage> pending = new(TaskCreationOptions.RunContinuationsAsynchronously);
        static bool Shows(InterfaceSession<Sequence> session, SKColor color) {
            using SKImage drawn = session.Picture(None, 1f).Run();
            using SKPixmap pixels = drawn.PeekPixels();
            return Enumerable.Range(0, drawn.Height).Any(y => Enumerable.Range(0, drawn.Width)
                .Select(x => pixels.GetPixelColor(x, y))
                .Any(sample => Math.Abs(sample.Red - color.Red) < 15 && Math.Abs(sample.Green - color.Green) < 15 && Math.Abs(sample.Blue - color.Blue) < 15));
        }

        Interface<Sequence> declared = Film((frame, size) => frame.Revision is 0
            ? IO.lift(() => {
                using SKSurface surface = SKSurface.Create(new SKImageInfo(size.Width, size.Height));
                surface.Canvas.Clear(SKColors.Magenta);
                return surface.Snapshot();
            })
            : IO.liftAsync(env => {
                replacing.TrySetResult(size);
                return pending.Task.WaitAsync(env.Token);
            }));
        await using RasterPage page = await RasterPage.ShownAsync(s_client);
        StateSource<Sequence> source = StateSource.Held(new Sequence([new(1)]));
        InterfaceSession<Sequence> film = await Application.Instance.InvokeAsync(() => {
            InterfaceSession<Sequence> session = page.Opened(declared, source, StateSource.Held(new SessionLayout(declared.Tools[0].Key)));
            Drawable surface = Assert.IsType<Drawable>(page.Popup.Content);
            surface.Paint += (_, _) => ignore(!replaced.Task.IsCompleted && (pending.Task.IsCompletedSuccessfully
                ? Shows(session, SKColors.Lime) && replaced.TrySetResult()
                : Shows(session, SKColors.Magenta) && originalPainted.TrySetResult()));
            surface.Invalidate();
            return session;
        });
        try {
            await originalPainted.Task.WaitAsync(token);
            await Application.Instance.InvokeAsync(() => source.Write(new Commit<Sequence>(nameof(Sequence.Frames), static _ => new Sequence([new(1, 1)]))).Run());
            SKSizeI size = await replacing.Task.WaitAsync(token);
            Assert.True(await Application.Instance.InvokeAsync(() => Shows(film, SKColors.Magenta)));

            using SKSurface replacement = SKSurface.Create(new SKImageInfo(size.Width, size.Height));
            Assert.NotNull(replacement);
            replacement.Canvas.Clear(SKColors.Lime);
            pending.SetResult(replacement.Captured());
            await replaced.Task.WaitAsync(token);
            Assert.False(await Application.Instance.InvokeAsync(() => Shows(film, SKColors.Magenta)));
        } finally {
            pending.TrySetCanceled(token);
        }
    }

    // --- [FILM]

    private sealed record Frame(uint Index, int Revision = 0);

    private sealed record Sequence(Seq<Frame> Frames);

    private static readonly Size s_client = new(720, 480);

    private static readonly Property<Sequence, Seq<Frame>> s_frames = Property.Of(static (Sequence value) => value.Frames);

    private static readonly Tool<Sequence> s_details = new("Details", new Group<Sequence>(new Items<Sequence, Frame>(s_frames)));

    private static Interface<Sequence> Film(Func<Frame, SKSizeI, IO<SKImage>> render)
        => new(new Tool<Sequence>("Pictures", new Group<Sequence>(new Items<Sequence, Frame>(s_frames) {
            Arrangement = Some<Arrangement>(new Arrangement.Frames { Rest = new Sizing.Fixed(new Metric.Points(48f)) }),
            Identity = Some<Func<Frame, Key>>(static frame => new Key.Ordinal(frame.Index)),
            Face = (_, frame) => new Item<Frame>(nameof(Frame)) { Picture = Some<ItemPicture>(ItemPicture.Live.Of(frame, size => render(frame, size))) },
        })), s_details) { Collapses = false };
}
