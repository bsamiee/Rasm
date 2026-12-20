using System.Runtime.Versioning;
using CoreAnimation;
using Metal;
using Rasm.Skia;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class GraphiteDevice : IDisposable {

    // --- [MODELS]

    internal sealed record FrameWork(
        ICAMetalDrawable Drawable,
        SKColorType Color,
        SKColorSpace? Space,
        Func<SKCanvas, Fin<Seq<ResourceLease>>> Record,
        Action OnSubmitted,
        Action<bool> OnCompleted);

    // --- [STATE]

    private static readonly Lock s_gate = new();
    private static readonly Atom<Option<GraphiteDevice>> s_shared = Atom(Option<GraphiteDevice>.None);
    private static readonly Atom<long> s_generations = Atom(0L);

    private readonly SKGraphiteContext _context;

    private GraphiteDevice(long generation, IMTLDevice device, IMTLCommandQueue queue, SKGraphiteContext context, SKGraphiteRecorder recorder)
        => (Generation, Device, Queue, _context, Recorder) = (generation, device, queue, context, recorder);

    internal long Generation { get; }

    public IMTLDevice Device { get; }

    public IMTLCommandQueue Queue { get; }

    public SKGraphiteRecorder Recorder { get; }

    public static Fin<GraphiteDevice> Shared {
        get {
            lock (s_gate) {
                return s_shared.Value.Filter(static held => !held._context.IsDeviceLost).Match(
                    Some: static held => held,
                    None: static () => {
                        s_shared.Value.Iter(static lost => lost.Dispose());
                        return (from _ in Fault.Unless(SKGraphiteContext.IsBackendAvailable(SKGraphiteBackend.Metal), SkiaReason.Missing, SKGraphiteBackend.Metal)
                                from device in Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(SkiaReason.Missing, nameof(MTLDevice.SystemDefault)))
                                from queue in Optional(device.CreateCommandQueue()).ToFin(Fault.Of(SkiaReason.Refused, device.Name))
                                from context in Try.lift(() => {
                                    using SKGraphiteMtlBackendContext backend = new() { MtlDevice = device.Handle, MtlQueue = queue.Handle };
                                    return Optional(SKGraphiteContext.CreateMetal(backend));
                                }).Run().Bind(static found => found.ToFin(Fault.Of(SkiaReason.Refused, nameof(SKGraphiteContext.CreateMetal))))
                                    .MapFail(error => fun(queue.Dispose)().Return(error))
                                let images = new SKGraphiteImageCache()
                                from recorder in Try.lift(() => Optional(context.CreateRecorder(-1, images.FindOrCreate, images.Dispose))).Run()
                                    .Bind(static found => found.ToFin(Fault.Of(SkiaReason.Refused, nameof(SKGraphiteContext.CreateRecorder))))
                                    .MapFail(error => Seq<IDisposable>(images, context, queue).Iter(static held => held.Dispose()).Return(error))
                                let generation = s_generations.Swap(static current => current + 1L)
                                select new GraphiteDevice(generation, device, queue, context, recorder))
                            .Map(static made => {
                                _ = s_shared.Swap(_ => Some(made));
                                return made;
                            });
                    });
            }
        }
    }

    // --- [DRAWING]

    public Fin<Unit> Draw(Seq<(IMTLTexture Texture, SKColorType Color, SKColorSpace? Space, Action<SKCanvas> Paint)> targets) {
        lock (s_gate) {
            return (Current && !_context.IsDeviceLost, targets.IsEmpty) switch {
                (false, _) => Fault.Of(SkiaReason.Missing, nameof(GraphiteDevice)),
                (true, true) => unit,
                (true, false) => Snapped(targets.FoldM(unit, (_, target) =>
                    Recorded<Unit>(target.Texture, target.Color, target.Space, canvas => fun(() => target.Paint(canvas))())).As(),
                    (_, recording) => Inserted(recording).Bind(_ => Submit())),
            };
        }
    }

    internal static void ReleaseSurface(IDisposable surface) {
        lock (s_gate)
            surface.Dispose();
    }

    internal Fin<Unit> Present(Seq<FrameWork> frames) {
        if (frames.IsEmpty) return unit;
        lock (s_gate) {
            try {
                return Current && !_context.IsDeviceLost
                    ? Try.lift(Fin<Unit> () => Presenting(frames)).Run()
                    : Fault.Of(SkiaReason.Missing, nameof(GraphiteDevice));
            } finally {
                frames.Iter(static frame => frame.Drawable.Dispose());
            }
        }
    }

    private Fin<Unit> Presenting(Seq<FrameWork> frames) {
        using IMTLCommandBuffer? pending = Queue.CommandBuffer();
        return Optional(pending).ToFin(Fault.Of(SkiaReason.Refused, nameof(IMTLCommandQueue.CommandBuffer))).Bind(buffer => {
            frames.Iter(frame => buffer.PresentDrawable(frame.Drawable));
            return Snapped(frames.FoldM(Seq<ResourceLease>(), (leases, frame) => Recorded(frame.Drawable.Texture, frame.Color, frame.Space, frame.Record)
                .Map(added => leases + added).MapFail(error => Released(leases, error))).As(),
                (leases, recording) => PresentRecorded(buffer, frames, leases, recording),
                static leases => leases.Iter(static lease => lease.Dispose()));
        });
    }

    private Fin<Unit> PresentRecorded(IMTLCommandBuffer fence, Seq<FrameWork> frames, Seq<ResourceLease> leases, SKGraphiteRecording? recording) {
        bool submitted = false;
        bool fenced = false;
        try {
            fence.AddCompletedHandler(completed => {
                bool failed = completed.Status is MTLCommandBufferStatus.Error;
                _ = PaneHost.PostMain(() => {
                    try {
                        CheckAsyncWorkCompletion();
                    } finally {
                        try {
                            leases.Iter(static lease => lease.Dispose());
                        } finally {
                            frames.Iter(frame => frame.OnCompleted(failed));
                        }
                    }
                });
            });
            Fin<Unit> inserted = Inserted(recording);
            if (inserted.IsFail) return inserted;
            submitted = true;
            Fin<Unit> accepted = Submit();
            if (accepted.IsFail) return accepted;
            fence.Commit();
            fenced = true;
            return frames.Iter(static frame => frame.OnSubmitted());
        } finally {
            if (!fenced) {
                try {
                    if (submitted) _ = _context.Submit(new SKGraphiteSubmitInfo { Sync = true });
                } finally {
                    leases.Iter(static lease => lease.Dispose());
                }
            }
        }
    }

    private static Error Released(Seq<ResourceLease> leases, Error error) => leases.Iter(static lease => lease.Dispose()).Return(error);

    private bool Current => s_shared.Value.Exists(held => ReferenceEquals(held, this));

    private Fin<T> Recorded<T>(IMTLTexture texture, SKColorType color, SKColorSpace? space, Func<SKCanvas, Fin<T>> record)
        => Try.lift(() => {
            using SKGraphiteBackendTexture? backend = SKGraphiteBackendTexture.CreateMetal((int)texture.Width, (int)texture.Height, texture.Handle);
            using SKSurface? surface = backend is { } wrapped
                ? SKSurface.Create(Recorder, wrapped, color, space, props: null, () => GC.KeepAlive(texture))
                : null;
            return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, color)).Bind(held => record(held.Canvas));
        }).Run().MapFail(error => error.IsExpected ? error : Fault.Of(SkiaReason.Refused, color, inner: error));

    private Fin<Unit> Snapped<T>(Fin<T> drawn, Func<T, SKGraphiteRecording?, Fin<Unit>> submit, Action<T>? rejected = null)
        => Try.lift(() => Optional(Recorder.Snap())).Run().Match<Fin<Unit>>(
            Succ: snapped => {
                using SKGraphiteRecording? recording = snapped.ValueUnsafe();
                return drawn.Bind(held => submit(held, recording));
            },
            Fail: error => drawn.Match<Fin<Unit>>(Succ: held => {
                rejected?.Invoke(held);
                return error;
            }, Fail: previous => previous + error));

    private Fin<Unit> Inserted(SKGraphiteRecording? recording)
        => Optional(recording).ToFin(Fault.Of(SkiaReason.Refused, nameof(SKGraphiteRecorder.Snap)))
            .Bind(Fin<Unit> (snapped) => _context.InsertRecording(snapped) switch {
                SKGraphiteInsertStatus.Success => unit,
                var status => Fault.Of(SkiaReason.Refused, status),
            });

    private Fin<Unit> Submit()
        => Fault.Unless(_context.Submit() && !_context.IsDeviceLost, SkiaReason.Refused, Device.Name);

    public void CheckAsyncWorkCompletion() {
        lock (s_gate)
            if (Current) _context.CheckAsyncWorkCompletion();
    }

    // --- [RELEASE]

    public void Dispose() {
        lock (s_gate) {
            if (!Current) return;
            _ = s_shared.Swap(static _ => None);
            Recorder.Dispose();
            _context.Dispose();
            Queue.Dispose();
        }
    }
}
