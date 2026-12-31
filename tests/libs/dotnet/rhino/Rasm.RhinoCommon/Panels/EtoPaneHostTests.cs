using System.Threading.Channels;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;
using Xunit;
#if WINDOWS
using System.Runtime.InteropServices;
#endif

namespace Rasm.RhinoCommon.Tests.Panels;

#if WINDOWS

// --- [FIXTURES] ------------------------------------------------------------------------

internal static partial class MouseCapture {
    [LibraryImport("user32")]
    private static partial nint SetCapture(nint window);

    [LibraryImport("user32")]
    private static partial int ReleaseCapture();

    [LibraryImport("user32")]
    private static partial nint SendMessageW(nint window, uint message, nuint wParam, nint lParam);

    internal static void MovePointer(Eto.Forms.Form owner, PointF at) {
        const uint MouseMove = 0x0200;
        nint window = owner.NativeHandle;
        Eto.Drawing.Point pixels = Eto.Drawing.Point.Round(at * owner.LogicalPixelSize);
        nint previous = SetCapture(window);
        try {
            _ = SendMessageW(window, MouseMove, 0, (pixels.Y << 16) | (pixels.X & 0xffff));
        } finally {
            _ = previous is 0 ? ReleaseCapture() : SetCapture(previous);
        }
    }
}

#endif

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class EtoPaneHostTests {
    private sealed record Frame(uint Index, int Revision = 0);
    private sealed record Sequence(Seq<Frame> Frames);

    private static readonly Size s_client = new(720, 480);
    private static readonly Property<Sequence, Seq<Frame>> s_frames = Property.Of(static (Sequence value) => value.Frames);
    private static readonly Tool<Sequence> s_details = new("Details", new Group<Sequence>(new Items<Sequence, Frame>(s_frames)));

    private static Interface<Sequence> Film(Func<Frame, SKSizeI, IO<SKImage>> render)
        => new(new Tool<Sequence>("Pictures", new Group<Sequence>(new Items<Sequence, Frame>(s_frames) {
            Identity = Some<Func<Frame, Key>>(static frame => new Key.Ordinal(frame.Index)),
            Face = (_, frame) => new Item<Frame>(nameof(Frame)).Styled(picture: Some<ItemPicture>(new ItemPicture.Live(frame, size => render(frame, size)))),
        }.Styled(arrangement: Some<Arrangement>(new Arrangement.Frames { Rest = new Sizing.Fixed(new StyleLength(48f)) })))), s_details) { Collapsed = None };

    // --- [PAINTING]

    [Fact]
    public Task APartialRedrawRestoresTheUndamagedRowsFromThePreviousPaint()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPage page = new(new Size(160, 100));
            Drawable surface = page.Host.Docked;
            SKRect frame = page.Host.Stage.Run().Bounds;
            Drawable.ICallback callbacks = Assert.IsType<Drawable.ICallback>(((ICallbackSource)surface).Callback, exactMatch: false);
            using Bitmap destination = new(surface.Size, PixelFormat.Format32bppRgba);
            using SKSurface source = Snapshots.Raster(new SKImageInfo(surface.Width, surface.Height));
            using ImageSource.Still bands = new(source.Captured(canvas => {
                using SKPaint blue = new() { Color = SKColors.Blue };
                canvas.Clear(SKColors.Red);
                canvas.DrawRect(SKRect.Create(0f, frame.MidY, frame.Width, frame.Height / 2f), blue);
            }));
            using ImageSource.Still replacement = new(source.Captured(static canvas => canvas.Clear(SKColors.Lime)));

            PresentedPane Paint(ImageSource image, SKRect damage, Option<PresentedPane> prior = default) {
                PresentedPane pane = page.Host.Pane(new Key.Ordinal(1), PanePlane.Docked, frame, new View.Image(image).Grown());
                PresentedPane next = pane with { Damage = prior.Map(held => (held.Painting, Seq(damage))) };
                page.Host.Present(next);
                using Graphics graphics = new(destination);
                graphics.Clear(Colors.Black);
                callbacks.OnPaint(surface, new PaintEventArgs(graphics, new RectangleF(damage.Left, damage.Top, damage.Width, damage.Height)));
                return next;
            }

            _ = Paint(replacement, SKRect.Create(frame.MidX - 10f, frame.MidY - 10f, 20f, 20f), Paint(bands, frame));
            using BitmapData pixels = destination.Lock();
            int x = surface.Width / 2;
            int y = surface.Height / 2;
            Assert.Equal(Colors.Red.ToArgb(), pixels.GetPixel(x, y - 16).ToArgb());
            Assert.Equal(Colors.Lime.ToArgb(), pixels.GetPixel(x, y).ToArgb());
            Assert.Equal(Colors.Blue.ToArgb(), pixels.GetPixel(x, y + 16).ToArgb());
        });

    [Fact(Timeout = 15000)]
    public async Task ChangingToolsCancelsBothVisibleRendersAndDropsTheQueuedFrame() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Channel<(Frame Frame, CancellationToken Lifetime)> started = Channel.CreateUnbounded<(Frame Frame, CancellationToken Lifetime)>();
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
        TaskCompletionSource replacing = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource replaced = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<SKColor> pending = new(TaskCreationOptions.RunContinuationsAsynchronously);
        static bool Shows(InterfaceSession<Sequence> session, SKColor color) {
            using SKImage drawn = session.Renderer().Bind(static still => still.Image()).Run();
            using SKPixmap pixels = drawn.PeekPixels();
            return Enumerable.Range(0, drawn.Height).Any(y => Enumerable.Range(0, drawn.Width)
                .Select(x => pixels.GetPixelColor(x, y))
                .Any(sample => Math.Abs(sample.Red - color.Red) < 15 && Math.Abs(sample.Green - color.Green) < 15 && Math.Abs(sample.Blue - color.Blue) < 15));
        }

        Interface<Sequence> declared = Film((frame, size) => (frame.Revision is 0
            ? IO.pure(SKColors.Magenta)
            : IO.liftAsync(env => {
                replacing.TrySetResult();
                return pending.Task.WaitAsync(env.Token);
            })).Map(color => Snapshots.Draw(new SKImageInfo(size.Width, size.Height), canvas => canvas.Clear(color))));
        await using RasterPage page = await RasterPage.ShownAsync(s_client);
        StateSource<Sequence> source = StateSource.Held(new Sequence([new(1)]));
        InterfaceSession<Sequence> film = await Application.Instance.InvokeAsync(() => {
            InterfaceSession<Sequence> session = page.Opened(declared, source, StateSource.Held(new SessionLayout(declared.Tools[0].Key)));
            Drawable surface = page.Host.Docked;
            surface.Paint += (_, _) => ignore(!replaced.Task.IsCompleted && (pending.Task.IsCompletedSuccessfully
                ? Shows(session, SKColors.Lime) && replaced.TrySetResult()
                : Shows(session, SKColors.Magenta) && originalPainted.TrySetResult()));
            surface.Invalidate();
            return session;
        });
        try {
            await originalPainted.Task.WaitAsync(token);
            await Application.Instance.InvokeAsync(() => source.Write(new Commit<Sequence>(nameof(Sequence.Frames), static _ => new Sequence([new(1, 1)]))).Run());
            await replacing.Task.WaitAsync(token);
            Assert.True(await Application.Instance.InvokeAsync(() => Shows(film, SKColors.Magenta)));

            pending.SetResult(SKColors.Lime);
            await replaced.Task.WaitAsync(token);
            Assert.False(await Application.Instance.InvokeAsync(() => Shows(film, SKColors.Magenta)));
        } finally {
            pending.TrySetCanceled(token);
        }
    }

    // --- [CAPTURE_AND_WINDOWS]

    [Fact]
    public Task ASecondaryReleaseLeavesThePrimaryDragCapturedAndEventsArriveInStageCoordinates()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPage page = new();
            page.Owner.ShowActivated = true;
            page.Show(new Size(100, 80));
            Drawable view = page.Host.Docked;
            page.Host.Present(page.Host.Pane(new Key.Ordinal(1u), PanePlane.Docked, SKRect.Create(17f, 29f, 30f, 20f)));
            Atom<Seq<InputEvent.Pointer>> primary = Atom(Seq<InputEvent.Pointer>());
            page.Host.Listen(signal => signal is InputEvent.Pointer pointer && pointer.Button == PointerButton.Primary
                ? primary.SwapIO(prior => prior.Add(pointer)).Map(static _ => true)
                : IO.pure(value: false)).Run();
            Control.ICallback callbacks = (Control.ICallback)((ICallbackSource)view).Callback;
            PointF press = new(21f, 36f);
#if WINDOWS
            MouseCapture.MovePointer(page.Owner, press);
#endif
            try {
                Assert.False(view.IsMouseCaptured);
                callbacks.OnMouseDown(view, new MouseEventArgs(MouseButtons.Primary, Keys.None, press));
                Assert.True(view.IsMouseCaptured);

                callbacks.OnMouseUp(view, new MouseEventArgs(MouseButtons.Alternate, Keys.None, new PointF(90f, 70f)));
                Assert.True(view.IsMouseCaptured);
                callbacks.OnMouseUp(view, new MouseEventArgs(MouseButtons.Primary, Keys.None, new PointF(90f, 70f)));

                Assert.All(primary.Value, static heard => Assert.True(heard.Pane.IsNone));
                Assert.Equal([(EditPhase.Begin, new SKPoint(21f, 36f)), (EditPhase.Commit, new SKPoint(90f, 70f))],
                    primary.Value.Map(static pointer => (pointer.Phase, pointer.At)));
                Assert.False(view.IsMouseCaptured);
            } finally {
                view.ReleaseMouseCapture();
            }
        });

    [Fact]
    public Task APopupNamesItsPaneAndPlacesTheEventWhereThePaneStands()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPage page = new(new Size(100, 80));
            Key pane = new Key.Ordinal(1u);
            page.Host.Present(page.Host.Pane(pane, PanePlane.Above, SKRect.Create(17f, 29f, 30f, 20f)));
            Drawable surface = Assert.IsType<Drawable>(page.Popup.Content);
            Atom<Seq<InputEvent>> hovers = Atom(Seq<InputEvent>());
            page.Host.Listen(signal => signal is InputEvent.Hover hover
                ? hovers.SwapIO(prior => prior.Add(hover)).Map(static _ => true)
                : IO.pure(value: false)).Run();

            ((Control.ICallback)((ICallbackSource)surface).Callback).OnMouseMove(surface, new MouseEventArgs(MouseButtons.None, Keys.None, new PointF(4f, 7f)));

            Assert.Equal(new InputEvent.Hover(new SKPoint(21f, 36f)) { Pane = pane }, Assert.Single(hovers.Value));
        });

    [Fact]
    public Task DisposingTheHostClosesAndReleasesTheWindowItOwns()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPage page = new(new Size(100, 80));
            page.Host.Present(page.Host.Pane(new Key.Ordinal(1u), PanePlane.Above, SKRect.Create(40f, 30f)));
            FloatingForm popup = page.Popup;
            Atom<int> closed = Atom(0);
            popup.Closed += (_, _) => closed.Swap(static count => count + 1);
            page.Owner.Content = null;

            page.Host.Dispose();

            Assert.Equal((1, true), (closed.Value, popup.IsDisposed));
            Assert.DoesNotContain(popup, Application.Instance.Windows);
        });

    [Fact]
    public Task AWindowPaneWithoutAnOwnerIsRefusedAndOpensWithTheNextPresentation()
        => Application.Instance.InvokeAsync(static () => {
            using RasterPage page = new();
            Presentation shown = new([page.Host.Pane(new Key.Ordinal(1u), PanePlane.Window, SKRect.Create(40f, 30f))]);
            Expect.FailedReason(page.Host.Present(shown).RunSafe(), SkiaReason.Refused);

            page.Show(new Size(100, 80));
            page.Host.Present(shown).Run();
            FloatingForm opened = page.Popup;
            page.Host.Present(Presentation.Empty).Run();

            Assert.DoesNotContain(opened, Application.Instance.Windows);
        });
}
