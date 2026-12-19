using System.Runtime.Versioning;
using CoreAnimation;
using Metal;
using Rasm.UI.Rendering;
using SkiaSharp;

namespace Rasm.UI.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class GraphiteDevice : IDisposable {

    // --- [MODELS]

    internal readonly record struct BackingKey(long DeviceGeneration, int Width, int Height, SKColorType Color, string SpaceName, bool Extended, bool NativeBackdrop);

    internal sealed class SceneBacking(BackingKey key, SKSurface surface) : IDisposable {
        private Option<SKSurface> _surface = Some(surface);
        private bool _initialized;

        internal BackingKey Key { get; } = key;

        internal bool Initialized => _initialized;

        internal Option<SKSurface> Surface => _surface;

        internal Unit MarkInitialized() {
            _initialized = true;
            return unit;
        }

        internal Unit Reset() {
            _initialized = false;
            return unit;
        }

        public void Dispose() {
            Option<SKSurface> held = _surface;
            _surface = None;
            _initialized = false;
            held.Iter(static surface => surface.Dispose());
        }
    }

    internal sealed record FrameWork(
        ICAMetalDrawable Drawable,
        SKColorType Color,
        SKColorSpace? Space,
        Func<GraphiteDevice, SKCanvas, Fin<Seq<ResourceLease>>> Record,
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
                        return (from _ in Fault.Unless(SKGraphiteContext.IsBackendAvailable(SKGraphiteBackend.Metal), UIReason.Missing, SKGraphiteBackend.Metal)
                                from device in Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(UIReason.Missing, nameof(MTLDevice.SystemDefault)))
                                from queue in Optional(device.CreateCommandQueue()).ToFin(Fault.Of(UIReason.Refused, device.Name))
                                from context in Try.lift(() => {
                                    using SKGraphiteMtlBackendContext backend = new() { MtlDevice = device.Handle, MtlQueue = queue.Handle };
                                    return Optional(SKGraphiteContext.CreateMetal(backend));
                                }).Run().Bind(static found => found.ToFin(Fault.Of(UIReason.Refused, nameof(SKGraphiteContext.CreateMetal))))
                                    .MapFail(error => fun(queue.Dispose)().Return(error))
                                let images = new SKGraphiteImageCache()
                                from recorder in Try.lift(() => Optional(context.CreateRecorder(-1, images.FindOrCreate, images.Dispose))).Run()
                                    .Bind(static found => found.ToFin(Fault.Of(UIReason.Refused, nameof(SKGraphiteContext.CreateRecorder))))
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
                (false, _) => Fault.Of(UIReason.Missing, nameof(GraphiteDevice)),
                (true, true) => unit,
                (true, false) => Submitted(targets.FoldM(unit, (_, target) =>
                    Recorded<Unit>(target.Texture, target.Color, target.Space, canvas => fun(() => target.Paint(canvas))())).As()),
            };
        }
    }

    internal Fin<SceneBacking> AcquireBacking(Option<SceneBacking> prior, BackingKey key, SKColorSpace? space)
        => prior.Filter(held => held.Key == key && held.Surface.IsSome).Match(
            Some: static held => FinSucc(held),
            None: () => {
                prior.Iter(static held => held.Dispose());
                return Try.lift(() => Optional(SKSurface.Create(Recorder, new SKImageInfo(key.Width, key.Height, key.Color, SKAlphaType.Premul, space))))
                    .Run()
                    .Bind(found => found.ToFin(Fault.Of(UIReason.Refused, key)))
                    .Map(surface => new SceneBacking(key, surface));
            });

    internal static Unit ReleaseBacking(Option<SceneBacking> backing) {
        if (backing.IsNone) return unit;
        lock (s_gate) {
            backing.Iter(static held => held.Dispose());
        }

        return unit;
    }

    internal Fin<Unit> Present(Seq<FrameWork> frames) {
        if (frames.IsEmpty) return unit;
        lock (s_gate) {
            try {
                return Current && !_context.IsDeviceLost
                    ? Presenting(frames)
                    : Fault.Of(UIReason.Missing, nameof(GraphiteDevice));
            } finally {
                frames.Iter(static frame => frame.Drawable.Dispose());
            }
        }
    }

    private Fin<Unit> Presenting(Seq<FrameWork> frames) {
        using IMTLCommandBuffer? pending = Queue.CommandBuffer();
        return from buffer in Optional(pending).ToFin(Fault.Of(UIReason.Refused, nameof(IMTLCommandQueue.CommandBuffer)))
               let scheduled = frames.Iter(frame => buffer.PresentDrawable(frame.Drawable))
               from recorded in Submitted(frames.FoldM(Seq<ResourceLease>(), (leases, frame) =>
                   Recorded(frame.Drawable.Texture, frame.Color, frame.Space, canvas => frame.Record(this, canvas))
                       .Map(added => leases + added)
                       .MapFail(error => Released(leases, error))).As(), leases => leases.Iter(static lease => lease.Dispose()))
               select Queued(buffer, frames, recorded);
    }

    private Unit Queued(IMTLCommandBuffer buffer, Seq<FrameWork> frames, Seq<ResourceLease> leases) {
        buffer.AddCompletedHandler(completed => {
            bool failed = completed.Status is MTLCommandBufferStatus.Error;
            _ = PaneHost.PostMain(() => {
                CheckAsyncWorkCompletion();
                leases.Iter(static lease => lease.Dispose());
                frames.Iter(frame => frame.OnCompleted(failed));
            });
        });
        buffer.Commit();
        return frames.Iter(static frame => frame.OnSubmitted());
    }

    private static Error Released(Seq<ResourceLease> leases, Error error) => leases.Iter(static lease => lease.Dispose()).Return(error);

    private bool Current => s_shared.Value.Exists(held => ReferenceEquals(held, this));

    private Fin<T> Recorded<T>(IMTLTexture texture, SKColorType color, SKColorSpace? space, Func<SKCanvas, Fin<T>> record)
        => Try.lift(() => {
            using SKGraphiteBackendTexture? backend = SKGraphiteBackendTexture.CreateMetal((int)texture.Width, (int)texture.Height, texture.Handle);
            using SKSurface? surface = backend is { } wrapped
                ? SKSurface.Create(Recorder, wrapped, color, space, props: null, () => GC.KeepAlive(texture))
                : null;
            return Optional(surface).ToFin(Fault.Of(UIReason.Refused, color)).Bind(held => record(held.Canvas));
        }).Run().MapFail(error => error.IsExpected ? error : Fault.Of(UIReason.Refused, color, inner: error));

    private Fin<T> Submitted<T>(Fin<T> painted, Action<T>? release = null) {
        using SKGraphiteRecording? recording = Recorder.Snap();
        return painted.Bind(held => Optional(recording).ToFin(Fault.Of(UIReason.Refused, nameof(SKGraphiteRecorder.Snap)))
            .Bind(snapped => _context.InsertRecording(snapped) switch {
                SKGraphiteInsertStatus.Success => Try.lift(() => {
                    bool submitted = _context.Submit();
                    _context.CheckAsyncWorkCompletion();
                    return submitted && !_context.IsDeviceLost;
                }).Run().Bind(accepted => Fault.Unless(accepted, UIReason.Refused, Device.Name)),
                var status => Fault.Of(UIReason.Refused, status),
            })
            .Map(_ => held)
            .MapFail(error => {
                release?.Invoke(held);
                return error;
            }));
    }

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
