using System.Collections.Concurrent;
using System.Reactive.Concurrency;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class CanvasHost(HostAppearance appearance, TimeProvider clock) : IPaneHost {
    private readonly int _thread = Environment.CurrentManagedThreadId;
    private readonly SynchronizationContextScheduler? _scheduler = SynchronizationContext.Current is { } context ? new(context) : null;
    private readonly ConcurrentQueue<Action> _posted = new();
    private readonly CancellationTokenSource _prefetching = new();
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private HostAppearance _appearance = appearance;
    private Stage _stage = new(SKRect.Empty, 1f);
    private Option<(HostRequest.Drag Held, SKPoint At)> _dragged;
    private SKSurfaceProperties? _ownedProperties;
    private PaneRenderer? _renderer;
    private ResourceLease? _drawn;
    private bool _drawing;
    private volatile bool _disposed;

    public Presentation Shown { get; private set; } = Presentation.Empty;

    public Action<Presentation> Presented { get; init; } = static _ => { };
    public Action Invalidated { get; init; } = static () => { };
    public Action<Error> Faulted { get; init; } = static _ => { };
    public Func<HostRequest, IO<Unit>> Requested { get; init; } = static _ => unitIO;
    public bool DragsInside { get; init; } = true;
    public PaintDevice Device { get; init; } = new PaintDevice.Raster();
    public SKImageInfo Format { get; init; } = new(0, 0, SKImageInfo.PlatformColorType, SKAlphaType.Premul);
    public SKSurfaceProperties Properties { get => field ?? (_ownedProperties ??= new(SKPixelGeometry.Unknown)); init; }
    public RenderCachePolicy Cache { get; init; } = RenderCachePolicy.Default;

    public bool Dragging => _dragged.IsSome;
    public IO<Stage> Stage => IO.lift(() => _stage);
    public IO<HostAppearance> Appearance => IO.lift(() => _appearance);

    private PaneRenderer Renderer => _renderer ??= new PaneRenderer(Device, Format, Properties, Cache);

    private Seq<PresentedPane> Layers
        => Shown.Panes.Filter(pane => _stage.Detached(pane.Region).IsNone)
            + _dragged.Bind(static drag => drag.Held.Preview.Map(preview => new PresentedPane(drag.Held.Pane, PanePlane.Above,
                SKRect.Create(drag.At - new SKPoint(preview.Bounds.MidX, preview.Bounds.MidY), preview.Bounds.Size), preview))).ToSeq();

    private HostThread Thread => field ??= new HostThread(() => Environment.CurrentManagedThreadId == _thread, Post) { Stopping = _prefetching.Token };

    private IO<bool> Sent(HostSignal signal) => IO.lift(() => _answer).Bind(answer => answer(signal));

    private void Post(Action work) {
        if (_disposed) return;
        if (_scheduler is { } scheduler) {
            _ = scheduler.Schedule(() => {
                if (!_disposed) work();
            });
            return;
        }

        _posted.Enqueue(work);
        if (_disposed) _posted.Clear();
        else Invalidated();
    }

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => { _answer = answer; });

    public IO<bool> Send(HostSignal signal)
        => signal switch {
            InputEvent input => IO.lift(() => Routed(input)).Bind(routed => Sent(routed.Event).Map(taken => taken || routed.Dropping)),
            Stage stage => IO.lift(() => {
                if (stage.Phase != StagePhase.Active) _dragged = None;
                return Interlocked.Exchange(ref _stage, stage) != stage;
            }).Bind(changed => changed ? Sent(stage) : IO.pure(value: false)),
            HostAppearance look => IO.lift(() => { _appearance = look; }).Bind(_ => Sent(look)),
            NodaTime.Duration or Option<Spot> => Sent(signal),
            null => IO.pure(value: false),
        };

    public IO<Unit> Request(HostRequest request)
        => request is HostRequest.Drag drag && DragsInside
            ? IO.lift(() => { _dragged = Shown.Find(drag.Pane).Map(pane => (drag, pane.Staged(drag.At))); })
            : Requested(request);

    private (InputEvent Event, bool Dropping) Routed(InputEvent input)
        => _dragged.Bind(drag => Dropping(drag.Held, input)).Match(
            Some: drop => {
                _dragged = drop.Phase == EditPhase.Commit || drop.Phase == EditPhase.Cancel ? None : _dragged.Map(drag => drag with { At = drop.At });
                return (Event: drop, Dropping: true);
            },
            None: () => {
                if (input is InputEvent.Unfocused or InputEvent.Closed || (input is InputEvent.Pointer pointer && pointer.Phase == EditPhase.Begin)) _dragged = None;
                return (Event: input, Dropping: false);
            });

    private static Option<InputEvent.Drop> Dropping(HostRequest.Drag drag, InputEvent input)
        => input switch {
            InputEvent.Pointer pointer when pointer.Phase != EditPhase.Begin => Some(new InputEvent.Drop(pointer.Phase, pointer.At, drag.Transfer) { Modifiers = pointer.Modifiers }),
            InputEvent.Pressed { Key.Canonical: var key } pressed when key is ConsoleKey.Escape => Some(new InputEvent.Drop(EditPhase.Cancel, SKPoint.Empty, drag.Transfer) { Modifiers = pressed.Modifiers }),
            InputEvent.Located or InputEvent.Hover or InputEvent.Pressed or InputEvent.Released or InputEvent.TextInput or InputEvent.Unfocused or InputEvent.Closed or InputEvent.Perform or InputEvent.Act => None,
        };

    // --- [DRAWING]

    public IO<Unit> Draw(SKCanvas canvas, Option<SKImage> behind = default)
        => IO.lift(() => {
            _drawing = true;
            while (_posted.TryDequeue(out Action? work)) work();
            return Shown.Animates;
        }).Bind(animates => when(animates, Sent(clock.GetElapsedTime(0L).ToDuration()).Map(static _ => unit)).As())
            .Bind(_ => _disposed ? unitIO : Renderer.Render(canvas, Layers, _stage.Bounds, behind)
                .Bind(lease => IO.lift(() => (_disposed ? lease : Interlocked.Exchange(ref _drawn, lease))?.Dispose())))
            .Ensuring(IO.lift(() => {
                _drawing = false;
                if (Shown.Animates) Invalidated();
            }));

    public IO<Unit> Present(Presentation next)
        => IO.lift(() => {
            if (_disposed) return;
            Seq<Painting> fresh = next.Panes.Filter(pane => !Shown.Find(pane.Key).Exists(held => ReferenceEquals(held.Painting, pane.Painting))).Map(static pane => pane.Painting).Strict();
            Shown = next;
            _dragged = _dragged.Filter(drag => next.Find(drag.Held.Pane).IsSome);
            Presented(next);
            if (_disposed) return;
            fresh.Iter(painting => Renderer.Prefetch(painting, _stage.Scale, () => Post(Invalidated), Faulted, _prefetching.Token));
            if (!_drawing) Invalidated();
        });

    // --- [DISPATCH]

    public IO<T> Invoke<T>(IO<T> work) => IO.liftVAsync(env => Thread.RunAsync(() => work.RunAsync(env)));

    // --- [CLEANUP]

    public void Dispose() {
        if (_disposed) return;
        _disposed = true;
        _posted.Clear();
        _dragged = None;
        _answer = static _ => IO.pure(value: false);
        Shown = Presentation.Empty;
        Disposables.DisposeAll([_prefetching.Cancel, _prefetching.Dispose, () => _drawn?.Dispose(), () => _renderer?.Dispose(), () => _ownedProperties?.Dispose()]);
    }
}
