using System.Numerics;
using System.Runtime.CompilerServices;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CommandStream : MPSCommandBuffer {
    private const long WatchdogBudget = 1L << 30;

    private readonly Atom<Seq<Memo<Fin<Unit>>>> _completions = Atom(Seq<Memo<Fin<Unit>>>());
    private readonly Atom<Seq<IMTLCommandBuffer>> _committed = Atom(Seq<IMTLCommandBuffer>());
    private readonly Atom<Seq<(Measurement Measurement, IMTLBuffer Shared, PixelExtent Extent)>> _readings = Atom(Seq<(Measurement Measurement, IMTLBuffer Shared, PixelExtent Extent)>());
    private IMTLComputeCommandEncoder? _dispatching;
    private Action? _onDrop;
    private Action? _onCommit;
    private Action? _onRelease;
    private long _spent;

    internal CommandStream(IMTLCommandBuffer first, TextureLease lease, Action onRelease) : base(first) {
        Lease = lease;
        _onRelease = onRelease;
    }

    internal TextureLease Lease { get; }

    internal void OnDrop(Action action) => _onDrop = action;

    internal Fin<Unit> OnCommit(IMTLTexture source, Option<FrameTextures> frame, Action<IMTLCommandBuffer> completed) {
        Option<IMTLTexture> target = frame.Map(static textures => textures.Write);
        return target.Traverse(texture =>
            Fault.Unless(source.PixelFormat is MTLPixelFormat.RGBA32Float && texture.PixelFormat == source.PixelFormat
                && texture.Supports(source.Device, MTLTextureUsage.Unknown, source.TextureType) && (texture.Handle == source.Handle || !source.SharesStorage(texture)),
                ImagingReason.Unsupported, (source.PixelFormat, texture.PixelFormat, texture.TextureType))
            .Bind(_ => Fault.Unless(texture.Width == source.Width && texture.Height == source.Height && texture.ArrayLength >= source.ArrayLength,
                MetalReason.Mismatch, ((source.Width, source.Height, source.ArrayLength), (texture.Width, texture.Height, texture.ArrayLength))))).As()
            .Map(_ => {
                _onCommit = () => {
                    target.Filter(texture => source.Handle != texture.Handle).Iter(texture => {
                        using NSAutoreleasePool pool = new();
                        using IMTLCommandBuffer root = RootCommandBuffer;
                        using IMTLBlitCommandEncoder blit = Optional(root.BlitCommandEncoder).ToFin(Fault.Of(MetalReason.Refused, nameof(Commit))).ThrowIfFail();
                        blit.Copy(source, 0, 0, texture, 0, 0, source.ArrayLength, 1);
                        blit.EndEncoding();
                    });
                    Action? release = Interlocked.Exchange(ref _onRelease, value: null);
                    AddCompletedHandler(done => {
                        try {
                            completed(done);
                        } finally {
                            release?.Invoke();
                        }
                    });
                    ignore(Lease.Began());
                };
                return unit;
            });
    }

    // --- [READINGS]

    internal Fin<Unit> Reading(Measurement measurement, IMTLTexture source)
        => from extent in PixelExtent.Validated((int)source.Width, (int)source.Height)
           from shared in Optional(source.Device.CreateBuffer((nuint)extent.Width * (nuint)extent.Height * (nuint)Unsafe.SizeOf<Vector4>(), MTLResourceOptions.StorageModeShared))
               .ToFin(Fault.Of(MetalReason.Refused, extent))
           from copied in Copied(source, shared, extent).MapFail(error => {
               shared.Dispose();
               return error;
           })
           select ignore(_readings.Swap(readings => readings.Add((measurement, shared, extent))));

    internal Fin<Unit> Copied(IMTLTexture source, IMTLBuffer shared, PixelExtent extent) {
        using NSAutoreleasePool pool = new();
        using IMTLCommandBuffer root = Settled().RootCommandBuffer;
        return Optional(root.BlitCommandEncoder).ToFin(Fault.Of(MetalReason.Refused, nameof(Copied))).Map(blit => {
            using (blit) {
                nuint row = (nuint)extent.Width * (nuint)Unsafe.SizeOf<Vector4>();
                blit.CopyFromTexture(source, 0, 0, new MTLOrigin(0, 0, 0), new MTLSize(extent.Width, extent.Height, 1), shared, 0, row, row * (nuint)extent.Height);
                blit.EndEncoding();
            }

            return unit;
        });
    }

    internal Fin<HashMap<Measurement, MeasuredValue>> Measured()
        => Status is MTLCommandBufferStatus.Completed
            ? _readings.Value.Traverse(static reading => Statistics.Read(reading.Measurement, Framed(reading.Shared, reading.Extent, new PixelContent.Values()).View)
                .Map(value => (reading.Measurement, value))).As().Map(static values => toHashMap(values))
            : Refused(this);

    internal static unsafe PixelFrame Framed(IMTLBuffer shared, PixelExtent extent, PixelContent content)
        => new(default, extent, extent, content, block => new ReadOnlySpan<float>((void*)shared.Contents, block.Length).CopyTo(block));

    // --- [ENCODERS]

    internal Fin<IMTLComputeCommandEncoder> Dispatching(string name, long workUnits) {
        ignore(Spent(workUnits));
        return Optional(_dispatching ??= Started()).ToFin(Fault.Of(MetalReason.Refused, name));
    }

    private IMTLComputeCommandEncoder? Started() {
        using IMTLCommandBuffer root = RootCommandBuffer;
        return root.ComputeCommandEncoder;
    }

    internal CommandStream Settled() {
        Optional(Interlocked.Exchange(ref _dispatching, value: null)).Iter(static pass => {
            pass.EndEncoding();
            pass.Dispose();
        });
        return this;
    }

    // --- [SEGMENTS]

    public override void Commit() {
        ignore(Settled());
        Interlocked.Exchange(ref _onCommit, value: null)?.Invoke();
        base.Commit();
    }

    public override void CommitAndContinue() {
        IMTLCommandBuffer segment = Settled().RootCommandBuffer;
        ignore(_committed.Swap(held => held.Add(segment)));
        _spent = 0L;
        base.CommitAndContinue();
    }

    internal Option<(double GpuStart, double ScheduleStart)> FirstTimes => _committed.Value.Head.Map(static segment => (segment.GpuStartTime, segment.KernelStartTime));

    internal Unit Awaiting(Func<Fin<Unit>> completion) => ignore(_completions.Swap(held => held.Add(memo(completion))));

    internal Unit Spent(long workUnits) {
        long held = _spent > 0L && _spent + workUnits > WatchdogBudget ? Continued() : _spent;
        _spent = held + workUnits;
        return unit;
    }

    private long Continued() {
        CommitAndContinue();
        return _spent;
    }

    internal static Fin<Seq<MTLRegion>> Regions(nuint width, nuint height, long workUnits, MTLSize group) {
        long texels = WatchdogBudget / long.Max(workUnits, 1L);
        nint minimumRows = nint.Min((nint)height, group.Height);
        nint columns = nint.Min((nint)(texels / minimumRows), (nint)double.Sqrt(texels));
        nint wide = nint.Min((nint)width, nint.Max(group.Width, columns / group.Width * group.Width));
        nint tall = nint.Min((nint)height, nint.Max(group.Height, (nint)(texels / wide) / group.Height * group.Height));
        return texels < (long)nint.Min((nint)width, group.Width) * minimumRows
            ? Fault.Of(MetalReason.Timeout, (workUnits, group.Width, group.Height))
            : toSeq(Range(0, (int)(((nint)height + tall - 1) / tall))).Bind(row => toSeq(Range(0, (int)(((nint)width + wide - 1) / wide))).Map(column =>
                MTLRegion.Create2D(column * wide, row * tall, nint.Min(wide, (nint)width - column * wide), nint.Min(tall, (nint)height - row * tall))));
    }

    internal static Fin<Seq<(rasm_metal_step_window Steps, long WorkUnits)>> Windows(nuint width, nuint height, int lag, long workUnits) {
        (long wide, long tall) = ((long)width, (long)height);
        long step = long.Min(tall, (wide + lag - 1) / lag) * long.Max(workUnits, 1L);
        long span = (WatchdogBudget - wide * tall) / step;
        long steps = wide + lag * (tall - 1);
        return span < 1L
            ? Fault.Of(MetalReason.Timeout, (workUnits, lag, wide, tall))
            : toSeq(Range(0, (int)((steps + span - 1) / span))).Map(window => {
                (long start, long end) = (window * span, long.Min(steps, (window + 1) * span));
                return (new rasm_metal_step_window { start = (uint)start, end = (uint)end }, step * (end - start) + (start is 0L ? wide * tall : 0L));
            });
    }

    internal Fin<Unit> Joined() {
        Seq<IMTLCommandBuffer> segments = _committed.Value;
        segments.Iter(static segment => segment.WaitUntilCompleted());
        Fin<Unit> drained = segments.Find(static segment => segment.Status is not MTLCommandBufferStatus.Completed).Match<Fin<Unit>>(Some: static failed => Refused(failed), None: static () => unit);
        return drained.Cons(_completions.Value.Map(static completion => completion.Value).Strict()).Traverse(static result => result).As().Map(static _ => unit);
    }

    protected override void Dispose(bool disposing) {
        using NSAutoreleasePool pool = new();
        ignore(disposing ? Closed() : Lease?.Dropped(joined: false));
        base.Dispose(disposing);
        Interlocked.Exchange(ref _onRelease, value: null)?.Invoke();
    }

    private Option<Unit> Closed() {
        ignore(Settled().Joined());
        _committed.Value.Iter(static segment => segment.Dispose());
        ignore(_committed.Swap(static _ => []));
        _readings.Value.Iter(static reading => reading.Shared.Dispose());
        ignore(_readings.Swap(static _ => []));
        _ = Interlocked.Exchange(ref _onCommit, value: null);
        ignore(Handle == NativeHandle.Zero ? unit : Submitted());
        return Lease.Dropped(joined: true).Map(_ => Optional(Interlocked.Exchange(ref _onDrop, value: null)).Iter(static drop => drop()));
    }

    private Unit Submitted() {
        using IMTLCommandBuffer root = RootCommandBuffer;
        return root.Status is MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued ? Finished(root) : unit;
    }

    private static Unit Finished(IMTLCommandBuffer root) {
        root.Commit();
        root.WaitUntilCompleted();
        return unit;
    }

    internal static Fault<MetalReason> Refused(IMTLCommandBuffer buffer)
        => Fault.Of(MetalReason.Failed, buffer.Status, inner: Optional(buffer.Error).Map(static error => LanguageExt.Common.Error.New(new NSErrorException(error))));
}
