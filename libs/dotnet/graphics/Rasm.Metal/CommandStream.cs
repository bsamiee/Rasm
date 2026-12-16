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

namespace Rasm.Metal;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CommandStream : MPSCommandBuffer {
    private const long WatchdogBudget = 1L << 30;

    private readonly List<Memo<Fin<Unit>>> _completions = [];
    private readonly List<Segment> _committed = [];
    private readonly Dictionary<NativeHandle, (Seq<PixelPass.Measured> Readings, IMTLBuffer Shared, PixelExtent Extent)> _readings = [];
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
                    using IMTLCommandBuffer root = RootCommandBuffer;
                    Optional(pipeline).Match(
                        Some: held => {
                            using IMTLComputeCommandEncoder pass = Optional(root.ComputeCommandEncoder).ToFin(Fault.Of(MetalReason.Refused, nameof(Commit))).ThrowIfFail();
                            IMTLComputePipelineState state = held.Value;
                            pass.SetComputePipelineState(state);
                            pass.SetTexture(texture, 0);
                            pass.SetTexture(source, 1);
                            pass.DispatchThreads(new MTLSize((nint)source.Width, (nint)source.Height, 1),
                                new MTLSize((nint)state.ThreadExecutionWidth, (nint)(state.MaxTotalThreadsPerThreadgroup / state.ThreadExecutionWidth), 1));
                            pass.EndEncoding();
                        },
                        None: () => {
                            using IMTLBlitCommandEncoder blit = Optional(root.BlitCommandEncoder).ToFin(Fault.Of(MetalReason.Refused, nameof(Commit))).ThrowIfFail();
                            blit.Copy(source, 0, 0, texture, 0, 0, source.ArrayLength, 1);
                            blit.EndEncoding();
                        });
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

    internal Fin<Unit> Reading(PixelPass.Measured reading, IMTLTexture source)
        => _readings.TryGetValue(source.Handle, out (Seq<PixelPass.Measured> Readings, IMTLBuffer Shared, PixelExtent Extent) held)
            ? ignore(_readings[source.Handle] = (held.Readings.Add(reading), held.Shared, held.Extent))
            : from extent in PixelExtent.Validated((int)source.Width, (int)source.Height)
              from shared in Optional(source.Device.CreateBuffer((nuint)extent.Width * (nuint)extent.Height * (nuint)Unsafe.SizeOf<Vector4>(), MTLResourceOptions.StorageModeShared))
                  .ToFin(Fault.Of(MetalReason.Refused, extent))
              from copied in Copied(source, shared, extent).MapFail(error => {
                  shared.Dispose();
                  return error;
              })
              select ignore(_readings[source.Handle] = (Seq(reading), shared, extent));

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

    internal Fin<HashMap<PixelPass.Measured, MeasuredValue>> Measured()
        => Outcome(this).Bind(_ => toSeq(_readings.Values).Traverse(static held => {
            ReadOnlyMemory2D<Vector4> view = Framed(held.Shared, held.Extent, new PixelContent.Values()).View;
            return held.Readings.Traverse(reading => Statistics.Read(reading.Measurement, view).Map(value => (reading, value))).As();
        }).As().Map(static values => toHashMap(values.Flatten())));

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

    internal static Task<Fin<Unit>> CompletionAsync(IMTLCommandBuffer command) {
        TaskCompletionSource<Fin<Unit>> completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Action<IMTLCommandBuffer> finish = done => completion.TrySetResult(Outcome(done));
        Action attach = command switch {
            CommandStream stream => () => stream._onCommit += () => stream.AddCompletedHandler(finish),
            _ => () => command.AddCompletedHandler(finish),
        };
        attach();
        return completion.Task;
    }

    public override void CommitAndContinue() {
        IMTLCommandBuffer segment = Settled().RootCommandBuffer;
        _committed.Add(new Segment(segment));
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
        nint columns = nint.Min((nint)(texels / minimumRows), (nint)double.Sqrt(texels));
        nint wide = nint.Min((nint)width, nint.Max(group.Width, columns / group.Width * group.Width));
        nint tall = nint.Min((nint)height, nint.Max(group.Height, (nint)(texels / wide) / group.Height * group.Height));
        return texels < (long)nint.Min((nint)width, group.Width) * minimumRows
            ? Fault.Of(MetalReason.Timeout, (workUnits, group.Width, group.Height))
            : toSeq(Range(0, (int)(((nint)height + tall - 1) / tall))).Bind(row => toSeq(Range(0, (int)(((nint)width + wide - 1) / wide))).Map(column =>
                MTLRegion.Create2D(column * wide, row * tall, nint.Min(wide, (nint)width - column * wide), nint.Min(tall, (nint)height - row * tall))));
    }

    internal static Fin<Seq<(metal_step_window Steps, long WorkUnits)>> Windows(nuint width, nuint height, int lag, long workUnits) {
        (long wide, long tall) = ((long)width, (long)height);
        long step = long.Min(tall, (wide + lag - 1) / lag) * long.Max(workUnits, 1L);
        long span = (WatchdogBudget - wide * tall) / step;
        long steps = wide + lag * (tall - 1);
        return span < 1L
            ? Fault.Of(MetalReason.Timeout, (workUnits, lag, wide, tall))
            : toSeq(Range(0, (int)((steps + span - 1) / span))).Map(window => {
                (long start, long end) = (window * span, long.Min(steps, (window + 1) * span));
                return (new metal_step_window { start = (uint)start, end = (uint)end }, step * (end - start) + (start is 0L ? wide * tall : 0L));
            });
    }

    internal IO<Unit> Joined()
        => _committed.Count is 0 && _completions.Count is 0 ? IO.pure(unit)
            : IO.liftAsync(() => Task.WhenAll(_committed.Select(static segment => segment.CompletionAsync())))
                .Bind(results => IO.lift(() => {
                    FirstTimes = _committed is [{ Buffer: var first }, ..] ? Some((first.GpuStartTime, first.KernelStartTime)) : None;
                    return (toSeq(results) + Drained()).Traverse(static result => result).As().Map(static _ => unit);
                }));

    private Seq<Fin<Unit>> Drained() {
        _committed.AsIterable().Iter(static segment => segment.Buffer.Dispose());
        _committed.Clear();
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
        _committed.AsIterable().Iter(static segment => segment.Buffer.WaitUntilCompleted());
        ignore(Drained());
        _readings.Values.AsIterable().Iter(static reading => reading.Shared.Dispose());
        _readings.Clear();
        Interlocked.Exchange(ref _conversion, value: null)?.Dispose();
        _ = Interlocked.Exchange(ref _onCommit, value: null);
        ignore(Handle == NativeHandle.Zero ? unit : Submitted());
        return Claim.Dropped(joined: true).Map(_ => Optional(Interlocked.Exchange(ref _onDrop, value: null)).Iter(static drop => drop()));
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

    internal static Fin<Unit> Outcome(IMTLCommandBuffer buffer)
        => buffer.Status is MTLCommandBufferStatus.Completed
            ? unit
            : Fault.Of(MetalReason.Failed, buffer.Status, inner: Optional(buffer.Error).Map(static error => LanguageExt.Common.Error.New(new NSErrorException(error))));

    private sealed class Segment {
        private readonly Atom<(Option<Fin<Unit>> Outcome, Option<Action<Fin<Unit>>> Waiter)> _state = Atom((Option<Fin<Unit>>.None, Option<Action<Fin<Unit>>>.None));

        internal Segment(IMTLCommandBuffer buffer) {
            Buffer = buffer;
            buffer.AddCompletedHandler(done => {
                Fin<Unit> outcome = Outcome(done);
                _state.Swap(held => (Some(outcome), held.Outcome.IsNone ? held.Waiter : None)).Waiter.Iter(waiter => waiter(outcome));
            });
        }

        internal IMTLCommandBuffer Buffer { get; }

        internal Task<Fin<Unit>> CompletionAsync() {
            TaskCompletionSource<Fin<Unit>> completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
            Option<Action<Fin<Unit>>> waiter = Some<Action<Fin<Unit>>>(outcome => completion.TrySetResult(outcome));
            _state.Swap(held => held.Outcome.IsSome ? (held.Outcome, None) : (None, waiter)).Outcome.Iter(outcome => completion.TrySetResult(outcome));
            return completion.Task;
        }
    }
}
