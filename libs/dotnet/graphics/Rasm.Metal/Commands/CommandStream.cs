using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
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

namespace Rasm.Metal.Commands;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CommandStream : MPSCommandBuffer {
    private const long WatchdogBudget = 1L << 30;

    private static readonly ConditionalWeakTable<IMTLCommandBuffer, Lazy<Task<Fin<Unit>>>> s_submissions = [];

    private readonly List<Func<Fin<Unit>>> _completions = [];
    private readonly List<(IMTLCommandBuffer Buffer, Task<Fin<Unit>> Completion)> _segments = [];
    private readonly Dictionary<NativeHandle, (Seq<PixelPass.Measured> Readings, IMTLBuffer Shared, Either<Scope.Histogram, PixelExtent> Layout)> _readings = [];
    private readonly TaskCompletionSource<Fin<Unit>> _completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private IMTLComputeCommandEncoder? _dispatching;
    private Action? _onDrop;
    private IO<Unit>? _copyOutput;
    private Action<IMTLCommandBuffer, Fin<Unit>>? _onComplete;
    private int _submission;
    private long _spent;

    internal CommandStream(IMTLCommandBuffer first, CommandResources resources) : base(first) => Resources = resources;

    internal CommandResources Resources { get; }

    internal void OnDrop(Action action) => _onDrop = action;

    internal Fin<Unit> Output(IMTLTexture source, Option<FrameTextures> frame, PipelineCache pipelines, Action<IMTLCommandBuffer, Fin<Unit>> completed)
        => frame.Traverse(textures => Validate(source, textures.Write).Map(_ => textures)).As().Map(target => {
            _onComplete = completed;
            Rectangle bounds = new(0, 0, (int)source.Width, (int)source.Height);
            _copyOutput = target.Filter(textures => source.Handle != textures.Write.Handle)
                .Map(textures => (textures.Write, Clip: Rectangle.Intersect(bounds, textures.Region.IfNone(bounds))))
                .Filter(static entry => entry.Clip is { Width: > 0, Height: > 0 }).Match(
                Some: entry => CopyOutput(source, entry.Write, entry.Clip, pipelines),
                None: static () => IO.pure(unit));
            return unit;
        });

    private IO<Unit> CopyOutput(IMTLTexture source, IMTLTexture target, Rectangle clip, PipelineCache pipelines) {
        MTLOrigin origin = new(clip.X, clip.Y, 0);
        MTLSize size = new(clip.Width, clip.Height, 1);
        return source.PixelFormat == target.PixelFormat
            ? Blit(pass => toSeq(Range(0, (int)source.ArrayLength)).Iter(slice =>
                pass.CopyFromTexture(source, (nuint)slice, 0, origin, size, target, (nuint)slice, 0, origin)))
            : (from pool in use(static () => new NSAutoreleasePool())
               from pipeline in use(IO.lift(() => pipelines.Kernel(typeof(CommandStream).Assembly, "present_copy")))
               from copied in Encoded(() => RootCommandBuffer.ComputeCommandEncoder, pass => {
                   IMTLComputePipelineState state = pipeline.Value;
                   pass.SetComputePipelineState(state);
                   pass.SetTexture(target, 0);
                   pass.SetTexture(source, 1);
                   KernelDispatch.Inlined(pass, [new metal_grid_origin { x = (uint)clip.X, y = (uint)clip.Y }], 1);
                   pass.DispatchThreads(size, KernelDispatch.Group(state));
               }, nameof(Commit))
               select copied).Bracket();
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
        using IMTLComputeCommandEncoder? pass = Interlocked.Exchange(ref _dispatching, value: null);
        pass?.EndEncoding();
        return this;
    }

    // --- [SEGMENTS]

    public override void Commit()
        => ignore(Interlocked.Exchange(ref _submission, 1) is 0 ? Submitted() : unit);

    private Unit Submitted() {
        try {
            ignore(Settled());
            Interlocked.Exchange(ref _copyOutput, value: null)?.Run();
            AddCompletedHandler(Completed);
            base.Commit();
            return unit;
        } catch (Exception error) {
            _completion.TrySetResult(LanguageExt.Common.Error.New(error));
            throw;
        }
    }

    private void Completed(IMTLCommandBuffer command) => _ = Publish(command);

    private async Task Publish(IMTLCommandBuffer command) {
        Fin<Unit> final = Try.lift(() => Outcome(command)).Run();
        Fin<Unit> joined = await Joined().RunSafeAsync().ConfigureAwait(false);
        using NSAutoreleasePool pool = new();
        Fin<Unit> outcome = (joined, final).Apply(static (_, _) => unit).As();
        _ = Interlocked.Exchange(ref _onDrop, value: null);
        _completion.TrySetResult((
            outcome,
            Try.lift(() => Interlocked.Exchange(ref _onComplete, value: null)?.Invoke(command, outcome)).Run(),
            Try.lift(() => Resources.Release(outcome.IsSucc)).Run())
            .Apply(static (_, _, _) => unit).As());
    }

    internal static Task<Fin<Unit>> SubmitAsync(IMTLCommandBuffer command)
        => command switch {
            CommandStream stream => stream.Submit(),
            _ => s_submissions.GetValue(command, static held => new Lazy<Task<Fin<Unit>>>(() => SubmitExternal(held))).Value,
        };

    private Task<Fin<Unit>> Submit() {
        Commit();
        return _completion.Task;
    }

    private static Task<Fin<Unit>> SubmitExternal(IMTLCommandBuffer command)
        => command.Status switch {
            MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued => CommitExternal(command),
            MTLCommandBufferStatus.Committed or MTLCommandBufferStatus.Scheduled => Task.Run(() => {
                command.WaitUntilCompleted();
                return Outcome(command);
            }),
            MTLCommandBufferStatus.Completed or MTLCommandBufferStatus.Error => Task.FromResult(Outcome(command)),
        };

    private static Task<Fin<Unit>> CommitExternal(IMTLCommandBuffer command) {
        Task<Fin<Unit>> completion = Completing(command).Task;
        command.Commit();
        return completion;
    }

    private static TaskCompletionSource<Fin<Unit>> Completing(IMTLCommandBuffer command) {
        TaskCompletionSource<Fin<Unit>> completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
        command.AddCompletedHandler(done => completion.TrySetResult(Try.lift(() => Outcome(done)).Run()));
        return completion;
    }

    public override void CommitAndContinue() {
        IMTLCommandBuffer segment = Settled().RootCommandBuffer;
        Task<Fin<Unit>> completion = Completing(segment).Task;
        base.CommitAndContinue();
        _segments.Add((segment, completion));
        _spent = 0L;
    }

    internal Option<(double GpuStart, double ScheduleStart)> FirstTimes { get; private set; }

    internal bool Awaits(Func<Fin<Unit>> completion) => _completions.Contains(completion);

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
            : IO.liftAsync(environment => Task.WhenAll(_segments.Select(static segment => segment.Completion)).WaitAsync(environment.Token))
                .Bind(results => IO.lift(() => Joined(toSeq(results))));

    private Fin<Unit> Joined(Seq<Fin<Unit>> results) {
        using NSAutoreleasePool pool = new();
        FirstTimes = FirstTimes || (_segments is [var first, ..] ? Some((first.Buffer.GpuStartTime, first.Buffer.KernelStartTime)) : None);
        return (results + Drained()).Traverse(identity).As().Map(static _ => unit);
    }

    private Seq<Fin<Unit>> Drained() {
        _segments.AsIterable().Iter(static segment => segment.Buffer.Dispose());
        _segments.Clear();
        Seq<Fin<Unit>> results = toSeq(_completions).Map(static completion => Try.lift(completion).Run()).Strict();
        _completions.Clear();
        return results;
    }

    protected override void Dispose(bool disposing) {
        using NSAutoreleasePool pool = new();
        try {
            _ = disposing ? Closed() : ignore(Retire());
        } finally {
            base.Dispose(disposing);
        }
    }

    private async Task Retire() {
        _ = await Joined().RunSafeAsync().ConfigureAwait(false);
        using NSAutoreleasePool pool = new();
        Released();
    }

    private void Released() {
        try {
            _ = Interlocked.Exchange(ref _onComplete, value: null);
            _readings.Values.AsIterable().Iter(static reading => reading.Shared.Dispose());
            _readings.Clear();
            Interlocked.Exchange(ref _onDrop, value: null)?.Invoke();
        } finally {
            ignore(Resources?.Release(published: false));
        }
    }

    private Unit Closed() {
        try {
            ignore(Settled());
            _ = Interlocked.Exchange(ref _copyOutput, value: null);
            ignore(Volatile.Read(ref _submission) is 0
                ? (Handle != NativeHandle.Zero ? IO.liftAsync(() => SubmitExternal(RootCommandBuffer)).Map(unit) : IO.pure(unit)).Bind(_ => Joined()).RunSafe()
                : IO.liftAsync(() => _completion.Task).Run());
            return unit;
        } finally {
            Released();
        }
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
