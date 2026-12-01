using System.Diagnostics;
using System.Runtime.InteropServices;
using CoreAnimation;
using CoreFoundation;
using Foundation;
using Metal;

namespace Rasm.Metal.Encoding;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Reporting(ActivitySource Activities, TimeProvider Time, Option<IProgress<int>> Progress);

internal sealed record Stage(string Name, Option<UInt128> Node);

internal sealed record Origin(ulong Gpu, double Host, DateTimeOffset Wall, ActivityContext Parent) {
    internal long Since(ulong stamp) => (long)stamp - (long)Gpu;

    internal long Since(double host) => TimeSpan.FromSeconds(host - Host).Ticks * TimeSpan.NanosecondsPerTick;

    internal DateTimeOffset At(long since) => Wall + TimeSpan.FromTicks(since / TimeSpan.NanosecondsPerTick);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Timings {
    private const ulong CounterErrorValue = ulong.MaxValue;
    private const nuint CounterDontSample = nuint.MaxValue;

    private readonly IMTLDevice device;
    private readonly Option<IMTLCounterSet> timestamps;
    private readonly MTLSharedEventListener listener = new(new DispatchQueue(nameof(Timings)));

    internal Timings(IMTLDevice device) {
        this.device = device;
        timestamps = device.SupportsCounterSampling(MTLCounterSamplingPoint.StageBoundary)
            ? Optional(device.CounterSets).Bind(sets => toSeq(sets).Find(set => set.Name == MTLCommonCounter.SetTimestamp.GetConstant()?.ToString()))
            : None;
    }

    // --- [RECORDING]

    internal Recording Begin(CommandSegments buffer, Reporting reporting, string name, int stages, int rows) {
        Option<Origin> origin = reporting.Activities.HasListeners() ? Some(Now(reporting)) : None;
        Recording recording = new(this, buffer, reporting, name, stages, rows, origin, origin.Bind(_ => timestamps), reporting.Progress.Bind(_ => Optional(device.CreateSharedEvent())));
        buffer.Dropped += recording.Drop;
        return recording;
    }

    private unsafe Origin Now(Reporting reporting) {
        (ulong cpu, ulong gpu) = (0UL, 0UL);
        device.GetSampleTimestamps((nuint)(&cpu), (nuint)(&gpu));
        return new Origin(gpu, CAAnimation.CurrentMediaTime(), reporting.Time.GetUtcNow(), Activity.Current?.Context ?? default);
    }

    internal sealed class Recording(
        Timings timings, CommandSegments buffer, Reporting reporting, string name, int stages, int rows, Option<Origin> origin, Option<IMTLCounterSet> counters, Option<IMTLSharedEvent> signal) {
        private Option<IMTLCounterSet> counters = counters;
        private Option<NSError> refusal;
        private Seq<IMTLCounterSampleBuffer> buffers = [];
        private Seq<Stage> recorded = [];
        private Option<(IMTLCounterSampleBuffer Samples, nuint Used)> open;
        private Option<(IMTLCounterSampleBuffer Samples, nuint Start)> spanning;
        private volatile bool abandoned;

        // --- [ENCODING]

        internal IMTLComputeCommandEncoder Pass(string stage, Option<UInt128> node, bool opens, bool closes) {
            Option<(IMTLCounterSampleBuffer Samples, nuint Start)> held = opens ? Sample(new Stage(stage, node)) : spanning;
            spanning = closes ? None : held;
            return (opens || closes ? held : None).Match(
                Some: pair => Boundary(pair.Samples, opens ? pair.Start : CounterDontSample, closes ? pair.Start + 1 : CounterDontSample),
                None: () => buffer.ComputeCommandEncoder);
        }

        internal Unit Signal(int node) =>
            ignore(from shared in signal
                   from progress in reporting.Progress
                   select Signal(shared, progress, (ulong)(node + 1), (int)((long)rows * (node + 1) / stages)));

        internal Unit Finish(Seq<Node> nodes, Action<IMTLCommandBuffer> completed) {
            (IMTLCommandBuffer first, Seq<Stage> passes, Seq<IMTLCounterSampleBuffer> samples, Option<NSError> refused) = (buffer.First, recorded, buffers, refusal);
            buffer.AddCompletedHandler(done => {
                completed(done);
                if (done.Status is MTLCommandBufferStatus.Completed)
                    ignore(from held in origin select Trace(held, nodes, passes, samples, refused, first, done));
                else
                    abandoned = true;
                ignore(Release(samples));
            });
            return unit;
        }

        internal Error Abandon(Error error) {
            abandoned = true;
            return error;
        }

        internal void Drop() {
            abandoned = true;
            ignore(Release(buffers));
        }

        private Option<(IMTLCounterSampleBuffer Samples, nuint Start)> Sample(Stage stage) {
            Option<(IMTLCounterSampleBuffer Samples, nuint Used)> current = open.Filter(static held => held.Used + 2 <= held.Samples.SampleCount) || Open();
            open = current.Map(static held => (held.Samples, held.Used + 2));
            recorded = current.IsSome ? recorded.Add(stage) : recorded;
            return current.Map(static held => (held.Samples, held.Used));
        }

        private Option<(IMTLCounterSampleBuffer Samples, nuint Used)> Open() {
            if (counters.Case is not IMTLCounterSet set)
                return None;
            using MTLCounterSampleBufferDescriptor descriptor = new() { CounterSet = set, SampleCount = (nuint)(2 * stages), StorageMode = MTLStorageMode.Shared };
            IMTLCounterSampleBuffer? samples = timings.device.CreateCounterSampleBuffer(descriptor, out NSError? error);
            if (samples is null) {
                (counters, refusal) = (None, Optional(error));
                return None;
            }
            buffers = buffers.Add(samples);
            return Some((samples, (nuint)0));
        }

        private IMTLComputeCommandEncoder Boundary(IMTLCounterSampleBuffer samples, nuint start, nuint end) {
            using MTLComputePassDescriptor pass = MTLComputePassDescriptor.Create();
            MTLComputePassSampleBufferAttachmentDescriptor attachment = pass.SampleBufferAttachments[0];
            attachment.SampleBuffer = samples;
            attachment.StartOfEncoderSampleIndex = start;
            attachment.EndOfEncoderSampleIndex = end;
            return buffer.CreateComputeCommandEncoder(pass);
        }

        private Unit Signal(IMTLSharedEvent shared, IProgress<int> progress, ulong value, int completedRows) {
            shared.NotifyListener(timings.listener, value, (_, _) => {
                if (!abandoned)
                    progress.Report(completedRows);
            });
            buffer.EncodeSignal(shared, value);
            return unit;
        }

        private static Unit Release(Seq<IMTLCounterSampleBuffer> samples) => samples.Iter(static held => held.Dispose());

        // --- [SPANS]

        private Unit Trace(Origin time, Seq<Node> nodes, Seq<Stage> passes, Seq<IMTLCounterSampleBuffer> samples, Option<NSError> refused, IMTLCommandBuffer first, IMTLCommandBuffer last) {
            (long start, long end) = (time.Since(first.GpuStartTime), time.Since(last.GpuEndTime));
            using Activity? frame = reporting.Activities.StartActivity(name, ActivityKind.Internal, time.Parent, startTime: time.At(start));
            if (frame is null)
                return unit;
            refused.Iter(error => frame.AddException(new NSErrorException(error)));
            Seq<(Stage Stage, long Start, long End)> sampled = Resolve(time, passes, samples);
            sampled.Iter(entry => Emit(time, frame.Context, entry.Stage.Name, entry.Start, entry.End));
            Bracket(nodes, Measure(sampled), start, end).Iter(entry => Emit(time, frame.Context, entry.Name, entry.Start, entry.End));
            frame.SetEndTime(time.At(end).UtcDateTime);
            return unit;
        }

        private static Seq<(Stage Stage, long Start, long End)> Resolve(Origin time, Seq<Stage> passes, Seq<IMTLCounterSampleBuffer> samples) =>
            passes.Zip(toSeq(samples.Bind(Stamps).Chunk(2))).Choose(entry =>
                entry.Second is [var start, var end] && start is not CounterErrorValue && end is not CounterErrorValue
                    ? Some((Stage: entry.First, Start: time.Since(start), End: time.Since(end)))
                    : None);

        private static unsafe Seq<ulong> Stamps(IMTLCounterSampleBuffer samples) {
            using NSData? data = samples.ResolveCounterRange(new NSRange(0, (nint)samples.SampleCount));
            return data is null ? [] : [.. MemoryMarshal.Cast<byte, ulong>(new ReadOnlySpan<byte>((void*)data.Bytes, (int)data.Length))];
        }

        private static HashMap<UInt128, (long Start, long End)> Measure(Seq<(Stage Stage, long Start, long End)> sampled) =>
            sampled.Fold(HashMap<UInt128, (long Start, long End)>(), static (spans, entry) =>
                entry.Stage.Node.Match(Some: node => spans.AddOrUpdate(node, held => (long.Min(held.Start, entry.Start), long.Max(held.End, entry.End)), (entry.Start, entry.End)), None: () => spans));

        private static Seq<(string Name, long Start, long End)> Bracket(Seq<Node> nodes, HashMap<UInt128, (long Start, long End)> measured, long start, long end) {
            HashMap<UInt128, long> ready = nodes.Fold(HashMap<UInt128, long>(), (bounds, node) =>
                bounds.Add(node.Digest, measured.Find(node.Digest).Map(static span => span.End).IfNone(() => node.Inputs.Fold(start, (latest, input) => long.Max(latest, bounds[input])))));
            HashMap<UInt128, long> due = nodes.FoldBack(HashMap<UInt128, long>(), (bounds, node) =>
                measured.Find(node.Digest).Map(static span => span.Start).IfNone(() => bounds.Find(node.Digest).IfNone(end)) switch {
                    var latest => node.Inputs.Fold(bounds, (held, input) => held.AddOrUpdate(input, found => long.Min(found, latest), latest)),
                });
            return toSeq(nodes
                    .Filter(node => node.Work is not (Work.Frame or Work.Guide or Work.Data or Work.Cached) && !measured.ContainsKey(node.Digest))
                    .GroupBy(node => (Start: ready[node.Digest], End: due.Find(node.Digest).IfNone(end))))
                .Filter(static group => group.Key.End > group.Key.Start)
                .Map(static group => (Name: string.Join(' ', group.Select(static node => Calls.Named(node.Work))), group.Key.Start, group.Key.End));
        }

        private Unit Emit(Origin time, ActivityContext parent, string stage, long start, long end) {
            using Activity? activity = reporting.Activities.StartActivity(stage, ActivityKind.Internal, parent, startTime: time.At(start));
            activity?.SetEndTime(time.At(end).UtcDateTime);
            return unit;
        }
    }
}
