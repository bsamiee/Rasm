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
    private enum Submission { Open, Submitted, Abandoned }

    private static readonly ConditionalWeakTable<IMTLCommandBuffer, TaskCompletionSource<Fin<Unit>>> s_submissions = [];

    private readonly PacedQueue _queue;
    private readonly List<(IMTLCommandBuffer Buffer, TaskCompletionSource<Fin<Unit>> Completion)> _segments = [];
    private readonly List<(NativeHandle Source, Seq<KernelResource> Asked, IMTLBuffer Shared, Func<IMTLBuffer, Func<KernelResource, Fin<object>>> Opened)> _readings = [];
    private readonly TaskCompletionSource<Fin<Unit>> _completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly System.Collections.Generic.HashSet<(IMTLResource Resource, bool Written)[]> _touched = [];
    private IMTLComputeCommandEncoder? _dispatching;
    private Action? _onDrop;
    private IO<Unit>? _copyOutput;
    private Action<(double GpuStart, double ScheduleStart, double GpuEnd, double ScheduleEnd), Fin<Unit>>? _onComplete;
    private Submission _submission;
    private int _closed;
    private int _publishing;
    private CancellationToken _cancellation;
    private Seq<(IMTLSharedEvent Event, ulong Value)> _waits;
    private HashMap<WorkKey, double> _work;
    private double _seconds;
    private double _added;

    internal CommandResources Resources { get; }

    internal PipelineCache Pipelines { get; }

    internal WorkPace Pace { get; }

    internal CommandPurpose Purpose { get; }

    internal Option<(double GpuStart, double ScheduleStart)> FirstTimes { get; private set; }

    internal CommandStream(
        IMTLCommandBuffer first, CommandResources resources, PipelineCache pipelines, PacedQueue queue, WorkPace pace, CommandPurpose purpose, CancellationToken cancellation)
        : base(first) {
        (Resources, Pipelines, Purpose) = (resources, pipelines, purpose);
        (_queue, Pace, _cancellation) = (queue, pace, cancellation);
        ignore(purpose is CommandPurpose.Lent ? Followed(first) : unit);
    }

    [Description("Holds what a host's commands read until they end or are dropped. This stream retains them, so it is closed as soon as they are written, and they never wait for themselves")]
    private Unit Followed(IMTLCommandBuffer commands) => WorkEnd.Follow(commands, done => done.Match(Some: Completed, None: () => _ = PublishAsync(Errors.Closed, default)));

    internal static Fin<IMTLCommandBuffer> Opened(IMTLCommandQueue queue) {
        using MTLCommandBufferDescriptor descriptor = new() { ErrorOptions = MTLCommandBufferErrorOption.EncoderExecutionStatus };
        return Optional(queue.CreateCommandBuffer(descriptor)).ToFin(Fault.Of(MetalReason.Refused, queue.Device.Name));
    }

    // --- [TRANSFERS]

    internal Fin<Unit> Output(Option<IO<Unit>> publishing, Option<IMTLTexture> source, Option<FrameOrder> order,
        Action<(double GpuStart, double ScheduleStart, double GpuEnd, double ScheduleEnd), Fin<Unit>> completed)
        => publishing.Match(Some: static work => Some(work), None: () => source.Bind(texture => order.Bind(static held => held.Textures).Map(textures => (Source: texture, Target: textures.Write.Texture, textures.Region))).Traverse(written => Fault.Unless(
            (written.Target.Width, written.Target.Height) == (written.Source.Width, written.Source.Height) && written.Target.ArrayLength >= written.Source.ArrayLength,
            MetalReason.Mismatch, ((written.Source.Width, written.Source.Height, written.Source.ArrayLength), (written.Target.Width, written.Target.Height, written.Target.ArrayLength)))
            .Bind(_ => Transfer(written.Source, written.Target, written.Region, None))).As())
            .Map(output => {
                _onComplete = completed;
                _copyOutput = output.IfNone(() => IO.pure(unit)).Bind(_ => IO.lift(() => order.Iter(held => held.Signals.Iter(signal =>
                    Settled().RootCommandBuffer.EncodeSignal(signal.Event, signal.Value)))));
                return unit;
            });

    internal Fin<IO<Unit>> Transfer(IMTLTexture source, IMTLTexture target, Option<Rectangle> region,
        Option<(PixelContent Source, PixelContent Destination)> color)
        => from conversion in FramePresenter.Converted(
               color.Filter(pair => source.PixelFormat != target.PixelFormat || pair.Source != pair.Destination),
               source.PixelFormat, target.PixelFormat)
           let blit = conversion.IsNone && source.PixelFormat == target.PixelFormat && !target.FramebufferOnly
           let type = source.TextureType
           let drawn = target.Drawn && type is MTLTextureType.k2D
           let device = RootCommandBuffer.Device
           from supported in Fault.Unless(type is MTLTextureType.k2D or MTLTextureType.k2DArray
               && source.Supports(device, blit ? MTLTextureUsage.Unknown : MTLTextureUsage.ShaderRead, type)
               && target.Supports(device, blit ? MTLTextureUsage.Unknown : drawn ? MTLTextureUsage.RenderTarget : MTLTextureUsage.ShaderWrite, type)
               && (blit || (PresentationFormat(source.PixelFormat) && (drawn || PresentationFormat(target.PixelFormat))))
               && ((blit && source.Handle == target.Handle) || !source.SharesStorage(target)),
               ImagingReason.Unsupported, (source.PixelFormat, target.PixelFormat, type, target.Usage))
           let bounds = new Rectangle(0, 0, (int)nuint.Min(source.Width, target.Width), (int)nuint.Min(source.Height, target.Height))
           let clip = Rectangle.Intersect(bounds, region.IfNone(bounds))
           select clip is { Width: > 0, Height: > 0 } && source.Handle != target.Handle
               ? Copied(source, target, clip, conversion, blit)
               : IO.pure(unit);

    private IO<Unit> Copied(IMTLTexture source, IMTLTexture target, Rectangle clip, Option<Present_color> color, bool blit) {
        MTLOrigin origin = new(clip.X, clip.Y, 0);
        MTLSize size = new(clip.Width, clip.Height, 1);
        nuint slices = nuint.Min(source.ArrayLength, target.ArrayLength);
        bool layered = source.TextureType is MTLTextureType.k2DArray;
        bool whole = clip.Location.IsEmpty && (source.Width, source.Height) == (target.Width, target.Height) && ((nuint)clip.Width, (nuint)clip.Height) == (source.Width, source.Height);
        return (blit, whole) switch {
            (true, true) => Blit(pass => pass.Copy(source, 0, 0, target, 0, 0, slices, 1)),
            (true, false) => Blit(pass => toSeq(Range(0, (int)slices)).Iter(slice => pass.CopyFromTexture(source, (nuint)slice, 0, origin, size, target, (nuint)slice, 0, origin))),
            _ when target.Drawn => Drawn(color.IfNone(static () => new Present_color {
                source = new metal_pixel_encoding { alpha = metal_pixel_alpha.premultiplied },
                destination = new metal_pixel_encoding { alpha = metal_pixel_alpha.premultiplied },
            })),
            _ => color.Match(
                Some: conversion => Dispatched(KernelRecord.Of(conversion).Called(layered ? ShaderFunction.ImagingPresentConvertArray : ShaderFunction.ImagingPresentConvert) with { Constants = Alpha(conversion) }),
                None: () => Dispatched(new KernelRecord(layered ? ShaderFunction.ImagingPresentCopyArray : ShaderFunction.ImagingPresentCopy))),
        };

        IO<Unit> Drawn(Present_color conversion) {
            KernelRecord step = KernelRecord.Stitched([KernelRecord.Of(conversion).Called(ShaderFunction.ImagingPresentStep)]) with { Constants = Alpha(conversion) };
            return step.Draw(this, target, source, coverage: Some(new MTLRegion(origin, size)));
        }

        static Seq<(int Index, uint Value)> Alpha(Present_color conversion) => [(InternalMetalTypes.present_constant_alpha, (uint)conversion.destination.alpha)];

        IO<Unit> Dispatched(KernelRecord record)
            => record.Encode(this, [Some(target), Some(source)], coverage: Some(new MTLRegion(origin, new MTLSize(size.Width, size.Height, (nint)slices))));
    }

    internal static bool PresentationFormat(MTLPixelFormat format)
        => format is MTLPixelFormat.RGBA32Float or MTLPixelFormat.RGBA16Float or MTLPixelFormat.RGBA8Unorm or MTLPixelFormat.BGRA8Unorm;

    // --- [READINGS]

    [Description("Buffer the counts of a histogram go into, which its reading is answered from")]
    internal IO<IMTLBuffer> Histogram(MPSImage target, HistogramScale scale)
        => Shared(target.Texture.Device, (nuint)scale.Bins * (nuint)HistogramScale.Planes * sizeof(uint))
            .Map(buffer => {
                _readings.Add((target.Handle, [], buffer, shared => {
                    Fin<object> counts = Fin.Succ<object>(Statistics.Histogram(shared, scale));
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
        => from length in IO.lift(() => (long)asked.Count * asked.Stride is >= 0L and <= int.MaxValue and var bytes ? Fin.Succ((int)bytes) : Fault.Of(MetalReason.Oversize, (asked.Count, asked.Stride)))
           from kept in (from shared in Shared(source.Buffer.Device, nuint.Max(1, (nuint)length))
                         from copied in length is 0 ? IO.pure(unit) : Blit(blit => blit.CopyFromBuffer(source.Buffer, source.Offset, shared, 0, (nuint)length))
                         from added in IO.lift(() => _readings.Add((default, [asked], shared, held => _ => Rows(held, length))))
                         select unit).BracketFail()
           select kept;

    private static unsafe Fin<object> Rows(IMTLBuffer shared, int length) => Fin.Succ<object>((ReadOnlyMemory<byte>)new ReadOnlySpan<byte>((void*)shared.Contents, length).ToArray());

    internal IO<(IMTLBuffer Shared, PixelExtent Extent)> Copied(IMTLTexture source)
        => from texel in IO.lift(() => Fault.Unless(source is { PixelFormat: MTLPixelFormat.RGBA32Float or MTLPixelFormat.R32Uint, TextureType: MTLTextureType.k2D },
               ImagingReason.Unsupported, (source.PixelFormat, source.TextureType)).Bind(_ => TexturePool.TexelBytes(source.PixelFormat)))
           from extent in IO.lift(() => PixelExtent.Validated((int)source.Width, (int)source.Height))
           let row = (nuint)extent.Width * (nuint)texel
           from shared in Shared(source.Device, row * (nuint)extent.Height)
           from copied in Blit(blit => blit.CopyFromTexture(source, 0, 0, default, new MTLSize(extent.Width, extent.Height, 1), shared, 0, row, 0))
           select (shared, extent);

    internal Fin<T> Measured<T>(Reading<T> reading)
        => Outcome(this).Bind(_ => {
            HashMap<KernelResource, Fin<object>> found = toHashMap(
                from row in toSeq(_readings)
                let asked = row.Asked.Filter(held => reading.Reads.Exists(wanted => ReferenceEquals(wanted, held))).Strict()
                where !asked.IsEmpty
                let read = row.Opened(row.Shared)
                from resource in asked
                select (resource, read(resource)));
            return reading.From(asked => found.Find(asked).IfNone(() => Fault.Of(MetalReason.Missing, asked.GetType())));
        });

    internal static IO<IMTLBuffer> Shared(IMTLDevice device, nuint bytes)
        => use(IO.lift(() => Optional(device.CreateBuffer(bytes, MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, bytes))));

    internal static unsafe PixelFrame Framed(IMTLBuffer shared, PixelExtent extent, PixelContent content)
        => new(default, extent, extent, content, block => new ReadOnlySpan<float>((void*)shared.Contents, block.Length).CopyTo(block));

    internal static unsafe Fin<PixelFrame> Numbered(IMTLBuffer shared, PixelExtent extent, PixelContent content)
        => PixelFrame.Integers(new ReadOnlySpan<uint>((void*)shared.Contents, extent.Width * extent.Height).ToArray().AsMemory().AsMemory2D(extent.Height, extent.Width), extent)
            .Map(frame => frame.As(content));

    // --- [PIPELINES]

    internal IO<Lifetime<ComputeProgram>> Kernel(KernelRecord record) => Pipelines.Kernel(record, compiles: Purpose is not CommandPurpose.Lent);

    internal IO<Lifetime<IMTLRenderPipelineState>> Drawing(KernelRecord record, MTLPixelFormat target) => Pipelines.Drawing(record, target, compiles: Purpose is not CommandPurpose.Lent);

    // --- [ENCODERS]

    internal IO<Unit> Blit(Action<IMTLBlitCommandEncoder> encode, [CallerMemberName] string operation = "")
        => use(static () => new NSAutoreleasePool()).Bind(_ => Encoded(() => Settled().RootCommandBuffer.BlitCommandEncoder, encode, operation)).Bracket();

    internal static IO<Unit> Encoded<T>(Func<T?> open, Action<T> encode, object subject) where T : class, IMTLCommandEncoder
        => IO.lift(() => Optional(open()).ToFin(Fault.Of(MetalReason.Refused, subject)))
            .Using(pass => IO.lift(() => encode(pass)), static pass => IO.lift(pass.EndEncoding).Ensuring(IO.lift(pass.Dispose)));

    internal Fin<IMTLComputeCommandEncoder> Dispatching(WorkKey work, double threads, (IMTLResource Resource, bool Written)[] touched) {
        ignore(Spent(work, threads));
        return Optional(_dispatching ??= RootCommandBuffer.ComputeCommandEncoderDispatch(MTLDispatchType.Concurrent)).ToFin(Fault.Of(MetalReason.Refused, work.Function))
            .Map(pass => {
                ignore(_touched.Any(prior => !ReferenceEquals(prior, touched) && Conflicts(prior, touched)) ? Ordered(pass) : unit);
                _ = _touched.Add(touched);
                return pass;
            });
    }

    private Unit Ordered(IMTLComputeCommandEncoder pass) {
        pass.MemoryBarrier(MTLBarrierScope.Textures | MTLBarrierScope.Buffers);
        _touched.Clear();
        return unit;
    }

    private static bool Conflicts((IMTLResource Resource, bool Written)[] prior, (IMTLResource Resource, bool Written)[] next)
        => System.Array.Exists(prior, held => System.Array.Exists(next, use => (held.Written || use.Written) && held.Resource.SharesMemory(use.Resource)));

    internal IMTLRenderCommandEncoder? Drawing(WorkKey work, double texels, IMTLTexture target, MTLLoadAction load) {
        ignore(Spent(work, texels));
        using MTLRenderPassDescriptor pass = new();
        MTLRenderPassColorAttachmentDescriptor color = pass.ColorAttachments[0];
        (color.Texture, color.LoadAction, color.StoreAction) = (target, load, MTLStoreAction.Store);
        return Settled().RootCommandBuffer.CreateRenderCommandEncoder(pass);
    }

    internal CommandStream Settled() {
        using IMTLComputeCommandEncoder? pass = Interlocked.Exchange(ref _dispatching, value: null);
        pass?.EndEncoding();
        _touched.Clear();
        return this;
    }

    // --- [SUBMISSION]

    public override void Commit() => ignore(Handed());

    internal Unit Handed()
        => Interlocked.CompareExchange(ref _submission, Submission.Submitted, Submission.Open) is Submission.Open ? Submitted() : unit;

    internal CommandStream Written() {
        Interlocked.Exchange(ref _copyOutput, value: null)?.Run();
        return Settled();
    }

    private Unit Submitted() {
        using NSAutoreleasePool pool = new();
        _cancellation = CancellationToken.None;
        try {
            ignore(Written());
            return Purpose is CommandPurpose.Own ? Committed() : unit;
        } catch (Exception error) when (Purpose is CommandPurpose.Own) {
            Fin<Unit> failure = LanguageExt.Common.Error.New(error);
            _ = PublishAsync((failure, Try.lift(() => ignore(Settled())).Run()).Apply(static (_, _) => unit).As(), default);
            throw;
        } catch {
            _submission = Submission.Abandoned;
            throw;
        }

        Unit Committed() {
            AddCompletedHandler(Completed);
            return _queue.Commit(RootCommandBuffer, _work, _added, Pace, Following(base.Commit), _cancellation);
        }
    }

    internal Unit After(Seq<(IMTLSharedEvent Event, ulong Value)> waits) {
        _waits = Purpose is CommandPurpose.Own ? waits : [];
        return Purpose is CommandPurpose.Lent ? waits.Iter(signal => Settled().RootCommandBuffer.EncodeWait(signal.Event, signal.Value)) : unit;
    }

    private Action Following(Action commit)
        => () => {
            Seq<(IMTLSharedEvent Event, ulong Value)> waits = _waits;
            _waits = [];
            ignore(waits.IsEmpty ? unit : Opened(RootCommandBuffer.CommandQueue).Map(gate => {
                using (gate) {
                    ignore(waits.Iter(signal => gate.EncodeWait(signal.Event, signal.Value)));
                    gate.Commit();
                }
                return unit;
            }).ThrowIfFail());
            commit();
        };

    private void Completed(IMTLCommandBuffer command) {
        using NSAutoreleasePool pool = new();
        Fin<Unit> outcome = Try.lift(() => Outcome(command)).Run();
        (double GpuStart, double ScheduleStart, double GpuEnd, double ScheduleEnd) timing = Try.lift(() =>
            (command.GpuStartTime, command.KernelStartTime, command.GpuEndTime, command.KernelEndTime)).Run().IfFail(static _ => default);
        _ = PublishAsync(outcome, timing);
    }

    private async Task PublishAsync(Fin<Unit> final, (double GpuStart, double ScheduleStart, double GpuEnd, double ScheduleEnd) timing) {
        if (Interlocked.Exchange(ref _publishing, 1) is not 0)
            return;

        Fin<Unit> joined = await Joined().RunSafeAsync().ConfigureAwait(false);
        using NSAutoreleasePool pool = new();
        Fin<Unit> outcome = (joined, final).Apply(static (_, _) => unit).As();
        _ = Interlocked.Exchange(ref _onDrop, value: null);
        _completion.TrySetResult((
            outcome,
            Try.lift(() => Interlocked.Exchange(ref _onComplete, value: null)?.Invoke(timing, outcome)).Run(),
            Try.lift(() => Resources.Release(published: outcome.IsSucc && _submission is Submission.Submitted)).Run())
            .Apply(static (_, _, _) => unit).As());
    }

    internal static Task<Fin<Unit>> SubmitAsync(IMTLCommandBuffer command, CancellationToken cancellationToken = default) {
        if (command is CommandStream stream) {
            stream.Commit();
            return stream._completion.Task.WaitAsync(cancellationToken);
        }

        if (s_submissions.TryGetValue(command, out TaskCompletionSource<Fin<Unit>>? pending))
            return pending.Task.WaitAsync(cancellationToken);

        TaskCompletionSource<Fin<Unit>> completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<Fin<Unit>> submission = s_submissions.GetOrAdd(command, completion);
        if (ReferenceEquals(submission, completion)) {
            Fin<Unit> started = Try.lift(() => {
                MTLCommandBufferStatus status = command.Status;
                if (status is MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued) {
                    ObserveCompletion(command, completion);
                    command.Commit();
                } else {
                    _ = ObserveExternalAsync(status);
                }
            }).Run();
            if (started is Fin<Unit>.Fail(var error))
                _ = completion.TrySetResult(error);
        }

        return submission.Task.WaitAsync(cancellationToken);

        async Task ObserveExternalAsync(MTLCommandBufferStatus status)
            => _ = completion.TrySetResult((await IO.liftAsync(() => ObserveAsync(command, status)).RunSafeAsync().ConfigureAwait(false)).Flatten());
    }

    private static Task<Fin<Unit>> ObserveAsync(IMTLCommandBuffer command, MTLCommandBufferStatus status)
        => status switch {
            MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued => Task.FromResult<Fin<Unit>>(unit),
            MTLCommandBufferStatus.Committed or MTLCommandBufferStatus.Scheduled => Task.Run(() => {
                using NSAutoreleasePool pool = new();
                command.WaitUntilCompleted();
                return Outcome(command);
            }, CancellationToken.None),
            MTLCommandBufferStatus.Completed or MTLCommandBufferStatus.Error => Task.FromResult(Outcome(command)),
        };

    private static void ObserveCompletion(IMTLCommandBuffer command, TaskCompletionSource<Fin<Unit>> completion)
        => command.AddCompletedHandler(done => {
            using NSAutoreleasePool pool = new();
            _ = completion.TrySetResult(Try.lift(() => Outcome(done)).Run());
        });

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

    // --- [SEGMENTS]

    public override void CommitAndContinue() {
        using NSAutoreleasePool pool = new();
        ignore(Fault.Unless(Purpose is CommandPurpose.Own, MetalReason.Unsupported, Purpose).ThrowIfFail());
        IMTLCommandBuffer segment = Settled().RootCommandBuffer;
        TaskCompletionSource<Fin<Unit>> completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
        ObserveCompletion(segment, completion);
        ignore(_queue.Commit(segment, _work, _added, Pace, Following(base.CommitAndContinue), _cancellation));
        _segments.Add((segment, completion));
        (_work, _seconds, _added) = ([], 0d, 0d);
    }

    internal Unit Spent(WorkKey work, double threads) {
        double seconds = _queue.Timings.Predicted(work, threads);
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
        double cells = (Purpose is CommandPurpose.Own ? Pace.Slice.TotalSeconds : double.PositiveInfinity) / _queue.Timings.Predicted(work, threads);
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
        => Fault.Unless(_queue.Timings.Predicted(work, threads) <= Pace.Timeout.TotalSeconds, MetalReason.Timeout, (work.Function, threads));

    internal IO<Unit> Joined()
        => _segments.Count is 0 ? IO.pure(unit)
            : IO.liftAsync(environment => Task.WhenAll(_segments.Select(segment => segment.Completion.Task.WaitAsync(environment.Token))))
                .Bind(results => IO.lift(() => Joined(toSeq(results))));

    private Fin<Unit> Joined(Seq<Fin<Unit>> results) {
        using NSAutoreleasePool pool = new();
        Fin<Unit> timing = Try.lift(() => ignore(FirstTimes = FirstTimes ||
            (_segments is [var first, ..] ? Some((GpuStart: first.Buffer.GpuStartTime, ScheduleStart: first.Buffer.KernelStartTime)) : None))).Run();
        Seq<Fin<Unit>> released = toSeq(_segments).Map(static segment => Try.lift(segment.Buffer.Dispose).Run()).Strict();
        _segments.Clear();
        return (results.Add(timing) + released).Traverse(identity).As().Map(static _ => unit);
    }

    // --- [CLEANUP]

    internal void OnDrop(Action action) => _onDrop = action;

    protected override void Dispose(bool disposing) {
        if (Interlocked.Exchange(ref _closed, 1) is not 0)
            return;

        using NSAutoreleasePool pool = new();
        try {
            _ = CloseAsync(Closing());
        } finally {
            base.Dispose(disposing);
        }
    }

    private IO<Unit> Closing() {
        IO<Unit> release = IO.lift(Released);
        if (Interlocked.CompareExchange(ref _submission, Submission.Abandoned, Submission.Open) is Submission.Submitted)
            return Purpose is CommandPurpose.Lent ? unitIO : IO.liftAsync(environment => _completion.Task.WaitAsync(environment.Token)).Map(unit).Ensuring(release);

        _ = Interlocked.Exchange(ref _copyOutput, value: null);
        Fin<Option<IMTLCommandBuffer>> root = Try.lift(() => Handle == NativeHandle.Zero ? None : Some(Settled().RootCommandBuffer)).Run();
        return IO.lift(root.Map(static _ => unit)).Ensuring(_ => Joined()).Ensuring(release)
            .Ensuring(IO.lift(() => {
                GC.KeepAlive(root);
                return ignore(_completion.TrySetResult(Errors.Closed));
            }));
    }

    private static async Task CloseAsync(IO<Unit> closing) => _ = await closing.RunSafeAsync().ConfigureAwait(false);

    private void Released() {
        using NSAutoreleasePool pool = new();
        try {
            _ = Interlocked.Exchange(ref _onComplete, value: null);
            _readings.Values.AsIterable().Iter(static reading => reading.Shared.Dispose());
            _readings.Clear();
            Interlocked.Exchange(ref _onDrop, value: null)?.Invoke();
        } finally {
            ignore(Purpose is CommandPurpose.Lent ? unit : Resources?.Release(published: false));
        }
    }
}
