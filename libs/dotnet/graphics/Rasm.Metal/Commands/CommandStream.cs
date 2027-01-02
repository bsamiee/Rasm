using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using CommunityToolkit.HighPerformance;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum CommandPurpose { Own, Lent, Rehearsal }

internal sealed class CommandStream : MPSCommandBuffer {
    private enum Submission { Open, Handing, Submitted, Abandoned, Closed }

    internal sealed class Observation {
        private bool _succeeded;

        internal bool Succeeded => Volatile.Read(ref _succeeded);
        internal Task<Fin<Unit>> Ended { get; }
        internal (double GpuStart, double ScheduleStart, double GpuEnd, double ScheduleEnd) Timing { get; private set; }

        internal Observation(IMTLCommandBuffer command) {
            TaskCompletionSource<Fin<Unit>> completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
            Ended = completion.Task;
            IMTLCommandBuffer buffer = command is MPSCommandBuffer wrapped ? wrapped.RootCommandBuffer : command;
            using BaseWrapper? wrapper = ReferenceEquals(buffer, command) ? null : buffer as BaseWrapper;
            ignore(WorkEnd.Follow(buffer, done => _ = completion.TrySetResult(Try.lift(() => done.ToFin(Errors.Closed).Bind(Completed)).Run())));
        }

        private Fin<Unit> Completed(IMTLCommandBuffer command) {
            using BaseWrapper? wrapper = command as BaseWrapper;
            Timing = Try.lift(() => (command.GpuStartTime, command.KernelStartTime, command.GpuEndTime, command.KernelEndTime)).Run().IfFail(static _ => default);
            Fin<Unit> outcome = Outcome(command);
            Volatile.Write(ref _succeeded, outcome.IsSucc);
            return outcome;
        }
    }

    private readonly PacedQueue _queue;
    private readonly CancellationToken _cancellation;
    private readonly List<Observation> _segments = [];
    private readonly List<(NativeHandle Source, Seq<KernelResource> Asked, IMTLBuffer Shared, Func<IMTLBuffer, Func<KernelResource, Fin<object>>> Opened)> _readings = [];
    private readonly TaskCompletionSource<Fin<Unit>> _completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly List<(IMTLResource Resource, bool Written)[]> _touched = [];
    private IMTLCommandBuffer? _root;
    private IMTLComputeCommandEncoder? _dispatching;
    private Action? _onDrop;
    private IO<Unit>? _copyOutput;
    private Action<Fin<Unit>>? _onComplete;
    private Observation _current;
    private Submission _submission;
    private Fin<Unit> _failure = Errors.Closed;
    private Seq<(IMTLSharedEvent Event, ulong Value)> _waits;
    private HashMap<WorkKey, double> _work;
    private double _seconds;
    private double _added;
    private Option<(double Gpu, double Schedule)> _started;

    internal CommandResources Resources { get; } = new();
    internal IMTLCommandBuffer Root => _root ?? throw new ObjectDisposedException(nameof(CommandStream));
    internal (IMTLCommandBuffer Buffer, Observation End) Current => (Root, _current);
    internal CommandCache Cache { get; }
    internal PipelineCache Pipelines { get; }
    internal WorkPace Pace { get; }
    internal CommandPurpose Purpose { get; }
    internal (double Gpu, double Schedule) Took { get; private set; }

    internal CommandStream(
        IMTLCommandBuffer first, TexturePool textures, Action finished, PipelineCache pipelines, PacedQueue queue, WorkPace pace, CommandPurpose purpose, CancellationToken cancellation)
        : base(first) {
        _root = RootCommandBuffer;
        _current = new Observation(_root);
        (Cache, Pipelines, Purpose) = (new CommandCache(textures, Resources, finished), pipelines, purpose);
        (_queue, Pace, _cancellation) = (queue, pace, cancellation);
    }

    internal static Fin<IMTLCommandBuffer> Opened(IMTLCommandQueue queue) {
        using MTLCommandBufferDescriptor descriptor = new() { ErrorOptions = MTLCommandBufferErrorOption.EncoderExecutionStatus };
        return Optional(queue.CreateCommandBuffer(descriptor)).ToFin(Fault.Of(MetalReason.Refused, queue.Device.Name));
    }

    // --- [TRANSFERS]

    internal Fin<Unit> Output(MetalRenderer renderer, Option<IO<Unit>> publishing, Option<IMTLTexture> source, Option<FrameOrder> order, Action<Fin<Unit>> completed)
        => publishing.Match(Some: static work => Some(work), None: () => source.Bind(texture => order.Bind(static held => held.Textures).Map(textures => (Source: texture, Target: textures.Write.Texture, textures.Region))).Traverse(written => Fault.Unless(
            (written.Target.Width, written.Target.Height) == (written.Source.Width, written.Source.Height) && written.Target.ArrayLength >= written.Source.ArrayLength,
            MetalReason.Mismatch, ((written.Source.Width, written.Source.Height, written.Source.ArrayLength), (written.Target.Width, written.Target.Height, written.Target.ArrayLength)))
            .Bind(_ => Transfer(renderer, written.Source, written.Target, written.Region, None))).As())
            .Map(output => {
                _onComplete = completed;
                _copyOutput = output.IfNone(() => IO.pure(unit)).Bind(_ => IO.lift(() => order.Iter(held => held.Signals.Iter(signal =>
                    Settled().Root.EncodeSignal(signal.Event, signal.Value)))));
                return unit;
            });

    internal Fin<IO<Unit>> Transfer(MetalRenderer renderer, IMTLTexture source, IMTLTexture target, Option<Rectangle> region,
        Option<(PixelContent Source, PixelContent Destination)> color)
        => from conversion in FramePresenter.Converted(
               color.Filter(pair => source.PixelFormat != target.PixelFormat || pair.Source != pair.Destination),
               source.PixelFormat, target.PixelFormat)
           let blit = conversion.IsNone && source.PixelFormat == target.PixelFormat && !target.FramebufferOnly
           let type = source.TextureType
           let device = Root.Device
           from supported in Fault.Unless(type is MTLTextureType.k2D or MTLTextureType.k2DArray
               && (blit ? source.Supports(device, MTLTextureUsage.Unknown, type) && target.Supports(device, MTLTextureUsage.Unknown, type)
                   : source.Presentable && source.Supports(device, MTLTextureUsage.ShaderRead, type) && target.Writable(device, type))
               && ((blit && source.Handle == target.Handle) || !source.SharesMemory(target)),
               ImagingReason.Unsupported, (source.PixelFormat, target.PixelFormat, type, target.Usage))
           let bounds = new Rectangle(0, 0, (int)nuint.Min(source.Width, target.Width), (int)nuint.Min(source.Height, target.Height))
           let clip = Rectangle.Intersect(bounds, region.IfNone(bounds))
           select clip is { Width: > 0, Height: > 0 } && source.Handle != target.Handle
               ? blit ? Copied(source, target, clip) : Converted(renderer, source, target, clip, conversion)
               : IO.pure(unit);

    private IO<Unit> Copied(IMTLTexture source, IMTLTexture target, Rectangle clip) {
        MTLOrigin corner = new(clip.X, clip.Y, 0);
        return Blit(pass => toSeq(Range(0, (int)nuint.Min(source.ArrayLength, target.ArrayLength))).Iter(slice =>
            pass.CopyFromTexture(source, (nuint)slice, 0, corner, new MTLSize(clip.Width, clip.Height, 1), target, (nuint)slice, 0, corner)));
    }

    private IO<Unit> Converted(MetalRenderer renderer, IMTLTexture source, IMTLTexture target, Rectangle clip, Option<imaging_present_color> color) {
        PlannedOperation operation = ColorSteps.Stated(new imaging_color_work {
            given = color.Map(static held => held.source.alpha).IfNone(shading_color_alpha.premultiplied), taken = color.Map(static held => held.destination.alpha).IfNone(shading_color_alpha.premultiplied),
            drawn = target.Drawn.Flag, slices = target.TextureType is MTLTextureType.k2DArray ? (uint)target.ArrayLength : 0u,
            left = (uint)clip.X, top = (uint)clip.Y, width = (uint)clip.Width, height = (uint)clip.Height,
        }, [(uint)source.Width, (uint)source.Height, (uint)source.ArrayLength], new PlannedSource(Some(source)), color.Map(static held => ColorStep.Of(imaging_color_step_code.present_step, held)).ToSeq());
        return IO.lift(() => target.Dimensions.Bind(size => GraphicsSession.Record(renderer, this, operation, size,
            [new PlannedResource(operation.Read[0].Role, Some<IMTLResource>(source))], [new PlannedResource(operation.Written[0], Some<IMTLResource>(target))]))).Map(static _ => unit);
    }

    // --- [READINGS]

    internal IO<IMTLBuffer> Histogram(MPSImage target, HistogramScale scale)
        => Shared(target.Texture.Device, (nuint)scale.Bins * HistogramScale.Planes * sizeof(uint))
            .Map(buffer => {
                if (Purpose is CommandPurpose.Lent)
                    return Resources.Hold(buffer);

                _readings.Add((target.Handle, [], buffer, shared => {
                    Fin<object> counts = Statistics.Histogram(shared, scale);
                    return _ => counts;
                }
                ));
                return buffer;
            }).BracketFail();

    internal IO<Unit> Reading(Picture.Measured asked, MPSImage source)
        => IO.lift(() => _readings.FindIndex(row => row.Source == source.Handle)).Bind(index => index >= 0
            ? IO.lift(() => ignore(_readings[index] = _readings[index] with { Asked = _readings[index].Asked.Add(asked) }))
            : Copied(source.Texture).Bind(copy => IO.lift(() => _readings.Add((source.Handle, [asked], copy.Shared, shared => {
                ReadOnlyMemory2D<Vector4> texels = Framed(shared, copy.Extent, new PixelContent.Values()).View;
                return read => read is Picture.Measured measured ? Statistics.Read(measured, texels) : Fault.Of(ImagingReason.Unsupported, read.GetType());
            }
            )))).BracketFail());

    internal IO<Unit> Reading(KernelRows asked, BufferRange source)
        => (from length in IO.lift(() => (long)asked.Count * asked.Stride is >= 0L and <= int.MaxValue and var bytes
                ? Fin.Succ((int)bytes) : Fault.Of(MetalReason.Oversize, (asked.Count, asked.Stride)))
            from shared in Shared(source.Buffer.Device, nuint.Max(1, (nuint)length))
            from copied in when(length > 0, Blit(blit => blit.CopyFromBuffer(source.Buffer, source.Offset, shared, 0, (nuint)length))).As()
            from added in IO.lift(() => _readings.Add((default, [asked], shared, held => _ => Rows(held, length))))
            select unit).BracketFail();

    private static unsafe Fin<object> Rows(IMTLBuffer shared, int length) => (ReadOnlyMemory<byte>)new ReadOnlySpan<byte>((void*)shared.Contents, length).ToArray();

    internal IO<(IMTLBuffer Shared, PixelExtent Extent)> Copied(IMTLTexture source)
        => from texel in IO.lift(() => Fault.Unless(source is { PixelFormat: MTLPixelFormat.RGBA32Float or MTLPixelFormat.R32Uint, TextureType: MTLTextureType.k2D },
               ImagingReason.Unsupported, (source.PixelFormat, source.TextureType)).Bind(_ => TexturePool.TexelBytes(source.PixelFormat)))
           from extent in IO.lift(source.Dimensions)
           let row = (nuint)extent.Width * (nuint)texel
           from shared in Shared(source.Device, row * (nuint)extent.Height)
           from copied in Blit(blit => blit.CopyFromTexture(source, 0, 0, default, new MTLSize(extent.Width, extent.Height, 1), shared, 0, row, 0))
           select (shared, extent);

    internal Fin<T> Measured<T>(Reading<T> reading) {
        System.Collections.Generic.HashSet<KernelResource> wanted = new(reading.Reads, ReferenceEqualityComparer.Instance);
        HashMap<KernelResource, Fin<object>> found = toHashMap(
            from row in toSeq(_readings)
            let asked = row.Asked.Filter(wanted.Contains)
            where !asked.IsEmpty
            let read = row.Opened(row.Shared)
            from resource in asked
            select (resource, read(resource)));
        return reading.From(asked => found.Find(asked).IfNone(() => Fault.Of(MetalReason.Missing, asked.GetType())));
    }

    internal static IO<IMTLBuffer> Shared(IMTLDevice device, nuint bytes)
        => use(IO.lift(() => Optional(device.CreateBuffer(bytes, MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, bytes))));

    internal static unsafe PixelFrame Framed(IMTLBuffer shared, PixelExtent extent, PixelContent content)
        => new(default, extent, extent, content, block => new ReadOnlySpan<float>((void*)shared.Contents, block.Length).CopyTo(block));

    internal static unsafe Fin<PixelFrame> Numbered(IMTLBuffer shared, PixelExtent extent, PixelContent content)
        => PixelFrame.Integers(new ReadOnlySpan<uint>((void*)shared.Contents, extent.Width * extent.Height).ToArray().AsMemory().AsMemory2D(extent.Height, extent.Width), extent)
            .Map(frame => frame.As(content));

    // --- [ENCODERS]

    internal IO<Lifetime<ComputeProgram>> Kernel(KernelRecord record) => IO.lift(() => Pipelines.Kernel(record, compiles: Purpose is not CommandPurpose.Lent));

    internal IO<Unit> Blit(Action<IMTLBlitCommandEncoder> encode, [CallerMemberName] string operation = "")
        => use(static () => new NSAutoreleasePool()).Bind(_ => Encoded(() => Settled().Root.BlitCommandEncoder, encode, operation)).Bracket();

    internal static IO<Unit> Encoded<T>(Func<T?> open, Action<T> encode, object subject) where T : class, IMTLCommandEncoder
        => IO.lift(() => Optional(open()).ToFin(Fault.Of(MetalReason.Refused, subject)))
            .Using(pass => IO.lift(() => encode(pass)), static pass => IO.lift(pass.EndEncoding).Ensuring(IO.lift(pass.Dispose)));

    internal Fin<IMTLComputeCommandEncoder> Dispatching(WorkKey work, double threads, (IMTLResource Resource, bool Written)[] touched) {
        ignore(Spent(work, threads));
        return Optional(_dispatching ??= Root.ComputeCommandEncoderDispatch(MTLDispatchType.Concurrent)).ToFin(Fault.Of(MetalReason.Refused, work.Function))
            .Map(pass => {
                if (_touched.Count > 0 && ReferenceEquals(_touched[^1], touched))
                    return pass;
                if (_touched.Exists(prior => Conflicts(prior, touched))) {
                    pass.MemoryBarrier(MTLBarrierScope.Textures | MTLBarrierScope.Buffers);
                    _touched.Clear();
                }

                _touched.Add(touched);
                return pass;
            });
    }

    private static bool Conflicts((IMTLResource Resource, bool Written)[] prior, (IMTLResource Resource, bool Written)[] next)
        => System.Array.Exists(prior, held => System.Array.Exists(next, use => (held.Written || use.Written) && held.Resource.SharesMemory(use.Resource)));

    internal IMTLRenderCommandEncoder? Drawing(WorkKey work, double texels, IMTLTexture target, MTLLoadAction load) {
        ignore(Spent(work, texels));
        using MTLRenderPassDescriptor pass = new();
        MTLRenderPassColorAttachmentDescriptor color = pass.ColorAttachments[0];
        (color.Texture, color.LoadAction, color.StoreAction) = (target, load, MTLStoreAction.Store);
        return Settled().Root.CreateRenderCommandEncoder(pass);
    }

    internal CommandStream Settled() {
        using IMTLComputeCommandEncoder? pass = Interlocked.Exchange(ref _dispatching, value: null);
        pass?.EndEncoding();
        _touched.Clear();
        return this;
    }

    // --- [SUBMISSION]

    public override void Commit() => ignore(IO.liftVAsync(HandedAsync).Run());

    internal CommandStream Written() {
        Interlocked.Exchange(ref _copyOutput, value: null)?.Run();
        return Settled();
    }

    internal async ValueTask<Unit> HandedAsync() {
        if (Interlocked.CompareExchange(ref _submission, Submission.Handing, Submission.Open) is not Submission.Open)
            return unit;
        try {
            using (NSAutoreleasePool pool = new())
                ignore(Written());

            if (Purpose is CommandPurpose.Own)
                _ = await _queue.CommitAsync(Root, _work, _added, Pace, Following(base.Commit), _cancellation).ConfigureAwait(false);
        } catch (Exception error) {
            _failure = LanguageExt.Common.Error.New(error);
            _ = Interlocked.Exchange(ref _submission, Submission.Abandoned);
            Dispose();
            throw;
        }

        _ = PublishAsync(_current, unit);
        if (Interlocked.Exchange(ref _submission, Submission.Submitted) is Submission.Closed || Purpose is not CommandPurpose.Own)
            Dispose();
        return unit;
    }

    internal Unit After(Seq<(IMTLSharedEvent Event, ulong Value)> waits) {
        _waits = Purpose is CommandPurpose.Own ? waits : [];
        return Purpose is CommandPurpose.Lent ? waits.Iter(signal => Settled().Root.EncodeWait(signal.Event, signal.Value)) : unit;
    }

    private Action Following(Action commit)
        => () => {
            Seq<(IMTLSharedEvent Event, ulong Value)> waits = _waits;
            _waits = [];
            ignore(waits.IsEmpty ? unit : Opened(Root.CommandQueue).Map(gate => {
                using (gate) {
                    ignore(waits.Iter(signal => gate.EncodeWait(signal.Event, signal.Value)));
                    gate.Commit();
                }

                return unit;
            }).ThrowIfFail());
            commit();
        };

    private async Task PublishAsync(Observation root, Fin<Unit> handed) {
        Fin<Unit> final = await root.Ended.ConfigureAwait(false);
        Fin<Unit> joined = await Joined().RunSafeAsync().ConfigureAwait(false);
        using NSAutoreleasePool pool = new();
        Fin<Unit> outcome = (joined, handed.Bind(_ => final)).Apply(static (_, _) => unit).As();
        (double GpuStart, double ScheduleStart, double GpuEnd, double ScheduleEnd) timing = root.Timing;
        (double gpu, double schedule) = _started.IfNone((timing.GpuStart, timing.ScheduleStart));
        Took = (PacedQueue.Seconds(gpu, timing.GpuEnd), PacedQueue.Seconds(schedule, timing.ScheduleEnd));
        _ = Interlocked.Exchange(ref _onDrop, value: null);
        _completion.TrySetResult((
            outcome,
            Try.lift(() => Interlocked.Exchange(ref _onComplete, value: null)?.Invoke(outcome)).Run(),
            Try.lift(() => Cache.Release(published: outcome.IsSucc && Purpose is not CommandPurpose.Rehearsal)).Run())
            .Apply(static (_, _, _) => unit).As());
    }

    internal static Task<Fin<Unit>> EndAsync(IMTLCommandBuffer command) {
        return command switch {
            CommandStream stream => stream._completion.Task,
            { Handle: var handle } when handle == NativeHandle.Zero => Task.FromResult<Fin<Unit>>(Errors.Closed),
            { Status: MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued } => new Observation(command).Ended,
            { Status: MTLCommandBufferStatus.Completed or MTLCommandBufferStatus.Error } => Task.FromResult(Outcome(command)),
            MPSCommandBuffer wrapped => WaitAsync(wrapped.RootCommandBuffer),
            _ => WaitAsync(Runtime.GetINativeObject<IMTLCommandBuffer>(command.Handle, owns: false) ?? throw new ObjectDisposedException(nameof(command))),
        };

        static Task<Fin<Unit>> WaitAsync(IMTLCommandBuffer running) => Task.Run(() => {
            using NSAutoreleasePool pool = new();
            using BaseWrapper? wrapper = running as BaseWrapper;
            running.WaitUntilCompleted();
            return Outcome(running);
        }, CancellationToken.None);
    }

    private static Fin<Unit> Outcome(IMTLCommandBuffer buffer)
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

    // --- [SEGMENTS]

    public override void CommitAndContinue() {
        using NSAutoreleasePool pool = new();
        ignore(Fault.Unless(Purpose is CommandPurpose.Own, MetalReason.Unsupported, Purpose).ThrowIfFail());
        ignore(Settled());
        ignore(IO.liftVAsync(() => _queue.CommitAsync(Root, _work, _added, Pace, Following(base.CommitAndContinue), _cancellation)).Run());
        _segments.Add(_current);
        using BaseWrapper? submitted = Interlocked.Exchange(ref _root, RootCommandBuffer) as BaseWrapper;
        _current = new Observation(Root);
        (_work, _seconds, _added) = ([], 0d, 0d);
    }

    internal Unit Spent(WorkKey work, double threads) {
        double seconds = _queue.Predicted(work, threads);
        ignore(Purpose is CommandPurpose.Own && _seconds > 0d && _seconds + seconds > Pace.Slice.TotalSeconds ? Continued(0d) : this);
        _work = _work.AddOrUpdate(work, held => held + threads, threads);
        _seconds += seconds;
        return unit;
    }

    internal Unit Added(double seconds) {
        _seconds += seconds;
        _added += seconds;
        return unit;
    }

    internal CommandStream Continued(double seconds) {
        ignore(Added(seconds));
        CommitAndContinue();
        return this;
    }

    internal Seq<MTLRegion> Regions(WorkKey work, nuint width, nuint height, MTLSize step, double threads = 1d) {
        double cells = (Purpose is CommandPurpose.Own ? Pace.Slice.TotalSeconds : double.PositiveInfinity) / _queue.Predicted(work, threads);
        nint rows = nint.Min((nint)height, step.Height);
        return (width, height) switch {
            (0, _) or (_, 0) => [],
            _ => Tiled(nint.Max(nint.CreateSaturating(cells), nint.Min((nint)width, step.Width) * rows)),
        };

        Seq<MTLRegion> Tiled(nint most) {
            nint wide = Aligned((nint)width, most / rows, step.Width);
            nint tall = Aligned((nint)height, most / wide, step.Height);
            return toSeq(from y in Enumerable.Sequence(nint.Zero, (nint)height - 1, tall)
                         from x in Enumerable.Sequence(nint.Zero, (nint)width - 1, wide)
                         select MTLRegion.Create2D(x, y, nint.Min(wide, (nint)width - x), nint.Min(tall, (nint)height - y)));
        }

        static nint Aligned(nint extent, nint available, nint alignment)
            => available >= extent ? extent : nint.Max(alignment, available / alignment * alignment);
    }

    internal Fin<Unit> Fits(WorkKey work, double threads)
        => Fault.Unless(_queue.Predicted(work, threads) <= Pace.Timeout.TotalSeconds, MetalReason.Timeout, (work.Function, threads));

    internal IO<Unit> Joined()
        => _segments.Count is 0 ? IO.pure(unit)
            : IO.liftAsync(environment => Task.WhenAll(_segments.Select(segment => segment.Ended.WaitAsync(environment.Token))))
                .Bind(results => IO.lift(() => Joined(toSeq(results))));

    private Fin<Unit> Joined(Seq<Fin<Unit>> results) {
        _started = _started || (_segments is [var first, ..] ? Some((Gpu: first.Timing.GpuStart, Schedule: first.Timing.ScheduleStart)) : None);
        _segments.Clear();
        return results.Traverse(identity).As().Map(static _ => unit);
    }

    // --- [CLEANUP]

    internal void OnDrop(Action action) => _onDrop = action;

    private async Task ReleaseReadingsAsync() {
        _ = await _completion.Task.ConfigureAwait(false);
        using NSAutoreleasePool pool = new();
        ignore(CommandResources.Released(toSeq(_readings).Map<IDisposable>(static reading => reading.Shared), [_readings.Clear]));
    }

    protected override void Dispose(bool disposing) {
        Submission state = Interlocked.Exchange(ref _submission, Submission.Closed);
        if (state is Submission.Closed or Submission.Handing)
            return;

        using NSAutoreleasePool pool = new();
        try {
            using BaseWrapper? wrapper = Interlocked.Exchange(ref _root, value: null) as BaseWrapper;
            if (state is not Submission.Submitted && _current is not null) {
                _ = Interlocked.Exchange(ref _copyOutput, value: null);
                _ = Interlocked.Exchange(ref _onComplete, value: null);
                Fin<Unit> failure = (_failure, Try.lift(() => ignore(Settled())).Run(),
                    Try.lift(() => Interlocked.Exchange(ref _onDrop, value: null)?.Invoke()).Run()).Apply(static (_, _, _) => unit).As();
                _ = PublishAsync(_current, failure);
            }
            if (_readings.Count is not 0)
                _ = ReleaseReadingsAsync();
        } finally {
            base.Dispose(disposing);
        }
    }
}
