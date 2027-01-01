using System.Globalization;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rhino;

namespace Rasm.RhinoCommon.Render.Queues;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record JobPlan(RenderJob Job, Option<FileOutput> Output, Func<JobFrame, RenderedView, IO<Seq<StagedFile>>> Files) {
    public Seq<JobFrame> Frames { get; init; }
    public Func<JobFrame, IO<Option<Seq<StagedFile>>>>? RecoverFiles { get; init; }

    public Seq<JobFrame> Planned => Frames.IsEmpty ? [new JobFrame()] : Frames;

    internal Fin<HashMap<SequenceNumber, int>> Positions(QueuedJob held) {
        Seq<JobFrame> frames = Planned;
        HashSet<SequenceNumber> saved = toHashSet(held.Rendered.Map(static frame => frame.Number));
        return from ordered in Fault.Unless(frames.Count is 1 || (frames.ForAll(static frame => frame.Number.IsSome)
                   && frames.Zip(frames.Tail).ForAll(static pair => pair.First.Position < pair.Second.Position)), RhinoReason.Invalid, frames)
               let positions = toHashMap(frames.Map(static (frame, index) => (frame.Position, index)))
               from matched in Fault.Unless(saved.Count == held.Rendered.Count && saved.IsSubsetOf(positions.Keys)
                   && held.Pending.ForAll(pending => held.Destination.IsSome && Output.Exists(output => output.Mode == pending.Mode)
                       && frames.Exists(frame => frame.Number == pending.Number && !saved.Contains(frame.Position))), RhinoReason.Mismatched, held)
               select positions;
    }
}

public abstract record RenderProgram {
    private const int Format = 1;

    public string Name { get; }
    public int Version { get; }
    public int Oldest { get; init; }

    private protected RenderProgram(string name, int version) => (Name, Version, Oldest) = (name, version, version);

    internal Seq<string> Partitions => toSeq(Enumerable.Range(Oldest, Version - Oldest + 1)).Map(version => Partition(Name, version)).Strict();

    internal static string Partition(string name, int version) => string.Create(CultureInfo.InvariantCulture, $"{name} {version}/{Format}");

    internal abstract (IO<JobPlan> Plan, Func<Seq<QueuedJob>, IO<Unit>> Finish) On(RhinoDoc doc, QueuedJob job, IO<Option<EncodedBytes>> kept,
        Func<Func<Option<EncodedBytes>, Fin<EncodedBytes>>, IO<Unit>> keep);
}

public sealed record RenderProgram<TWork, TKept>(string Name, int Version, Func<RhinoDoc, RenderTurn<TWork, TKept>, IO<JobPlan>> Open) : RenderProgram(Name, Version) {
    public StoreCodec<TWork> Work { get => field ?? RhinoJson.Info<TWork>(); init; }
    public StoreCodec<TKept> Kept { get => field ?? RhinoJson.Info<TKept>(); init; }
    public Func<RhinoDoc, RenderTurn<TWork, TKept>, Seq<QueuedJob>, IO<Unit>> Finish { get; init; } = static (_, _, _) => unitIO;

    public Fin<QueuedJob> Job(string title, int frames, TWork work) => Work.Encode(work).Map(encoded => new QueuedJob(Name, Version, title, frames, encoded));

    public bool Wrote(QueuedJob job) => string.Equals(job.Program, Name, StringComparison.Ordinal) && job.Version >= Oldest && job.Version <= Version;

    public Fin<(TWork Work, Option<TKept> Kept)> Read(QueuedJob job)
        => from known in Fault.Unless(Wrote(job), RhinoReason.Mismatched, (job.Program, job.Version))
           from work in Work.Decode(job.Work)
           from kept in job.Kept.Traverse(Kept.Decode).As()
           select (work, kept);

    internal override (IO<JobPlan> Plan, Func<Seq<QueuedJob>, IO<Unit>> Finish) On(RhinoDoc doc, QueuedJob job, IO<Option<EncodedBytes>> kept,
        Func<Func<Option<EncodedBytes>, Fin<EncodedBytes>>, IO<Unit>> keep) {
        IO<RenderTurn<TWork, TKept>> turn = IO.lift(Read(job).Map(read => new RenderTurn<TWork, TKept>(job, read.Work,
            kept.Bind(state => IO.lift(state.Traverse(Kept.Decode).As())),
            change => keep(state => state.Traverse(Kept.Decode).As().Bind(prior => Kept.Encode(change(prior)))))));
        return (turn.Bind(held => Open(doc, held)), jobs => turn.Bind(held => Finish(doc, held, jobs)));
    }
}

public sealed record RenderTurn<TWork, TKept>(QueuedJob Job, TWork Work, IO<Option<TKept>> Kept, Func<Func<Option<TKept>, TKept>, IO<Unit>> Keep);
