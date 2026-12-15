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
    private static Option<GraphiteDevice> s_shared;

    private readonly SKGraphiteContext _context;

    private GraphiteDevice(IMTLDevice device, IMTLCommandQueue queue, SKGraphiteContext context) => (Device, Queue, _context) = (device, queue, context);

    public static Fin<GraphiteDevice> Shared {
        get {
            lock (s_gate) {
                return s_shared.Filter(static held => !held._context.IsDeviceLost).ToFin(Errors.None).BindFail(static _ => Made()).Map(static made => {
                    s_shared.Filter(held => !ReferenceEquals(held, made)).Iter(static lost => lost.Dispose());
                    s_shared = made;
                    return made;
                });
            }
        }
    }

    public IMTLDevice Device { get; }

    public IMTLCommandQueue Queue { get; }

    private static Fin<GraphiteDevice> Made()
        => from device in Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(UIReason.Missing, nameof(MTLDevice.SystemDefault)))
           from queue in Optional(device.CreateCommandQueue()).ToFin(Fault.Of(UIReason.Refused, device.Name))
           from context in Context(device, queue)
           select new GraphiteDevice(device, queue, context);

    private static Fin<SKGraphiteContext> Context(IMTLDevice device, IMTLCommandQueue queue) {
        using SKGraphiteMtlBackendContext backend = new() { MtlDevice = device.Handle, MtlQueue = queue.Handle };
        return Optional(SKGraphiteContext.CreateMetal(backend)).ToFin(Fault.Of(UIReason.Refused, device.Name));
    }

    // --- [DRAWING]

    public Fin<Unit> Draw(Seq<GraphiteTarget> targets) {
        using SKGraphiteRecorder recorder = _context.CreateRecorder();
        return targets.Traverse(target => Painted(recorder, target)).As().Bind(_ => Submitted(recorder));
    }

    private static Fin<Unit> Painted(SKGraphiteRecorder recorder, GraphiteTarget target) {
        using SKGraphiteBackendTexture backend = SKGraphiteBackendTexture.CreateMetal((int)target.Texture.Width, (int)target.Texture.Height, target.Texture.Handle);
        using SKSurface? surface = SKSurface.Create(recorder, backend, target.Color, target.Space, props: null, () => GC.KeepAlive(target.Texture));
        return Optional(surface).ToFin(Fault.Of(UIReason.Refused, target.Color)).Map(held => {
            target.Paint(held.Canvas);
            return unit;
        });
    }

    private Fin<Unit> Submitted(SKGraphiteRecorder recorder) {
        using SKGraphiteRecording? recording = recorder.Snap();
        return Optional(recording).ToFin(Fault.Of(UIReason.Refused, nameof(SKGraphiteRecorder.Snap))).Bind(snapped => _context.InsertRecording(snapped) switch {
            SKGraphiteInsertStatus.Success => Fault.Unless(_context.Submit(new SKGraphiteSubmitInfo { Sync = false }) && !_context.IsDeviceLost, UIReason.Refused, Device.Name),
            var status => Fault.Of(UIReason.Refused, status),
        });
    }

    // --- [RELEASE]

    public void Dispose() {
        lock (s_gate) s_shared = s_shared.Filter(held => !ReferenceEquals(held, this));

        _context.Dispose();
        Queue.Dispose();
    }
}
