using System.Collections.Generic;
using System.Numerics;
using System.Runtime.CompilerServices;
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

    private readonly List<Func<Fin<Unit>>> _completions = [];
    private readonly List<(IMTLCommandBuffer Buffer, IO<Fin<Unit>> Completion)> _segments = [];
    private readonly Dictionary<NativeHandle, (Seq<PixelPass.Measured> Readings, IMTLBuffer Shared, Either<Scope.Histogram, PixelExtent> Layout)> _readings = [];
    private readonly TaskCompletionSource<Fin<Unit>> _completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private IMTLComputeCommandEncoder? _dispatching;
    private Lifetime<IMTLComputePipelineState>? _conversion;
    private Action? _onDrop;
    private Action? _onCommit;
    private Action? _onRelease;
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
                    IO<Unit> copy = Optional(pipeline).Match(
                        Some: held => Encoded(() => root.ComputeCommandEncoder, pass => {
                            IMTLComputePipelineState state = held.Value;
                            pass.SetComputePipelineState(state);
                            pass.SetTexture(texture, 0);
                            pass.SetTexture(source, 1);
                            pass.DispatchThreads(new MTLSize((nint)source.Width, (nint)source.Height, 1),
                                new MTLSize((nint)state.ThreadExecutionWidth, (nint)(state.MaxTotalThreadsPerThreadgroup / state.ThreadExecutionWidth), 1));
                        }, nameof(Commit)),
                        None: () => Encoded(() => root.BlitCommandEncoder, blit => blit.Copy(source, 0, 0, texture, 0, 0, source.ArrayLength, 1), nameof(Commit)));
                    copy.Run();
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

    internal IO<IMTLBuffer> Histogram(MPSImage target, Scope.Histogram histogram)
        => Shared(target.Texture.Device, (nuint)histogram.Bins * (nuint)histogram.Planes * sizeof(uint))
            .Map(buffer => {
                _readings[target.Handle] = ([], buffer, histogram);
                return buffer;
            }).BracketFail();

    internal IO<Unit> Reading(PixelPass.Measured reading, MPSImage source)
        => IO.lift(() => source.Handle).Bind(handle => _readings.TryGetValue(handle, out (Seq<PixelPass.Measured> Readings, IMTLBuffer Shared, Either<Scope.Histogram, PixelExtent> Layout) held)
            ? IO.lift(() => ignore(_readings[handle] = held with { Readings = held.Readings.Add(reading) }))
            : Copied(source.Texture).Map(copy => ignore(_readings[handle] = ([reading], copy.Shared, copy.Extent))).BracketFail());

    internal IO<(IMTLBuffer Shared, PixelExtent Extent)> Copied(IMTLTexture source)
        => from valid in IO.lift(() => Fault.Unless(source is { PixelFormat: MTLPixelFormat.RGBA32Float, TextureType: MTLTextureType.k2D },
               ImagingReason.Unsupported, (source.PixelFormat, source.TextureType)))
           from extent in IO.lift(() => PixelExtent.Validated((int)source.Width, (int)source.Height))
           let row = (nuint)extent.Width * (nuint)Unsafe.SizeOf<Vector4>()
           from shared in Shared(source.Device, row * (nuint)extent.Height)
           from copied in Blit(blit => blit.CopyFromTexture(source, 0, 0, default, new MTLSize(extent.Width, extent.Height, 1), shared, 0, row, 0))
           select (shared, extent);

    internal Fin<HashMap<PixelPass.Measured, MeasuredValue>> Measured()
        => Outcome(this).Bind(_ => toSeq(_readings.Values).Filter(static held => !held.Readings.IsEmpty).Traverse(static held => Read(held.Readings, held.Shared, held.Layout))
            .As().Map(static values => toHashMap(values.Flatten())));

    private static Fin<Seq<(PixelPass.Measured, MeasuredValue)>> Read(Seq<PixelPass.Measured> readings, IMTLBuffer buffer, Either<Scope.Histogram, PixelExtent> layout)
        => layout.Match(
            Left: histogram => {
                MeasuredValue value = Statistics.Histogram(buffer, histogram);
                return readings.Map(reading => (reading, value)).Strict();
            },
            Right: extent => {
                ReadOnlyMemory2D<Vector4> view = Framed(buffer, extent, new PixelContent.Values()).View;
                return readings.Traverse(reading => Statistics.Read(reading.Measurement, view).Map(value => (reading, value))).As();
            });

    private static IO<IMTLBuffer> Shared(IMTLDevice device, nuint bytes)
        => use(IO.lift(() => Optional(device.CreateBuffer(bytes, MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, bytes))));

    internal static unsafe PixelFrame Framed(IMTLBuffer shared, PixelExtent extent, PixelContent content)
        => new(default, extent, extent, content, block => new ReadOnlySpan<float>((void*)shared.Contents, block.Length).CopyTo(block));

    // --- [ENCODERS]

    internal IO<Unit> Blit(Action<IMTLBlitCommandEncoder> encode, [CallerMemberName] string operation = "")
        => use(static () => new NSAutoreleasePool()).Bind(_ => Encoded(() => Settled().RootCommandBuffer.BlitCommandEncoder, encode, operation)).Bracket();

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
            _ => Completing(command).Task,
        };

    private static TaskCompletionSource<Fin<Unit>> Completing(IMTLCommandBuffer command, TaskCompletionSource<Fin<Unit>>? pending = null) {
        TaskCompletionSource<Fin<Unit>> completion = pending ?? new(TaskCreationOptions.RunContinuationsAsynchronously);
        command.AddCompletedHandler(done => completion.TrySetResult(Try.lift(() => Outcome(done)).Run()));
        return completion;
    }

    public override void CommitAndContinue() {
        IMTLCommandBuffer segment = Settled().RootCommandBuffer;
        TaskCompletionSource<Fin<Unit>> completion = Completing(segment);
        _segments.Add((segment, IO.liftAsync(environment => completion.Task.WaitAsync(environment.Token))));
        _spent = 0L;
        base.CommitAndContinue();
    }

    internal Option<(double GpuStart, double ScheduleStart)> FirstTimes { get; private set; }

    internal Unit Awaiting(Func<Fin<Unit>> completion) {
        _completions.Add(completion);
        return unit;
    }

    internal Unit Spent(long workUnits) {
        long held = _spent > 0L && workUnits > WatchdogBudget - _spent ? Continued() : _spent;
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
        => _segments.Count is 0 && _completions.Count is 0 ? IO.pure(unit)
            : toSeq(_segments).MapM(static segment => segment.Completion).Bind(results => IO.lift(() => Joined(results)));

    private Fin<Unit> Joined(Seq<Fin<Unit>> results) {
        FirstTimes = _segments is [var first, ..] ? Some((first.Buffer.GpuStartTime, first.Buffer.KernelStartTime)) : None;
        return (results + Drained()).Traverse(identity).As().Map(static _ => unit);
    }

    private Seq<Fin<Unit>> Drained() {
        _segments.AsIterable().Iter(static segment => segment.Buffer.Dispose());
        _segments.Clear();
        Seq<Fin<Unit>> results = toSeq(_completions).Map(static completion => completion()).Strict();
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
        _segments.AsIterable().Iter(static segment => segment.Buffer.WaitUntilCompleted());
        ignore(Drained());
        _ = Interlocked.Exchange(ref _onCommit, value: null);
        ignore(Handle != NativeHandle.Zero ? Finished(RootCommandBuffer) : unit);
        _readings.Values.AsIterable().Iter(static reading => reading.Shared.Dispose());
        _readings.Clear();
        Interlocked.Exchange(ref _conversion, value: null)?.Dispose();
        return Claim.Dropped(joined: true).Map(_ => Optional(Interlocked.Exchange(ref _onDrop, value: null)).Iter(static drop => drop()));
    }

    private static Unit Finished(IMTLCommandBuffer root) {
        Optional(root).Filter(static buffer => buffer.Status is MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued).Iter(static buffer => buffer.Commit());
        return Optional(root).Filter(static buffer => buffer.Status is MTLCommandBufferStatus.Committed or MTLCommandBufferStatus.Scheduled)
            .Iter(static buffer => buffer.WaitUntilCompleted());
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
