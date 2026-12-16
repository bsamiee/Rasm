using Eto;
using Eto.Drawing;
using Eto.Forms;
using Microsoft.Extensions.Time.Testing;
using Rasm.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Eto.Panes;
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

    // --- [FRAMES]

    private sealed record Frame(uint Index, int Revision = 0);

    private sealed record Sequence(Seq<Frame> Frames);

    // --- [RASTERIZATION]

    [Fact]
    public Task APartialRedrawRestoresTheUndamagedRowsFromThePreviousPaint()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPaneHost host = new(new FakeTimeProvider());
            Drawable surface = host.Docked;
            using Form owner = new() { Content = surface, ClientSize = new Size(160, 100), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            try {
                Key pane = new Key.Ordinal(1);
                Stage measured = host.Stage.Run();
                SKRect frame = measured.Bounds;
                Stage stage = measured with { Panel = Some((UnitPoint.Start, frame)) };
                HostAppearance appearance = host.Appearance.Run();
                Mount mount = Mount.Over(stage, Styling.Theme.Of(appearance).Solved(appearance).ThrowIfFail(), host.Shaping);
                Drawable.ICallback callbacks = Assert.IsAssignableFrom<Drawable.ICallback>(((ICallbackSource)surface).Callback);
                using Bitmap destination = new(surface.Size, PixelFormat.Format32bppRgba);
                using SKSurface source = SKSurface.Create(new SKImageInfo(surface.Width, surface.Height));
                using SKPaint blue = new() { Color = SKColors.Blue };
                source.Canvas.Clear(SKColors.Red);
                source.Canvas.DrawRect(SKRect.Create(0f, frame.MidY, frame.Width, frame.Height / 2f), blue);
                using ImageSource.Still bands = new(source.Snapshot());
                source.Canvas.Clear(SKColors.Lime);
                using ImageSource.Still replacement = new(source.Snapshot());
                host.Apply([new PaneChange.Opened(pane, PanePlane.Docked), new PaneChange.Moved(pane, None, frame, frame, 1f)]).Run();

                void Paint(ImageSource image, SKRect damage) {
                    PaneContent content = new(pane, new Place.Panel(), Tier.Body, new View.Image(image).Grown()) { Entrance = new Entrance.Cut() };
                    MountedPane shown = Assert.Single(mount.Show([content], default).ThrowIfFail().Next.Panes);
                    host.Apply([new PaneChange.Painted(pane, shown.Painting, [damage])]).Run();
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
            } finally {
                owner.Content = null;
                owner.Close();
            }
        });

    // --- [CAPTURE]

    [Fact]
    public Task ASecondaryReleaseLeavesThePrimaryDragRoutedToItsPaneOutsideTheHitShape()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPaneHost host = new(new FakeTimeProvider());
            Drawable view = host.Docked;
            using Form owner = new() { Content = view, ClientSize = new Size(100, 80), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            try {
                Key pane = new Key.Ordinal(1u);
                SKRect frame = SKRect.Create(17f, 29f, 30f, 20f);
                host.Apply([
                    new PaneChange.Opened(pane, PanePlane.Docked),
                    new PaneChange.Moved(pane, None, frame, frame, 1f),
                    new PaneChange.Touchable(pane, [new TouchShape(SKRect.Create(frame.Size), default, Touches.Press)]),
                ]).Run();
                Atom<Seq<HostSignal.Received>> primary = Atom(Seq<HostSignal.Received>());
                host.Listen(signal => signal is HostSignal.Received { Event: InputEvent.Pointer { Button: var button } } received && button == PointerButton.Primary
                    ? primary.SwapIO(prior => prior.Add(received)).Map(static _ => true)
                    : IO.pure(false)).Run();
                Control.ICallback callbacks = (Control.ICallback)((ICallbackSource)view).Callback;
                callbacks.OnMouseDown(view, new MouseEventArgs(MouseButtons.Primary, Keys.None, new PointF(21f, 36f)));
                Assert.True(view.IsMouseCaptured);

                callbacks.OnMouseUp(view, new MouseEventArgs(MouseButtons.Alternate, Keys.None, new PointF(90f, 70f)));
                Assert.True(view.IsMouseCaptured);
                callbacks.OnMouseUp(view, new MouseEventArgs(MouseButtons.Primary, Keys.None, new PointF(90f, 70f)));

                Assert.Collection(primary.Value,
                    first => {
                        InputEvent.Pointer down = Assert.IsType<InputEvent.Pointer>(first.Event);
                        Assert.Equal((pane, EditPhase.Begin, new SKPoint(4f, 7f)), (first.Pane, down.Phase, down.Sample.At));
                    },
                    last => {
                        InputEvent.Pointer up = Assert.IsType<InputEvent.Pointer>(last.Event);
                        Assert.Equal((pane, EditPhase.Commit, new SKPoint(73f, 41f)), (last.Pane, up.Phase, up.Sample.At));
                    });
                Assert.False(view.IsMouseCaptured);
            } finally {
                view.ReleaseMouseCapture();
                owner.Content = null;
                owner.Close();
            }
        });

    // --- [WINDOWS]

    [Fact]
    public Task DisposingTheHostTwiceClosesTheOwnedWindowOnce()
        => Application.Instance.InvokeAsync(static () => {
            RasterPaneHost host = new(new FakeTimeProvider());
            using Form owner = new() { Content = host.Docked, ClientSize = new Size(100, 80), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            try {
                Key pane = new Key.Ordinal(1u);
                host.Apply([new PaneChange.Opened(pane, PanePlane.Above)]).Run();
                FloatingForm popup = Assert.Single(Application.Instance.Windows.OfType<FloatingForm>().Where(window => window.Owner == owner));
                int closed = 0;
                popup.Closed += (_, _) => closed++;
                owner.Content = null;

                host.Dispose();
                host.Dispose();

                Assert.Equal(1, closed);
                Assert.True(popup.IsDisposed);
                Assert.DoesNotContain(popup, Application.Instance.Windows);
            } finally {
                owner.Content = null;
                host.Dispose();
                owner.Close();
            }
        });

    [Fact]
    public Task AWindowPaneWithoutAnOwnerIsRefusedAndCanBeOpenedAfterAttachment()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPaneHost host = new(new FakeTimeProvider());
            Key pane = new Key.Ordinal(1u);
            PaneChange.Opened open = new(pane, PanePlane.Window);
            Expect.FailedReason(host.Apply([open]).RunSafe(), UIReason.Refused);
            Expect.FailedReason(host.Apply([new PaneChange.Closed(pane)]).RunSafe(), UIReason.Missing);

            using Form owner = new() { Content = host.Docked, ClientSize = new Size(100, 80), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            try {
                host.Apply([open]).Run();
                FloatingForm opened = Assert.Single(Application.Instance.Windows.OfType<FloatingForm>().Where(window => window.Owner == owner));
                host.Apply([new PaneChange.Closed(pane)]).Run();

                Assert.DoesNotContain(opened, Application.Instance.Windows);
            } finally {
                owner.Content = null;
                host.Dispose();
                owner.Close();
            }
        });

    // --- [PLAYBACK]

    [Fact(Timeout = 15000)]
    public async Task ChangingToolsCancelsBothVisibleRendersAndDropsTheQueuedFrame() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var started = System.Threading.Channels.Channel.CreateUnbounded<(Frame Frame, CancellationToken Lifetime)>();
        TaskCompletionSource<SKImage> render = new(TaskCreationOptions.RunContinuationsAsynchronously);
        FilmPage page = await Application.Instance.InvokeAsync(() => FilmPage.Open([new(1), new(2), new(3)], (frame, _) => IO.liftAsync(async env => {
            await started.Writer.WriteAsync((frame, env.Token), env.Token);
            return await render.Task.WaitAsync(env.Token);
        })));
        try {
            var first = await started.Reader.ReadAsync(token);
            var second = await started.Reader.ReadAsync(token);
            Assert.NotEqual(first.Frame, second.Frame);
            Assert.False(first.Lifetime.IsCancellationRequested);
            Assert.False(second.Lifetime.IsCancellationRequested);
            Assert.False(started.Reader.TryRead(out _));

            await Application.Instance.InvokeAsync(() => page.Session.Show(state => state with { Layout = state.Layout with { Tool = page.Next } }).Run());

            Assert.True(first.Lifetime.IsCancellationRequested);
            Assert.True(second.Lifetime.IsCancellationRequested);
        } finally {
            render.TrySetCanceled(token);
            await Application.Instance.InvokeAsync(page.Dispose);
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
        FilmPage page = await Application.Instance.InvokeAsync(() => {
            FilmPage film = FilmPage.Open([new(1)], (frame, size) => frame.Revision == 0
                ? IO.lift(() => {
                    using SKSurface surface = SKSurface.Create(new SKImageInfo(size.Width, size.Height));
                    surface.Canvas.Clear(SKColors.Magenta);
                    return surface.Snapshot();
                })
                : IO.liftAsync(env => {
                    replacing.TrySetResult(size);
                    return pending.Task.WaitAsync(env.Token);
                }));
            FloatingForm tools = Assert.Single(Application.Instance.Windows.OfType<FloatingForm>().Where(window => window.Owner == film.Owner));
            Drawable surface = Assert.IsType<Drawable>(tools.Content);
            surface.Paint += (_, _) => ignore(when(!replaced.Task.IsCompleted, IO.lift(() => {
                using SKImage drawn = film.Session.Picture(None, 1f).Run();
                return ignore(pending.Task.IsCompletedSuccessfully
                    ? Contains(drawn, SKColors.Lime) && replaced.TrySetResult()
                    : Contains(drawn, SKColors.Magenta) && originalPainted.TrySetResult());
            })).As().Run());
            surface.Invalidate();
            return film;
        });
        try {
            await originalPainted.Task.WaitAsync(token);
            await Application.Instance.InvokeAsync(() => page.Source.Write(new Commit<Sequence>(nameof(Sequence.Frames), static _ => new Sequence([new(1, 1)]))).Run());
            SKSizeI size = await replacing.Task.WaitAsync(token);
            using SKImage still = await Application.Instance.InvokeAsync(() => page.Session.Picture(None, 1f).Run());
            Assert.True(Contains(still, SKColors.Magenta));

            using SKSurface replacement = SKSurface.Create(new SKImageInfo(size.Width, size.Height));
            replacement.Canvas.Clear(SKColors.Lime);
            pending.SetResult(replacement.Snapshot());
            await replaced.Task.WaitAsync(token);
            using SKImage updated = await Application.Instance.InvokeAsync(() => page.Session.Picture(None, 1f).Run());
            Assert.False(Contains(updated, SKColors.Magenta));
        } finally {
            pending.TrySetCanceled(token);
            await Application.Instance.InvokeAsync(page.Dispose);
        }
    }

    // --- [FILM]

    private sealed record FilmPage(RasterPaneHost Host, Form Owner, StateSource<Sequence> Source, Store<Sequence> Store, InterfaceSession<Sequence> Session, Key Next) : IDisposable {
        internal static FilmPage Open(Seq<Frame> initial, Func<Frame, SKSizeI, IO<SKImage>> render) {
            FakeTimeProvider clock = new();
            RasterPaneHost host = new(clock);
            Form owner = new() { Content = host.Docked, ClientSize = new Size(720, 480), ShowActivated = false, ShowInTaskbar = false };
            owner.Show();
            StateSource<Sequence> source = StateSource.Held(new Sequence(initial));
            Store<Sequence> store = Store.Open(source, host.Appearance.Run().Format).Run();
            Items<Sequence, Frame> frames = new(Property.Of(static (Sequence value) => value.Frames)) {
                Arrangement = Some<Arrangement>(new Arrangement.Frames { Rest = new Sizing.Fixed(new Metric.Points(48f)) }),
                Identity = Some<Func<Frame, Key>>(static frame => new Key.Ordinal(frame.Index)),
                Face = (_, frame) => new Item<Frame>(nameof(Frame)) {
                    Picture = Some<ItemPicture>(ItemPicture.Live.Of(frame, size => render(frame, size))),
                },
            };
            Tool<Sequence> pictures = new("Pictures", new Group<Sequence>(frames));
            Tool<Sequence> details = new("Details", new Group<Sequence>(new Items<Sequence, Frame>(frames.Member)));
            Interface<Sequence> declared = new(pictures, details) {
                Theme = static (_, theme) => theme with { Motion = MotionLevel.None },
                LivePictures = new() { Concurrency = 2, DragBudget = 1, PrefetchMargin = new Metric.Points(0f) },
            };
            InterfaceSession<Sequence> session = InterfaceSession.Open(host, store, StateSource.Held(new SessionLayout(pictures.Key)), declared, clock).Run();
            return new FilmPage(host, owner, source, store, session, details.Key);
        }

        public void Dispose() {
            Session.Dispose();
            Store.Dispose();
            Owner.Content = null;
            Host.Dispose();
            Owner.Close();
            Owner.Dispose();
        }
    }

    // --- [PIXELS]

    private static bool Contains(SKImage drawn, SKColor color) {
        using SKPixmap pixels = drawn.PeekPixels();
        return Enumerable.Range(0, drawn.Height).Any(y => Enumerable.Range(0, drawn.Width)
            .Select(x => pixels.GetPixelColor(x, y))
            .Any(sample => Math.Abs(sample.Red - color.Red) < 15 && Math.Abs(sample.Green - color.Green) < 15 && Math.Abs(sample.Blue - color.Blue) < 15));
    }
}
