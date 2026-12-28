using System.ComponentModel;
using CoreAnimation;
using Metal;
using Rasm.Skia.Rendering;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class GraphiteDevice : IDisposable {
    internal sealed record FrameWork(
        ICAMetalDrawable Drawable,
        IMTLTexture Texture,
        SKImageInfo Format,
        Func<SKCanvas, Fin<Seq<ResourceLease>>> Record,
        Action OnSubmitted,
        Action<bool> OnCompleted);

    private static readonly Lock s_gate = new();
    private static readonly Atom<Option<GraphiteDevice>> s_shared = Atom(Option<GraphiteDevice>.None);
    private static readonly Atom<long> s_generations = Atom(0L);

    private readonly SKGraphiteContext _context;

    internal long Generation { get; }

    public IMTLDevice Device { get; }

    public IMTLCommandQueue Queue { get; }

    public SKGraphiteRecorder Recorder { get; }

    private GraphiteDevice(long generation, IMTLDevice device, IMTLCommandQueue queue, SKGraphiteContext context, SKGraphiteRecorder recorder)
        => (Generation, Device, Queue, _context, Recorder) = (generation, device, queue, context, recorder);

    public static Fin<GraphiteDevice> Shared {
        get {
            lock (s_gate) {
                s_shared.Value.Filter(static held => held._context.IsDeviceLost).Iter(static lost => lost.Dispose());
                return s_shared.Value.Match(Some: static held => held, None: static () => Created.RunSafe().Map(static made => ignore(s_shared.Swap(_ => Some(made))).Return(made)));
            }
        }
    }

    private static IO<GraphiteDevice> Created
        => (from present in IO.lift(static () => Fault.Unless(SKGraphiteContext.IsBackendAvailable(SKGraphiteBackend.Metal), SkiaReason.Missing, SKGraphiteBackend.Metal))
            from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(SkiaReason.Missing, nameof(MTLDevice.SystemDefault))))
            from queue in use(IO.lift(() => Optional(device.CreateCommandQueue()).ToFin(Fault.Of(SkiaReason.Refused, device.Name))))
            from context in use(IO.lift(() => {
                using SKGraphiteMtlBackendContext backend = new() { MtlDevice = device.Handle, MtlQueue = queue.Handle };
                return Optional(SKGraphiteContext.CreateMetal(backend)).ToFin(Fault.Of(SkiaReason.Refused, nameof(SKGraphiteContext.CreateMetal)));
            }))
            from images in use(static () => new SKGraphiteImageCache())
            from recorder in use(IO.lift(() => Optional(context.CreateRecorder(-1, images.FindOrCreate, images.Dispose))
                .ToFin(Fault.Of(SkiaReason.Refused, nameof(SKGraphiteContext.CreateRecorder)))))
            select new GraphiteDevice(s_generations.Swap(static current => current + 1L), device, queue, context, recorder)).BracketFail();

    private Fin<Unit> Live => Fault.Unless(Current && !_context.IsDeviceLost, SkiaReason.Missing, nameof(GraphiteDevice));

    public Fin<Unit> Draw(Seq<(IMTLTexture Texture, SKColorType Color, SKColorSpace? Space, Action<SKCanvas> Paint)> targets) {
        lock (s_gate)
            return Live.Bind(_ => targets.IsEmpty ? unit : Submitted(targets.FoldM(unit, (_, target) =>
                Recorded<Unit>(target.Texture, target.Color, target.Space, canvas => fun(() => target.Paint(canvas))())).As(), static _ => unit));
    }

    internal static void ReleaseSurface(IDisposable surface) {
        lock (s_gate)
            surface.Dispose();
    }

    internal Fin<Unit> Present(Seq<FrameWork> frames) {
        if (frames.IsEmpty) return unit;
        lock (s_gate) {
            try {
                return Live.Bind(_ => Try.lift(Fin<Unit> () => Presenting(frames)).Run());
            } finally {
                frames.Iter(static frame => frame.Drawable.Dispose());
            }
        }
    }

    private Fin<Unit> Presenting(Seq<FrameWork> frames) {
        using IMTLCommandBuffer? pending = Queue.CommandBuffer();
        return Optional(pending).ToFin(Fault.Of(SkiaReason.Refused, nameof(IMTLCommandQueue.CommandBuffer))).Bind(fence =>
            Submitted(frames.FoldM(Seq<ResourceLease>(), (leases, frame) => Recorded(frame.Texture, frame.Format.ColorType, frame.Format.ColorSpace, frame.Record)
                .Map(added => leases + added).MapFail(error => Released(leases).RunSafe().Match(Succ: _ => error, Fail: failed => error + failed))).As(),
                static leases => Released(leases).Run(), leases => {
                    frames.Iter(frame => fence.PresentDrawable(frame.Drawable));
                    fence.AddCompletedHandler(completed => {
                        bool failed = completed.Status is MTLCommandBufferStatus.Error;
                        AppKitPaneHost.Main.Post(() => Seq(
                            IO.lift(CheckAsyncWorkCompletion), Released(leases), frames.Map(frame => IO.lift(() => frame.OnCompleted(failed))).RunEvery()).RunEvery().Run());
                    });
                    fence.Commit();
                }).Map(_ => frames.Iter(static frame => frame.OnSubmitted())));
    }

    private static IO<Unit> Released(Seq<ResourceLease> leases) => leases.Map(static lease => IO.lift(lease.Dispose)).RunEvery();

    private bool Current => s_shared.Value.Exists(held => ReferenceEquals(held, this));

    private Fin<T> Recorded<T>(IMTLTexture texture, SKColorType color, SKColorSpace? space, Func<SKCanvas, Fin<T>> record)
        => Try.lift(() => {
            using SKGraphiteBackendTexture? backend = SKGraphiteBackendTexture.CreateMetal((int)texture.Width, (int)texture.Height, texture.Handle);
            using SKSurface? surface = backend is { } wrapped
                ? SKSurface.Create(Recorder, wrapped, color, space, props: null, () => GC.KeepAlive(texture))
                : null;
            return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, color)).Bind(held => record(held.Canvas));
        }).Run().MapFail(error => error.IsExpected ? error : Fault.Of(SkiaReason.Refused, color, inner: error));

    [Description("Sends what was recorded to the GPU. What a refused batch recorded is dropped, and what it holds is let go once the GPU has read it")]
    private Fin<Unit> Submitted<T>(Fin<T> drawn, Func<T, Unit> release, Action<T>? present = null)
        => Try.lift(Fin<Unit> () => {
            using SKGraphiteRecording? recording = Recorder.Snap();
            return drawn.Bind(_ => Optional(recording).ToFin(Fault.Of(SkiaReason.Refused, nameof(SKGraphiteRecorder.Snap))))
                .Bind(Fin<Unit> (snapped) => _context.InsertRecording(snapped) switch {
                    SKGraphiteInsertStatus.Success => unit,
                    var status => Fault.Of(SkiaReason.Refused, status),
                })
                .Bind(_ => Try.lift(Fin<Unit> () => Fault.Unless(_context.Submit() && !_context.IsDeviceLost, SkiaReason.Refused, Device.Name)
                    .Map(_ => drawn.Iter(held => present?.Invoke(held)))).Run().MapFail(Drained));
        }).Run().MapFail(error => drawn.Iter(held => release(held)).Return(error));

    private Error Drained(Error error)
        => Try.lift(() => _context.Submit(new SKGraphiteSubmitInfo { Sync = true })).Run()
            .Match(Succ: _ => error, Fail: failed => error + failed);

    public void CheckAsyncWorkCompletion() {
        lock (s_gate)
            if (Current) _context.CheckAsyncWorkCompletion();
    }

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
