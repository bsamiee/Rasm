using System.Globalization;
using Rasm.RhinoCommon.Documents;
using Rasm.Storage.Serialization;
using Rhino;

namespace Rasm.RhinoCommon.Render.Queues;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record RenderWork {
    private const int Format = 1;

    private protected RenderWork(string name, int version) => (Name, Version, Oldest) = (name, version, version);

    public string Name { get; }

    public int Version { get; }

    public int Oldest { get; init; }

    internal Seq<string> Partitions => toSeq(Enumerable.Range(Oldest, Version - Oldest + 1)).Map(version => Partition(Name, version)).Strict();

    internal static string Partition(string name, int version) => string.Create(CultureInfo.InvariantCulture, $"{name} {version}/{Format}");

    internal abstract IO<BatchJob> Opened(RhinoDoc doc, QueuedJob job, KeptState kept);

    internal abstract IO<Unit> Closed(RhinoDoc doc, QueuedJob job, KeptState kept);
}

public sealed record RenderWork<TWork, TKept>(string Name, int Version, StoreCodec<TWork> Work, StoreCodec<TKept> Kept,
    Func<RhinoDoc, RenderTurn<TWork, TKept>, IO<BatchJob>> Open) : RenderWork(Name, Version) {
    public Func<RhinoDoc, RenderTurn<TWork, TKept>, IO<Unit>> Finish { get; init; } = static (_, _) => unitIO;

    public bool Wrote(QueuedJob job) => string.Equals(job.Program, Name, StringComparison.Ordinal) && job.Version >= Oldest && job.Version <= Version;

    public Fin<(TWork Work, Option<TKept> Kept)> Read(QueuedJob job)
        => from known in Fault.Unless(Wrote(job), RhinoReason.Mismatched, (job.Program, job.Version))
           from work in Work.Decode(job.Work)
           from kept in job.Kept.Traverse(Kept.Decode).As()
           select (work, kept);

    internal override IO<BatchJob> Opened(RhinoDoc doc, QueuedJob job, KeptState kept) => IO.lift(Turn(job, kept)).Bind(turn => Open(doc, turn));

    internal override IO<Unit> Closed(RhinoDoc doc, QueuedJob job, KeptState kept) => IO.lift(Turn(job, kept)).Bind(turn => Finish(doc, turn));

    private Fin<RenderTurn<TWork, TKept>> Turn(QueuedJob job, KeptState kept)
        => Read(job).Map(held => new RenderTurn<TWork, TKept>(job, held.Work,
            kept.Read.Bind(state => IO.lift(state.Traverse(Kept.Decode).As())),
            change => kept.Change(state => state.Traverse(Kept.Decode).As().Bind(prior => Kept.Encode(change(prior))))));
}

public sealed record RenderTurn<TWork, TKept>(QueuedJob Job, TWork Work, IO<Option<TKept>> Kept, Func<Func<Option<TKept>, TKept>, IO<Unit>> Keep);

public sealed record RenderRequest<TWork>(string Title, int Frames, TWork Work) {
    public double Weight { get; init; } = 1d;
    public int Priority { get; init; }
    public Option<NodaTime.Duration> Delay { get; init; }
    public Option<string> Key { get; init; }
}

internal sealed record KeptState(IO<Option<EncodedBytes>> Read, Func<Func<Option<EncodedBytes>, Fin<EncodedBytes>>, IO<Unit>> Change);
