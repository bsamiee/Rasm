using System.Runtime.Versioning;
using Metal;
using SkiaSharp;

namespace Rasm.UI.Eto.Panes;

// --- [MODELS] --------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed record GraphiteTarget(IMTLTexture Texture, SKColorType Color, SKColorSpace Space, Action<SKCanvas> Paint);

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class GraphiteDevice : IDisposable {

    // --- [STATE]

    private static readonly Lock s_gate = new();
    private static readonly Atom<Option<GraphiteDevice>> s_shared = Atom<Option<GraphiteDevice>>(None);

    private readonly SKGraphiteContext _context;

    private GraphiteDevice(IMTLDevice device, IMTLCommandQueue queue, SKGraphiteContext context, SKGraphiteRecorder recorder)
        => (Device, Queue, _context, Recorder) = (device, queue, context, recorder);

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
                                select new GraphiteDevice(device, queue, context, recorder)).Map(static made => {
                                    ignore(s_shared.Swap(_ => Some(made)));
                                    return made;
                                });
                    });
            }
        }
    }

    // --- [DRAWING]

    public Fin<Unit> Draw(Seq<GraphiteTarget> targets) {
        lock (s_gate) {
            return (Current.IsSome, targets.IsEmpty) switch {
                (false, _) => Fault.Of(UIReason.Missing, nameof(GraphiteDevice)),
                (true, true) => unit,
                (true, false) => Submitted(targets.FoldM(unit, (_, target) => Painted(target)).As()),
            };
        }
    }

    private Option<GraphiteDevice> Current => s_shared.Value.Filter(held => ReferenceEquals(held, this));

    private Fin<Unit> Painted(GraphiteTarget target)
        => Try.lift(() => {
            IMTLTexture texture = target.Texture;
            using SKGraphiteBackendTexture? backend = SKGraphiteBackendTexture.CreateMetal((int)texture.Width, (int)texture.Height, texture.Handle);
            using SKSurface? surface = backend is { } wrapped
                ? SKSurface.Create(Recorder, wrapped, target.Color, target.Space, props: null, () => GC.KeepAlive(texture))
                : null;
            return Optional(surface).ToFin(Fault.Of(UIReason.Refused, target.Color)).Map(held => {
                target.Paint(held.Canvas);
                return unit;
            });
        }).Run().MapFail(error => error.IsExpected ? error : Fault.Of(UIReason.Refused, target.Color, inner: error));

    private Fin<Unit> Submitted(Fin<Unit> painted) {
        using SKGraphiteRecording? recording = Recorder.Snap();
        return painted.Bind(_ => Optional(recording).ToFin(Fault.Of(UIReason.Refused, nameof(SKGraphiteRecorder.Snap))))
            .Bind(snapped => _context.InsertRecording(snapped) switch {
                SKGraphiteInsertStatus.Success => Try.lift(() => {
                    bool submitted = _context.Submit();
                    _context.CheckAsyncWorkCompletion();
                    return submitted && !_context.IsDeviceLost;
                }).Run().Bind(accepted => Fault.Unless(accepted, UIReason.Refused, Device.Name)),
                var status => Fault.Of(UIReason.Refused, status),
            });
    }

    public void CheckAsyncWorkCompletion() {
        lock (s_gate) Current.Iter(static device => device._context.CheckAsyncWorkCompletion());
    }

    // --- [RELEASE]

    public void Dispose() {
        lock (s_gate) Current.Iter(static device => {
            ignore(s_shared.Swap(static _ => None));
            device.Recorder.Dispose();
            device._context.Dispose();
            device.Queue.Dispose();
        });
    }
}
