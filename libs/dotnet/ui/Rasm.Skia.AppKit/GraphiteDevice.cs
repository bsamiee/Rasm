using System.Reactive.Disposables;
using CoreAnimation;
using CoreFoundation;
using Foundation;
using Metal;
using Rasm.Skia.Hosting;
using Rasm.Skia.Rendering;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class GraphiteDevice : IDisposable {
    internal sealed record Frame(
        AppKitPaneLayer Layer,
        ICAMetalDrawable Drawable,
        IMTLTexture Texture,
        SKImageInfo Format,
        IDisposable Snapshot,
        Func<SKCanvas, Fin<ResourceLease>> Record);

    private static readonly Lock s_gate = new();
    private static readonly Atom<Option<GraphiteDevice>> s_shared = Atom(Option<GraphiteDevice>.None);

    private readonly SKGraphiteContext _context;
    private readonly RefCountDisposable _generation;

    internal PaintDevice.Graphite Paint { get; }
    public IMTLDevice Device { get; }
    public IMTLCommandQueue Queue { get; }
    public SKGraphiteRecorder Recorder { get; }

    private GraphiteDevice(IMTLDevice device, IMTLCommandQueue queue, SKGraphiteContext context, SKGraphiteRecorder recorder) {
        (Device, Queue, _context, Recorder, Paint) = (device, queue, context, recorder, new PaintDevice.Graphite(recorder));
        _generation = new(Disposable.Create(() => {
            lock (s_gate)
                _ = Seq(IO.lift(recorder.Dispose), IO.lift(context.Dispose), IO.lift(queue.Dispose)).RunEvery().Run();
        }));
    }

    public static Fin<GraphiteDevice> Shared {
        get {
            lock (s_gate) return Try.lift(Fin<GraphiteDevice> () => {
                s_shared.Value.Filter(static held => held._context.IsDeviceLost).Iter(static lost => lost.Dispose());
                return s_shared.Value.Match(Some: static held => held,
                    None: static () => Created.RunSafe().Map(static made => ignore(s_shared.Swap(_ => made)).Return(made)));
            }).Run();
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
            select new GraphiteDevice(device, queue, context, recorder)).BracketFail();

    private Fin<Unit> Available => Fault.Unless(s_shared.Value == Some(this) && !_context.IsDeviceLost, SkiaReason.Missing, nameof(GraphiteDevice));

    internal static Fin<GraphiteDevice> For(SKGraphiteRecorder recorder) {
        lock (s_gate) return s_shared.Value.Filter(held => ReferenceEquals(held.Recorder, recorder)).ToFin(Fault.Of(SkiaReason.Unfit, nameof(SKGraphiteRecorder)));
    }

    internal static IMTLCommandBuffer? Commands(IMTLDevice device) {
        lock (s_gate) return s_shared.Value.Filter(held => held.Device.Handle == device.Handle && !held._context.IsDeviceLost)
            .Match(Some: static held => held.Queue.CommandBuffer(), None: () => {
                using IMTLCommandQueue? queue = device.CreateCommandQueue();
                return queue?.CommandBuffer();
            });
    }

    internal Fin<T> Recording<T>(Func<Fin<T>> record) {
        lock (s_gate) return Try.lift(() => {
            using IDisposable active = _generation.GetDisposable();
            return Available.Bind(_ => record());
        }).Run();
    }

    private Fin<Unit> Batch(Func<Fin<Unit>> submit)
        => Fault.Unless(!s_gate.IsHeldByCurrentThread, SkiaReason.Refused, nameof(SKGraphiteRecorder)).Bind(_ => Recording(submit));

    public Fin<Unit> Draw(Seq<(IMTLTexture Texture, SKColorType Color, SKColorSpace? Space, Action<SKCanvas> Paint)> targets)
        => Batch(() => targets.IsEmpty ? unit : Submitted(() => targets.FoldM(unit, (_, target) =>
            Recorded<Unit>(target.Texture, target.Color, target.Space, canvas => fun(() => target.Paint(canvas))())).As().Map(static _ => Seq<ResourceLease>()),
            [], static result => ignore(HostFaults.Observed(result, nameof(Draw), None))));

    public void CheckAsyncWorkCompletion() {
        lock (s_gate) {
            using IDisposable active = _generation.GetDisposable();
            if (!ReferenceEquals(active, Disposable.Empty)) _context.CheckAsyncWorkCompletion();
        }
    }

    internal static IDisposable Owned(Option<GraphiteDevice> device, IDisposable resource)
        => device.Fold(resource, static (owned, gpu) => {
            IDisposable generation = gpu._generation.GetDisposable();
            return Disposable.Create(() => {
                lock (s_gate)
                    using (generation)
                        owned.Dispose();
            });
        });

    internal Fin<Unit> Present(Seq<Frame> frames, Action<Fin<Unit>> settled) {
        if (frames.IsEmpty) return unit;
        Fin<Unit> shown = Batch(() => Submitted(() => frames.FoldM(Seq<ResourceLease>(), (leases, frame) =>
            Recorded(frame.Texture, frame.Format.ColorType, frame.Format.ColorSpace, frame.Record).Map(leases.Add)
                .MapFail(error => Combined(error, Released(leases)))).As(), frames, settled));
        IO<Unit> released = Released(frames.Map(static frame => frame.Drawable));
        return shown.BiMap(Succ: _ => HostFaults.Observed(released.RunSafe(), nameof(Present), None),
            Fail: error => Combined(error, Finished(frames, failed: true).Ensuring(released)));
    }

    private static IO<Unit> Released<T>(Seq<T> leases) where T : IDisposable => leases.Map(static lease => IO.lift(lease.Dispose)).RunEvery();
    private static IO<Unit> Finished(Seq<Frame> frames, bool failed)
        => frames.Bind(frame => Seq(IO.lift(frame.Snapshot.Dispose), IO.lift(() => frame.Layer.Finished(failed)))).RunEvery();
    private static Error Combined(Error error, IO<Unit> release) => release.RunSafe().Match(Succ: _ => error, Fail: failed => error + failed);

    private Fin<T> Recorded<T>(IMTLTexture texture, SKColorType color, SKColorSpace? space, Func<SKCanvas, Fin<T>> record)
        => Try.lift(() => {
            using SKGraphiteBackendTexture? backend = color is SKColorType.Unknown ? null
                : SKGraphiteBackendTexture.CreateMetal((int)texture.Width, (int)texture.Height, texture.Handle);
            using SKSurface? surface = backend is { } wrapped
                ? SKSurface.Create(Recorder, wrapped, color, space, props: null, () => GC.KeepAlive(texture))
                : null;
            return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, color)).Bind(held => record(held.Canvas));
        }).Run().MapFail(error => error.IsExpected ? error : Fault.Of(SkiaReason.Refused, color, inner: error));

    private Fin<Unit> Submitted(Func<Fin<Seq<ResourceLease>>> draw, Seq<Frame> frames, Action<Fin<Unit>> settled) {
        IDisposable flight = _generation.GetDisposable();
        Fin<Seq<ResourceLease>> drawn = Try.lift(draw).Run();
        IMTLCommandBuffer? pending = null;
        SKGraphiteRecording? snapped = null;
        IO<Unit> release = Seq(IO.lift(() => pending?.Dispose()), IO.lift(() => {
            lock (s_gate) snapped?.Dispose();
        }), Released(drawn.ToOption().IfNone([])), IO.lift(flight.Dispose)).RunEvery();
        return Try.lift(Fin<Unit> () => {
            snapped = Recorder.Snap();
            return from leases in drawn
                   from active in Available
                   from recording in Optional(snapped).ToFin(Fault.Of(SkiaReason.Refused, nameof(SKGraphiteRecorder.Snap)))
                   from fence in Optional(pending = Queue.CommandBuffer()).ToFin(Fault.Of(SkiaReason.Refused, nameof(IMTLCommandQueue.CommandBuffer)))
                   let status = _context.InsertRecording(recording)
                   from inserted in Fault.Unless(status is SKGraphiteInsertStatus.Success, SkiaReason.Refused, status)
                   from submitted in Try.lift(() => Submit(fence)).Run().MapFail(Drained)
                   select submitted;
        }).Run().MapFail(error => Combined(error, release));

        Fin<Unit> Submit(IMTLCommandBuffer fence)
            => Fault.Unless(_context.Submit() && !_context.IsDeviceLost, SkiaReason.Refused, Device.Name).Map(_ => {
                frames.Iter(frame => fence.PresentDrawable(frame.Drawable));
                fence.AddCompletedHandler(Completed);
                fence.Commit();
                return unit;
            });

        void Completed(IMTLCommandBuffer completed) {
            Fin<Unit> status = Try.lift(() => Fault.Unless(completed.Status is MTLCommandBufferStatus.Completed, SkiaReason.Refused, completed.Status)).Run();
            IO<Unit> work = Seq(IO.lift(status), IO.lift(CheckAsyncWorkCompletion), release, Finished(frames, status.IsFail)).RunEvery();
            Fin<Unit> posted = Try.lift(() => (frames.IsEmpty ? DispatchQueue.DefaultGlobalQueue : DispatchQueue.MainQueue).DispatchAsync(Finish)).Run();
            _ = HostFaults.Observed(posted.BindFail(error => frames.IsEmpty ? error
                : Try.lift(() => NSRunLoop.Main.BeginInvokeOnMainThread(Finish)).Run().MapFail(failed => error + failed))
                .MapFail(error => Combined(error, release.Ensuring(Released(frames.Map(static frame => frame.Snapshot))))), nameof(Completed), None);

            void Finish() => ignore(HostFaults.Observed(Try.lift(() => settled(work.RunSafe())).Run(), nameof(Completed), None));
        }
    }

    private Error Drained(Error error)
        => Combined(error, IO.lift(() => Fault.Unless(_context.Submit(new SKGraphiteSubmitInfo { Sync = true }), SkiaReason.Refused, nameof(SKGraphiteContext.Submit))));

    public void Dispose() {
        lock (s_gate) {
            if (s_shared.Value != Some(this)) return;
            _ = s_shared.Swap(static _ => None);
            _generation.Dispose();
        }
    }
}
