using System.ComponentModel;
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
    [Description("Files of a frame that is kept from before, none where it isn't. With it a frame whose files read another frame waits until that one is rendered and kept, instead of failing")]
    public Func<JobFrame, IO<Option<Seq<StagedFile>>>>? RecoverFiles { get; init; }

    [Description("Its frames, or the one of a still")]
    public Seq<JobFrame> Planned => Frames.IsEmpty ? [new JobFrame(None, None)] : Frames;

    internal Fin<Unit> Continues(QueuedJob held) {
        Seq<JobFrame> frames = Planned;
        HashSet<SequenceNumber> saved = toHashSet(held.Rendered.Map(static frame => frame.Number));
        return from ordered in Fault.Unless(frames.Count is 1 || (frames.ForAll(static frame => frame.Number.IsSome)
                   && frames.Zip(frames.Tail).ForAll(static pair => pair.First.Position < pair.Second.Position)), RhinoReason.Invalid, frames)
               from matched in Fault.Unless(saved.Count == held.Rendered.Count && saved.IsSubsetOf(frames.Map(static frame => frame.Position))
                   && held.Pending.ForAll(pending => held.Destination.IsSome && Output.Exists(output => output.Mode == pending.Mode)
                       && frames.Exists(frame => frame.Number == pending.Number && !saved.Contains(frame.Position))), RhinoReason.Mismatched, held)
               select unit;
    }
}

public abstract record RenderProgram {
    private const int Format = 1;

    private protected RenderProgram(string name, int version) => (Name, Version, Oldest) = (name, version, version);

    public string Name { get; }
    public int Version { get; }
    public int Oldest { get; init; }

    internal Seq<string> Partitions => toSeq(Enumerable.Range(Oldest, Version - Oldest + 1)).Map(version => Partition(Name, version)).Strict();

    internal static string Partition(string name, int version) => string.Create(CultureInfo.InvariantCulture, $"{name} {version}/{Format}");

    internal abstract Func<QueuedJob, (IO<JobPlan> Plan, IO<Unit> Finish)> On(RhinoDoc doc, IO<Option<EncodedBytes>> kept,
        Func<Func<Option<EncodedBytes>, Fin<EncodedBytes>>, IO<Unit>> keep);
}

public sealed record RenderProgram<TWork, TKept>(string Name, int Version, Func<RhinoDoc, RenderTurn<TWork, TKept>, IO<JobPlan>> Open) : RenderProgram(Name, Version) {
    public StoreCodec<TWork> Work { get => field ?? RhinoJson.Info<TWork>(); init; }
    public StoreCodec<TKept> Kept { get => field ?? RhinoJson.Info<TKept>(); init; }
    [Description("Runs once a job has ended, whatever became of it, with the model still open")]
    public Func<RhinoDoc, RenderTurn<TWork, TKept>, IO<Unit>> Finish { get; init; } = static (_, _) => unitIO;

    public Fin<QueuedJob> Job(string title, int frames, TWork work) => Work.Encode(work).Map(encoded => new QueuedJob(Name, Version, title, frames, encoded));

    public bool Wrote(QueuedJob job) => string.Equals(job.Program, Name, StringComparison.Ordinal) && job.Version >= Oldest && job.Version <= Version;

    public Fin<(TWork Work, Option<TKept> Kept)> Read(QueuedJob job)
        => from known in Fault.Unless(Wrote(job), RhinoReason.Mismatched, (job.Program, job.Version))
           from work in Work.Decode(job.Work)
           from kept in job.Kept.Traverse(Kept.Decode).As()
           select (work, kept);

    internal override Func<QueuedJob, (IO<JobPlan> Plan, IO<Unit> Finish)> On(RhinoDoc doc, IO<Option<EncodedBytes>> kept,
        Func<Func<Option<EncodedBytes>, Fin<EncodedBytes>>, IO<Unit>> keep)
        => job => {
            IO<RenderTurn<TWork, TKept>> turn = IO.lift(Read(job).Map(read => new RenderTurn<TWork, TKept>(job, read.Work,
                kept.Bind(state => IO.lift(state.Traverse(Kept.Decode).As())),
                change => keep(state => state.Traverse(Kept.Decode).As().Bind(prior => Kept.Encode(change(prior)))))));
            return (turn.Bind(held => Open(doc, held)), turn.Bind(held => Finish(doc, held)));
        };
}

public sealed record RenderTurn<TWork, TKept>(QueuedJob Job, TWork Work, IO<Option<TKept>> Kept, Func<Func<Option<TKept>, TKept>, IO<Unit>> Keep);
