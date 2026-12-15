using System.Text.Json.Nodes;
using System.Text.Json.Schema;
using Darkroom.Looks;
using Darkroom.Output;
using NodaTime;
using NodaTime.Text;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rhino;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record QueueTarget {
    private static readonly NamePart s_jobs = NamePart.Create("jobs");

    internal sealed record Here : QueueTarget;

    internal sealed record JobFile(OutputFolder Folder, Stem Stem) : QueueTarget;

    internal sealed record OtherRhino(OutputFolder Folder, Stem Stem) : QueueTarget {
        public bool Quits { get; init; }
    }

    public static OutputFolder Jobs(OutputFolder folder)
        => folder switch {
            OutputFolder.Absolute { Folder: var held } => new OutputFolder.Absolute(FolderPath.Create(Path.Join(held.To(), s_jobs.To()))),
            OutputFolder.BesideDocument { Segments: var segments } => new OutputFolder.BesideDocument(segments.Add(s_jobs)),
        };
}

internal sealed record QueueJob(Option<FilePath> Model, uint Document, Seq<QueuedRender> Entries, OutputCapture Output) {

    // --- [FILES]

    private const string PartitionScope = "darkroom-job";

    private static readonly FileExtension s_model = FileExtension.Create(".3dm");
    private static readonly FileExtension s_json = FileExtension.Create(".json");
    private static readonly NamePart s_schema = NamePart.Create("Schema");

    public int RhinoVersion { get; init; } = RhinoApp.ExeVersion;

    public static StoreCodec<QueueJob> Codec { get; } = DictionaryCodec.Info<QueueJob>();

    public string Partition
        => Codec.Encode(this with { RhinoVersion = 0, Document = Model.Map(static _ => 0u).IfNone(Document) })
            .Map(static encoded => ContentKeys.Of(PartitionScope, hash => hash.Bytes(encoded.Bytes.Span)).Id.ToString("N"))
            .ThrowIfFail();

    public static IO<QueueJob> Of(RhinoDoc doc, RenderQueue queue)
        => IO.lift(() => new QueueJob(
            Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption()), doc.RuntimeSerialNumber, queue.Entries.Filter(static entry => entry.Active), queue.Output));

    public static IO<QueueJob> Read(FilePath path) => FilePublication.Read(path, Codec).Bind(found => IO.lift(found.ToFin(Fault.Of(DarkroomReason.Missing, path))));

    public IO<(QueueJob Job, FilePath File)> Packed(RhinoDoc doc, OutputFolder folder, Stem stem)
        => from stamp in IO.lift(static () => NamePart.From(LocalDateTimePattern.ExtendedIso.Format(
               DarkroomPlugIn.Clock.GetLocalNow().DateTime.ToLocalDateTime().With(TimeAdjusters.TruncateToSecond))))
           from placed in Destinations.Resolve(doc, new FileOutput(folder, stem), [
               new OutputName([stamp], new OutputVersioning.Unversioned(), [], None, s_model),
               new OutputName([stamp], new OutputVersioning.Unversioned(), [], None, s_json),
               new OutputName([stamp], new OutputVersioning.Unversioned(), [s_schema], None, s_json),
           ])
           from paths in IO.lift(placed.Map(static row => row.Path) switch {
               [var model, var job, var schema] => Fin.Succ((Model: model, Job: job, Schema: schema)),
               var other => Fin.Fail<(FilePath Model, FilePath Job, FilePath Schema)>(Fault.Of(DarkroomReason.Missing, other)),
           })
           from copied in Exchange.Write(doc, new WriteTarget.Copy(paths.Model), ModelFormat.Default with { Bitmaps = true, RenderMeshes = true })
           let packed = this with { Model = Some(paths.Model) }
           from job in FilePublication.Write(paths.Job, packed, Codec)
           from schema in FilePublication.Write(paths.Schema, DictionaryCodec.Info<QueueJob>().GetJsonSchemaAsNode(), DictionaryCodec.Info<JsonNode>())
           select (packed, paths.Job);
}

internal sealed record QueuePlan(RenderBatch Batch, RenderPlan Checked, Seq<(Guid Entry, Seq<OutputName> Names)> Names) {
    private const int SampledMoments = 2;

    public RenderBatch Sampled => Batch with { Takes = Batch.Takes.Map(static take => take with { Moments = take.Moments.Take(SampledMoments) }) };

    // --- [PLANS]

    public static IO<QueuePlan> Of(RhinoDoc doc, QueueJob job, QueueSettings settings)
        => from stack in DarkroomEffect.Of(doc).Read.Bind(static held => IO.lift(held.Head.ToFin(Fault.Of(DarkroomReason.Missing, nameof(DarkroomEffect)))))
           from targeted in IO.lift(Fault.Unless(!job.Output.Targets.IsEmpty, DarkroomReason.Unplanned, nameof(OutputCapture.Targets)))
           from takes in IO.lift(job.Entries
               .Map(static (entry, index) => (Entry: entry, Index: index))
               .Traverse(row => Taken(stack, job.Output, settings, row.Entry).MapFail(error => (Error)Fault.Of(DarkroomReason.Unplanned, row.Entry.Label, row.Index, error)))
               .As())
           select new QueuePlan(
               new RenderBatch(takes.Map(static taken => taken.Take)),
               new RenderPlan(doc, takes.Map(static taken => taken.Take.Job), takes.Map(static taken => taken.Take.Output)),
               job.Entries.Zip(takes).Map(static row => (Entry: row.First.Id, Names: row.Second.Names)));

    private static Fin<(RenderTake Take, Seq<OutputName> Names)> Taken(EffectChain stack, OutputCapture capture, QueueSettings settings, QueuedRender entry)
        => from scope in NamePart.From(entry.Label)
           from moments in entry.Sun.Traverse(static window => RenderMoment.Of(window)).As()
           let shots = moments.ToSeq().Flatten()
           let output = capture.Output with { Scope = [scope] }
           from names in capture.Parts.Traverse(row => output.Names(row.Target.Extension, int.Max(shots.Count, 1)).Map(named => named.Map(name => name with { Parts = row.Parts }))).As()
           select (Take: new RenderTake(Job(entry), output, frame => Kept(frame, stack, entry, settings).Bind(_ => capture.Files(stack)(frame))) { Moments = shots },
               Names: names.Flatten());

    private static RenderJob Job(QueuedRender entry)
        => new() {
            View = Some(entry.View),
            Size = Some(entry.Size),
            Start = entry.Region switch {
                RenderRegion.Full => new RenderStart.Full(),
                RenderRegion.Action or RenderRegion.Title or RenderRegion.Share or RenderRegion.Pixels => new RenderStart.Region(entry.View.Target, entry.Region),
            },
            Overscan = entry.Overscan,
            Material = entry.Clay.Map(static clay => MaterialOverride.Clay(Clay.Provider, clay.Albedo, clay.Roughness)),
        };

    private static IO<Unit> Kept(TakeFrame frame, EffectChain stack, QueuedRender entry, QueueSettings settings)
        => use(GradedFrame.Open(new StackRun(Some(frame.Document), stack), frame.Session.Frame, frame.Camera))
            .Bind(graded => KeptFrames.Keep(entry.Id, graded, settings.KeptSide))
            .Bracket();
}
