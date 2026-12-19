using System.Collections.Generic;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using BitFaster.Caching;
using CommunityToolkit.HighPerformance;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;

namespace Rasm.Metal;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CommandStream : MPSCommandBuffer {
    private const long WatchdogBudget = 1L << 30;

    private readonly List<Memo<Fin<Unit>>> _completions = [];
    private readonly List<IMTLCommandBuffer> _committed = [];
    private readonly Dictionary<NativeHandle, (Seq<PixelPass.Measured> Readings, IMTLBuffer Shared, PixelExtent Extent)> _readings = [];
    private readonly TaskCompletionSource<Fin<Unit>> _completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private IMTLComputeCommandEncoder? _dispatching;
    private Lifetime<IMTLComputePipelineState>? _conversion;
    private Action? _onDrop;
    private Action? _onCommit;
    private Action? _onRelease;
    private Channel<(int Index, Fin<Unit> Outcome)>? _segmentOutcomes;
    private long _spent;

    internal CommandStream(IMTLCommandBuffer first, PoolClaim claim, Action onRelease) : base(first) {
        Claim = claim;
        _onRelease = onRelease;
    }

    internal PoolClaim Claim { get; }

    internal void OnDrop(Action action) => _onDrop = action;

    internal Fin<Unit> OnCommit(IMTLTexture source, Option<FrameTextures> frame, PipelineCache pipelines, Action<IMTLCommandBuffer> completed) {
        Option<IMTLTexture> target = frame.Map(static textures => textures.Write);
        return from valid in target.Traverse(texture => Validate(source, texture)).As()
               from conversion in target.Filter(texture => source.PixelFormat != texture.PixelFormat)
                   .Traverse(_ => pipelines.Kernel(typeof(CommandStream).Assembly, "present_copy")).As()
               select Scheduled(conversion);

        Unit Scheduled(Option<Lifetime<IMTLComputePipelineState>> conversion) {
            conversion.Iter(held => Interlocked.Exchange(ref _conversion, held)?.Dispose());
            _onCommit = () => {
                using Lifetime<IMTLComputePipelineState>? pipeline = Interlocked.Exchange(ref _conversion, value: null);
                target.Filter(texture => source.Handle != texture.Handle).Iter(texture => {
                    using NSAutoreleasePool pool = new();
                    IMTLCommandBuffer root = RootCommandBuffer;
                    Optional(pipeline).Match(
                        Some: held => Encoded(() => root.ComputeCommandEncoder, pass => {
                            IMTLComputePipelineState state = held.Value;
                            pass.SetComputePipelineState(state);
                            pass.SetTexture(texture, 0);
                            pass.SetTexture(source, 1);
                            pass.DispatchThreads(new MTLSize((nint)source.Width, (nint)source.Height, 1),
                                new MTLSize((nint)state.ThreadExecutionWidth, (nint)(state.MaxTotalThreadsPerThreadgroup / state.ThreadExecutionWidth), 1));
                        }, nameof(Commit)),
                        None: () => Encoded(() => root.BlitCommandEncoder, blit => blit.Copy(source, 0, 0, texture, 0, 0, source.ArrayLength, 1), nameof(Commit))).Run();
                });
                Action? release = Interlocked.Exchange(ref _onRelease, value: null);
                AddCompletedHandler(done => {
                    try {
                        completed(done);
                    } finally {
                        release?.Invoke();
                    }
                });
                ignore(Claim.Began());
            };
            return unit;
        }
    }

    private static Fin<Unit> Validate(IMTLTexture source, IMTLTexture texture) {
        bool blit = source.PixelFormat == texture.PixelFormat;
        return Fault.Unless(
            source.PixelFormat is MTLPixelFormat.RGBA32Float or MTLPixelFormat.RGBA16Float or MTLPixelFormat.BGRA8Unorm
            && texture.PixelFormat is MTLPixelFormat.RGBA32Float or MTLPixelFormat.RGBA16Float or MTLPixelFormat.BGRA8Unorm
            && texture.Supports(source.Device, blit ? MTLTextureUsage.Unknown : MTLTextureUsage.ShaderWrite, source.TextureType)
            && (blit || source.Supports(source.Device, MTLTextureUsage.ShaderRead))
            && (texture.Handle == source.Handle || !source.SharesStorage(texture)),
            ImagingReason.Unsupported, (source.PixelFormat, texture.PixelFormat, texture.TextureType, texture.Usage))
            .Bind(_ => Fault.Unless(texture.Width == source.Width && texture.Height == source.Height && texture.ArrayLength >= source.ArrayLength,
                MetalReason.Mismatch, ((source.Width, source.Height, source.ArrayLength), (texture.Width, texture.Height, texture.ArrayLength))));
    }

    // --- [READINGS]

    internal IO<Unit> Reading(PixelPass.Measured reading, IMTLTexture source)
        => IO.lift(() => source.Handle).Bind(handle => _readings.TryGetValue(handle, out (Seq<PixelPass.Measured> Readings, IMTLBuffer Shared, PixelExtent Extent) held)
            ? IO.lift(() => ignore(_readings[handle] = (held.Readings.Add(reading), held.Shared, held.Extent)))
            : Copied(source).Map(copy => ignore(_readings[handle] = (Seq(reading), copy.Shared, copy.Extent))).BracketFail());

    internal IO<(IMTLBuffer Shared, PixelExtent Extent)> Copied(IMTLTexture source)
        => from valid in IO.lift(() => Fault.Unless(source is { PixelFormat: MTLPixelFormat.RGBA32Float, TextureType: MTLTextureType.k2D },
               ImagingReason.Unsupported, (source.PixelFormat, source.TextureType)))
           from extent in IO.lift(() => PixelExtent.Validated((int)source.Width, (int)source.Height))
           let row = (nuint)extent.Width * (nuint)Unsafe.SizeOf<Vector4>()
           let bytes = row * (nuint)extent.Height
           from shared in use(IO.lift(() => Optional(source.Device.CreateBuffer(bytes, MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, extent))))
           from copied in Blit(blit => blit.CopyFromTexture(source, 0, 0, default, new MTLSize(extent.Width, extent.Height, 1), shared, 0, row, 0))
           select (shared, extent);

    internal Fin<HashMap<PixelPass.Measured, MeasuredValue>> Measured()
        => Outcome(this).Bind(_ => toSeq(_readings.Values).Traverse(static held => {
            ReadOnlyMemory2D<Vector4> view = Framed(held.Shared, held.Extent, new PixelContent.Values()).View;
            return held.Readings.Traverse(reading => Statistics.Read(reading.Measurement, view).Map(value => (reading, value))).As();
        }).As().Map(static values => toHashMap(values.Flatten())));

    internal static unsafe PixelFrame Framed(IMTLBuffer shared, PixelExtent extent, PixelContent content)
        => new(default, extent, extent, content, block => new ReadOnlySpan<float>((void*)shared.Contents, block.Length).CopyTo(block));

    // --- [ENCODERS]

    internal IO<Unit> Blit(Action<IMTLBlitCommandEncoder> encode, [CallerMemberName] string operation = "")
        => (from pool in use(static () => new NSAutoreleasePool())
            let root = Settled().RootCommandBuffer
            from encoded in Encoded(() => root.BlitCommandEncoder, encode, operation)
            select encoded).Bracket();

    internal static IO<Unit> Encoded<T>(Func<T?> open, Action<T> encode, object subject) where T : class, IMTLCommandEncoder
        => IO.lift(() => Optional(open()).ToFin(Fault.Of(MetalReason.Refused, subject)))
            .Using(pass => IO.lift(() => encode(pass)), static pass => IO.lift(pass.EndEncoding).Ensuring(IO.lift(pass.Dispose)));

    internal Fin<IMTLComputeCommandEncoder> Dispatching(string name, long workUnits) {
        ignore(Spent(workUnits));
        return Optional(_dispatching ??= RootCommandBuffer.ComputeCommandEncoder).ToFin(Fault.Of(MetalReason.Refused, name));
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
        ignore(Completing(this, _completion));
        base.Commit();
    }

    internal static Task<Fin<Unit>> CompletionAsync(IMTLCommandBuffer command)
        => command switch {
            CommandStream stream => stream._completion.Task,
            _ => Completing(command, new TaskCompletionSource<Fin<Unit>>(TaskCreationOptions.RunContinuationsAsynchronously)).Task,
        };

    private static TaskCompletionSource<Fin<Unit>> Completing(IMTLCommandBuffer command, TaskCompletionSource<Fin<Unit>> completion) {
        command.AddCompletedHandler(done => completion.TrySetResult(Outcome(done)));
        return completion;
    }

    public override void CommitAndContinue() {
        IMTLCommandBuffer segment = Settled().RootCommandBuffer;
        ChannelWriter<(int Index, Fin<Unit> Outcome)> outcomes = (_segmentOutcomes ??= Channel.CreateUnbounded<(int Index, Fin<Unit> Outcome)>(
            new UnboundedChannelOptions { SingleReader = true })).Writer;
        int index = _committed.Count;
        segment.AddCompletedHandler(done => outcomes.TryWrite((index, Outcome(done))));
        _committed.Add(segment);
        _spent = 0L;
        base.CommitAndContinue();
    }

    internal Option<(double GpuStart, double ScheduleStart)> FirstTimes { get; private set; }

    internal Unit Awaiting(Func<Fin<Unit>> completion) {
        _completions.Add(memo(completion));
        return unit;
    }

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
        nint wide = AlignedLength((nint)width, (nint)(texels / minimumRows), group.Width);
        nint tall = AlignedLength((nint)height, (nint)(texels / wide), group.Height);
        return texels < (long)nint.Min((nint)width, group.Width) * minimumRows
            ? Fault.Of(MetalReason.Timeout, (workUnits, group.Width, group.Height))
            : toSeq(Range(0, (int)(((nint)height + tall - 1) / tall))).Bind(row => toSeq(Range(0, (int)(((nint)width + wide - 1) / wide))).Map(column =>
                MTLRegion.Create2D(column * wide, row * tall, nint.Min(wide, (nint)width - column * wide), nint.Min(tall, (nint)height - row * tall))));

        static nint AlignedLength(nint extent, nint available, nint alignment)
            => available >= extent ? extent : nint.Max(alignment, available / alignment * alignment);
    }

    internal IO<Unit> Joined()
        => _committed.Count is 0 && _completions.Count is 0 ? IO.pure(unit)
            : IO.liftVAsync(environment => ReadSegmentsAsync(environment.Token))
                .Bind(results => IO.lift(() => {
                    FirstTimes = _committed is [var first, ..] ? Some((first.GpuStartTime, first.KernelStartTime)) : None;
                    return (toSeq(results) + Drained()).Traverse(static result => result).As().Map(static _ => unit);
                }));

    private ValueTask<Fin<Unit>[]> ReadSegmentsAsync(CancellationToken cancellationToken)
        => _segmentOutcomes is { Reader: var outcomes }
            ? outcomes.ReadAllAsync(cancellationToken).Take(_committed.Count).OrderBy(static segment => segment.Index)
                .Select(static segment => segment.Outcome).ToArrayAsync(cancellationToken)
            : ValueTask.FromResult<Fin<Unit>[]>([]);

    private Seq<Fin<Unit>> Drained() {
        _committed.AsIterable().Iter(static buffer => buffer.Dispose());
        _committed.Clear();
        _segmentOutcomes = null;
        Seq<Fin<Unit>> results = toSeq(_completions).Map(static completion => completion.Value).Strict();
        _completions.Clear();
        return results;
    }

    protected override void Dispose(bool disposing) {
        using NSAutoreleasePool pool = new();
        ignore(disposing ? Closed() : Claim?.Dropped(joined: false));
        base.Dispose(disposing);
        Interlocked.Exchange(ref _onRelease, value: null)?.Invoke();
    }

    private Option<Unit> Closed() {
        ignore(Settled());
        _committed.AsIterable().Iter(static buffer => buffer.WaitUntilCompleted());
        ignore(Drained());
        _readings.Values.AsIterable().Iter(static reading => reading.Shared.Dispose());
        _readings.Clear();
        Interlocked.Exchange(ref _conversion, value: null)?.Dispose();
        _ = Interlocked.Exchange(ref _onCommit, value: null);
        ignore(Handle != NativeHandle.Zero && RootCommandBuffer is { Status: MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued } root ? Finished(root) : unit);
        return Claim.Dropped(joined: true).Map(_ => Optional(Interlocked.Exchange(ref _onDrop, value: null)).Iter(static drop => drop()));
    }

    private static Unit Finished(IMTLCommandBuffer root) {
        root.Commit();
        root.WaitUntilCompleted();
        return unit;
    }

    internal static Fin<IMTLCommandBuffer> Opened(IMTLCommandQueue queue) {
        using MTLCommandBufferDescriptor descriptor = new() { ErrorOptions = MTLCommandBufferErrorOption.EncoderExecutionStatus };
        return Optional(queue.CreateCommandBuffer(descriptor)).ToFin(Fault.Of(MetalReason.Refused, queue.Device.Name));
    }

    internal static Fin<Unit> Outcome(IMTLCommandBuffer buffer)
        => buffer.Status is MTLCommandBufferStatus.Completed
            ? unit
            : Optional(buffer.Error).Match(
                Some: error => Fault.Of(MetalReason.Failed, (buffer.Status, Encoders: Encoders(error)), inner: Some(LanguageExt.Common.Error.New(new NSErrorException(error)))),
                None: () => Fault.Of(MetalReason.Failed, buffer.Status));

    private static Seq<(string Label, MTLCommandEncoderErrorState State, Seq<string> Signposts)> Encoders(NSError error)
        => Optional(error.UserInfo[MTLCommandBufferDescriptor.BufferEncoderInfoErrorKey] as NSArray)
            .Bind(static infos => Optional(NSArray.ArrayFromHandle<IMTLCommandBufferEncoderInfo>(infos.Handle)))
            .ToSeq().Bind(static infos => toSeq(infos).Choose(static info => Optional(info)))
            .Filter(static info => info.ErrorState is MTLCommandEncoderErrorState.Faulted or MTLCommandEncoderErrorState.Affected)
            .Map(static info => (info.Label, info.ErrorState, toSeq(info.DebugSignposts)))
            .Strict();
}
