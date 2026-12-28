using System.Collections.Concurrent;
using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Puts an interface on a canvas that is drawn already. Send it a Stage before the first Draw, with a Panel where Tab leaves at the last stop, or a Window where the canvas fills one")]
public sealed class CanvasHost(HostAppearance appearance, TimeProvider clock) : IPaneHost {
    private readonly int _thread = Environment.CurrentManagedThreadId;
    private readonly SynchronizationContext? _context = SynchronizationContext.Current;
    private readonly ConcurrentQueue<Action> _posted = new();
    private readonly CancellationTokenSource _prefetching = new();
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private HostAppearance _appearance = appearance;
    private Stage _stage = new(SKRect.Empty, 1f);
    private Option<(HostRequest.Drag Held, SKPoint At)> _dragged;
    private PaneRenderer? _renderer;
    private ResourceLease? _drawn;
    private bool _drawing;
    private bool _disposed;

    [Description("What stands on the canvas, with the cursor to show and the text field that has the keyboard")]
    public Presentation Shown { get; private set; } = Presentation.Empty;

    public bool Dragging => _dragged.IsSome;

    [Description("Runs each time something new stands on the canvas, for its cursor and the text input of its system")]
    public Action<Presentation> Presented { get; init; } = static _ => { };
    [Description("Asks for the next Draw")]
    public Action Invalidated { get; init; } = static () => { };
    public Action<Error> Faulted { get; init; } = static _ => { };
    [Description("Does what a canvas cannot: copy, paste, choose a file, speak and tap")]
    public Func<HostRequest, IO<Unit>> Requested { get; init; } = static _ => unitIO;
    [Description("Keeps a drag among the panes. Without it Requested gets the drag")]
    public bool DragsInside { get; init; } = true;
    public PaintDevice Device { get; init; } = new PaintDevice.Raster();
    public SKImageInfo Format { get; init; } = new(0, 0, SKImageInfo.PlatformColorType, SKAlphaType.Premul);
    public SKSurfaceProperties Properties { get; init; } = new(SKPixelGeometry.Unknown);

    private PaneRenderer Renderer => _renderer ??= new PaneRenderer(Device, Format, Properties);

    // --- [SIGNALS]

    public IO<Stage> Stage => IO.lift(() => _stage);

    public IO<HostAppearance> Appearance => IO.lift(() => _appearance);

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => { _answer = answer; });

    private IO<bool> Sent(HostSignal signal) => IO.lift(() => _answer).Bind(answer => answer(signal));

    [Description("Tells the panes of an input, a new size or scale, or a new look. The answer tells whether they took the input")]
    public IO<bool> Send(HostSignal signal)
        => signal switch {
            InputEvent input => IO.lift(() => Routed(input)).Bind(routed => Sent(routed.Event).Map(taken => taken || routed.Dropping)),
            Stage stage => IO.lift(() => Interlocked.Exchange(ref _stage, stage) != stage).Bind(changed => changed ? Sent(stage) : IO.pure(value: false)),
            HostAppearance look => IO.lift(() => { _appearance = look; }).Bind(_ => Sent(look)),
            NodaTime.Duration or Option<Spot> => Sent(signal),
            null => IO.pure(value: false),
        };

    private (InputEvent Event, bool Dropping) Routed(InputEvent input)
        => _dragged.Bind(drag => Dropping(drag.Held, input)).Match(
            Some: drop => {
                _dragged = drop.Phase == EditPhase.Commit || drop.Phase == EditPhase.Cancel ? None : _dragged.Map(drag => drag with { At = drop.At });
                return (Event: (InputEvent)drop, Dropping: true);
            },
            None: () => (Event: input, Dropping: false));

    private static Option<InputEvent.Drop> Dropping(HostRequest.Drag drag, InputEvent input)
        => input switch {
            InputEvent.Pointer pointer when pointer.Phase != EditPhase.Begin => Some(new InputEvent.Drop(pointer.Phase, pointer.At, drag.Transfer) { Modifiers = pointer.Modifiers }),
            InputEvent.Pressed { Key.Canonical: var key } pressed when key is ConsoleKey.Escape => Some(new InputEvent.Drop(EditPhase.Cancel, SKPoint.Empty, drag.Transfer) { Modifiers = pressed.Modifiers }),
            _ => None,
        };

    public IO<Unit> Request(HostRequest request)
        => request is HostRequest.Drag drag && DragsInside
            ? IO.lift(() => { _dragged = Shown.Find(drag.Pane).Map(pane => (drag, pane.Staged(drag.At))); })
            : Requested(request);

    // --- [DRAWING]

    [Description("Draws the panes at the origin of the canvas, on the picture behind them that glass and blur sample")]
    public IO<Unit> Draw(SKCanvas canvas, Option<SKImage> behind = default)
        => IO.lift(() => {
            _drawing = true;
            while (_posted.TryDequeue(out Action? work)) work();
            return Shown.Animates;
        }).Bind(animates => when(animates, Sent(clock.GetElapsedTime(0L).ToDuration()).Map(static _ => unit)).As())
            .Bind(_ => Renderer.Render(canvas, Layers, _stage.Bounds, behind))
            .Bind(lease => IO.lift(() => {
                _drawn?.Dispose();
                _drawn = lease;
            }))
            .Ensuring(IO.lift(() => {
                _drawing = false;
                if (Shown.Animates) Invalidated();
            }));

    private Seq<PresentedPane> Layers
        => Shown.Panes.Filter(pane => _stage.Detached(pane.Region).IsNone)
            + _dragged.Bind(static drag => drag.Held.Preview.Map(preview => new PresentedPane(drag.Held.Pane, PanePlane.Above,
                SKRect.Create(drag.At - new SKPoint(preview.Bounds.MidX, preview.Bounds.MidY), preview.Bounds.Size), preview))).ToSeq();

    public IO<Unit> Present(Presentation next)
        => IO.lift(() => {
            Seq<Painting> fresh = next.Panes.Filter(pane => !Shown.Find(pane.Key).Exists(held => ReferenceEquals(held.Painting, pane.Painting))).Map(static pane => pane.Painting).Strict();
            Shown = next;
            _dragged = _dragged.Filter(drag => next.Find(drag.Held.Pane).IsSome);
            Presented(next);
            if (_disposed) return;
            fresh.Iter(painting => Renderer.Prefetch(painting, _stage.Scale, () => Post(Invalidated), Faulted, _prefetching.Token));
            if (!_drawing) Invalidated();
        });

    // --- [DISPATCH]

    public IO<T> Invoke<T>(IO<T> work) => IO.liftVAsync(env => Environment.CurrentManagedThreadId == _thread ? work.RunAsync(env) : PostedAsync(work, env));

    private async ValueTask<T> PostedAsync<T>(IO<T> work, EnvIO env) {
        TaskCompletionSource<Task<T>> started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Post(() => started.SetResult(StartedAsync()));
        return await (await started.Task.ConfigureAwait(false)).ConfigureAwait(false);

        async Task<T> StartedAsync() => await work.RunAsync(env).ConfigureAwait(true);
    }

    private void Post(Action work) {
        if (_context is { } context) {
            context.Post(static state => ((Action)state!)(), work);
            return;
        }

        _posted.Enqueue(work);
        Invalidated();
    }

    public void Dispose() {
        if (_disposed) return;
        _disposed = true;
        _prefetching.Cancel();
        _prefetching.Dispose();
        _drawn?.Dispose();
        _renderer?.Dispose();
    }
}
