using System.Diagnostics;
using System.Runtime.InteropServices;
using CoreFoundation;
using Foundation;
using Metal;

namespace Rasm.Metal.Encoding;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Reporting(ActivitySource Activities, TimeProvider Time, Option<IProgress<int>> Progress);

internal sealed record Stage(string Name, Option<UInt128> Node, Option<(IMTLCounterSampleBuffer Samples, nuint Start)> Boundaries);

internal sealed record Anchor(ulong Gpu, DateTimeOffset Wall, ActivityContext Parent);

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

    internal unsafe Recording Begin(Reporting reporting, int stages, int rows) {
        (ulong cpu, ulong gpu) = (0UL, 0UL);
        device.GetSampleTimestamps((nuint)(&cpu), (nuint)(&gpu));
        return new Recording(
            this, reporting, new Anchor(gpu, reporting.Time.GetUtcNow(), Activity.Current?.Context ?? default), int.Max(stages, 1), rows,
            reporting.Progress.Bind(_ => Optional(device.CreateSharedEvent())));
    }

    internal sealed class Recording(Timings timings, Reporting reporting, Anchor anchor, int stages, int rows, Option<IMTLSharedEvent> signal) {
        private Seq<Stage> recorded = [];
        private volatile bool abandoned;
        private Option<(IMTLCounterSampleBuffer Samples, nuint Used)> open;
        private Option<(IMTLCounterSampleBuffer Samples, nuint Start)> spanning;

        internal IMTLComputeCommandEncoder Pass(IMTLCommandBuffer buffer, string name, Option<UInt128> node, bool opens, bool closes) {
            Option<(IMTLCounterSampleBuffer Samples, nuint Start)> held = opens ? Sampled() : spanning;
            spanning = closes ? None : held;
            if (opens)
                recorded = recorded.Add(new Stage(name, node, held));
            return opens || closes
                ? held.Match(
                    Some: pair => Boundary(buffer, pair.Samples, opens ? pair.Start : CounterDontSample, closes ? pair.Start + 1 : CounterDontSample),
                    None: () => buffer.ComputeCommandEncoder)
                : buffer.ComputeCommandEncoder;
        }

        internal Unit Staged(IMTLCommandBuffer buffer, int node) =>
            ignore(from shared in signal
                   from progress in reporting.Progress
                   select Signaled(buffer, shared, progress, (ulong)(node + 1), (int)((long)rows * (node + 1) / stages)));

        internal Unit Finished(IMTLCommandBuffer buffer, Seq<Node> nodes, Action<IMTLCommandBuffer> completed) {
            Seq<Stage> passes = recorded;
            buffer.AddCompletedHandler(done => {
                completed(done);
                if (done.Status is MTLCommandBufferStatus.Completed)
                    Spans(nodes, Resolved(passes));
                else
                    abandoned = true;
            });
            return unit;
        }

        internal Error Abandoned(Error error) {
            abandoned = true;
            return error;
        }

        private Option<(IMTLCounterSampleBuffer Samples, nuint Start)> Sampled() {
            Option<(IMTLCounterSampleBuffer Samples, nuint Used)> current = open.Filter(static held => held.Used + 2 <= held.Samples.SampleCount) || Opened();
            open = current.Map(static held => (held.Samples, held.Used + 2));
            return current.Map(static held => (held.Samples, held.Used));
        }

        private Option<(IMTLCounterSampleBuffer Samples, nuint Used)> Opened() =>
            timings.timestamps.Bind(set => Optional(timings.device.CreateCounterSampleBuffer(
                    new MTLCounterSampleBufferDescriptor { CounterSet = set, SampleCount = (nuint)(2 * stages), StorageMode = MTLStorageMode.Shared }, out NSError? _)))
                .Map(static samples => (samples, (nuint)0));

        private static IMTLComputeCommandEncoder Boundary(IMTLCommandBuffer buffer, IMTLCounterSampleBuffer samples, nuint start, nuint end) {
            MTLComputePassDescriptor pass = MTLComputePassDescriptor.Create();
            MTLComputePassSampleBufferAttachmentDescriptor attachment = pass.SampleBufferAttachments[0];
            attachment.SampleBuffer = samples;
            attachment.StartOfEncoderSampleIndex = start;
            attachment.EndOfEncoderSampleIndex = end;
            return buffer.CreateComputeCommandEncoder(pass);
        }

        private Unit Signaled(IMTLCommandBuffer buffer, IMTLSharedEvent shared, IProgress<int> progress, ulong value, int completedRows) {
            shared.NotifyListener(timings.listener, value, (_, _) => {
                if (!abandoned)
                    progress.Report(completedRows);
            });
            buffer.EncodeSignal(shared, value);
            return unit;
        }

        // --- [SPANS]

        private static Seq<(Stage Stage, ulong Start, ulong End)> Resolved(Seq<Stage> passes) {
            FrozenDictionary<IMTLCounterSampleBuffer, ImmutableArray<ulong>> stamps =
                passes.Map(static stage => stage.Boundaries).Somes().Map(static held => held.Samples).Distinct().ToFrozenDictionary(static samples => samples, Stamps);
            return passes
                .Map(stage => stage.Boundaries.Bind(held => stamps[held.Samples] switch {
                    var resolved when (int)held.Start + 1 < resolved.Length => Some((Stage: stage, Start: resolved[(int)held.Start], End: resolved[(int)held.Start + 1])),
                    _ => None,
                }))
                .Somes()
                .Filter(static entry => entry.Start is not CounterErrorValue && entry.End is not CounterErrorValue);
        }

        private static ImmutableArray<ulong> Stamps(IMTLCounterSampleBuffer samples) =>
            Optional(samples.ResolveCounterRange(new NSRange(0, (nint)samples.SampleCount)))
                .Map(static data => ImmutableCollectionsMarshal.AsImmutableArray(MemoryMarshal.Cast<byte, ulong>(data.ToArray()).ToArray()))
                .IfNone([]);

        private Unit Spans(Seq<Node> nodes, Seq<(Stage Stage, ulong Start, ulong End)> sampled) {
            HashMap<UInt128, (ulong Start, ulong End)> measured = sampled.Fold(HashMap<UInt128, (ulong Start, ulong End)>(), static (spans, entry) =>
                entry.Stage.Node.Match(Some: node => spans.AddOrUpdate(node, held => (ulong.Min(held.Start, entry.Start), ulong.Max(held.End, entry.End)), (entry.Start, entry.End)), None: () => spans));
            sampled.Iter(entry => Emitted(entry.Stage.Name, entry.Start, entry.End));
            nodes.Filter(node => !measured.ContainsKey(node.Digest)).Iter(node => Bracketed(nodes, measured, node));
            return unit;
        }

        private Unit Bracketed(Seq<Node> nodes, HashMap<UInt128, (ulong Start, ulong End)> measured, Node node) =>
            ignore(from start in Bound(node.Inputs.Map(input => measured.Find(input)).Somes().Map(static span => span.End), ulong.Max)
                   from end in Bound(nodes.Filter(reader => reader.Inputs.Exists(input => input == node.Digest)).Map(reader => measured.Find(reader.Digest)).Somes().Map(static span => span.Start), ulong.Min)
                   where end > start
                   select Emitted(Calls.Named(node.Work), start, end));

        private static Option<ulong> Bound(Seq<ulong> stamps, Func<ulong, ulong, ulong> extreme) => stamps.Head.Map(first => stamps.Tail.Fold(first, extreme));

        private Unit Emitted(string name, ulong start, ulong end) {
            using Activity? activity = reporting.Activities.StartActivity(name, ActivityKind.Internal, anchor.Parent, startTime: Wall(start));
            activity?.SetEndTime(Wall(end).UtcDateTime);
            return unit;
        }

        private DateTimeOffset Wall(ulong stamp) => anchor.Wall + TimeSpan.FromTicks(((long)stamp - (long)anchor.Gpu) / TimeSpan.NanosecondsPerTick);
    }
}
