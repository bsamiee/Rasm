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
using Rasm.Traversals;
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

internal sealed record QueueJob(Option<FilePath> Model, uint Document, Seq<QueuedRender> Entries, OutputCapture Output, int RhinoVersion) {
    public int Priority { get; init; }
    public Option<LocalTime> Starts { get; init; }

    // --- [FILES]

    private static readonly FileExtension s_model = FileExtension.Create(".3dm");
    private static readonly FileExtension s_json = FileExtension.Create(".json");
    private static readonly NamePart s_schema = NamePart.Create("Schema");

    public static StoreCodec<QueueJob> Codec { get; } = DictionaryCodec.Info<QueueJob>();

    public Fin<string> Partition
        => Codec.Encode(this with { RhinoVersion = 0, Document = Model.Map(static _ => 0u).IfNone(Document), Priority = 0, Starts = None })
            .Map(static encoded => ContentKeys.Of("darkroom-job", hash => hash.Bytes(encoded.Bytes.Span)).Id.ToString("N"));

    public static IO<QueueJob> Of(RhinoDoc doc, RenderQueue queue)
        => IO.lift(() => new QueueJob(
            Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption()),
            doc.RuntimeSerialNumber,
            queue.Entries.Filter(static entry => entry.Active),
            queue.Output,
            RhinoApp.ExeVersion) { Priority = queue.Priority, Starts = queue.Starts });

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
               var other => Fault.Of(DarkroomReason.Missing, other),
           })
           from copied in Exchange.Write(doc, new WriteTarget.Copy(paths.Model), ModelFormat.Default with { Bitmaps = true, RenderMeshes = true })
           let packed = this with { Model = Some(paths.Model) }
           from job in FilePublication.Write(paths.Job, packed, Codec)
           from schema in FilePublication.Write(paths.Schema, DictionaryCodec.Info<QueueJob>().GetJsonSchemaAsNode(), DictionaryCodec.Info<JsonNode>())
           select (packed, paths.Job);
}

internal sealed record QueuePlan(RenderBatch Batch, RenderPlan Checked, Seq<(Guid Entry, Seq<OutputName> Names)> Names) {
    public RenderBatch Sampled => Batch with { Takes = Batch.Takes.Map(static take => take with { Moments = take.Moments.Take(2) }) };

    // --- [PLANS]

    public static IO<QueuePlan> Of(RhinoDoc doc, QueueJob job, QueueSettings settings)
        => from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
           from targeted in IO.lift(Fault.Unless(!job.Output.Targets.IsEmpty, DarkroomReason.Unplanned, nameof(OutputCapture.Targets)))
           from named in job.Output.Scoped(doc, stack)
           from takes in job.Entries
               .Map(static (entry, index) => (Entry: entry, Index: index))
               .MapM(row => Taken(doc, stack, job.Output, named(row.Entry.Label), settings, row.Entry)
                   .Catch(static error => !error.Is(Errors.Cancelled), error => IO.fail<(RenderTake Take, Seq<OutputName> Names)>(Fault.Of(DarkroomReason.Unplanned, row.Entry.Label, row.Index, error))))
           select new QueuePlan(
               new RenderBatch(takes.Map(static taken => taken.Take)) { Clock = DarkroomPlugIn.Clock, Failure = settings.Failure },
               new RenderPlan(doc, takes.Map(static taken => taken.Take.Job), takes.Map(static taken => taken.Take.Output)),
               job.Entries.Zip(takes).Map(static row => (Entry: row.First.Id, row.Second.Names)));

    private static IO<(RenderTake Take, Seq<OutputName> Names)> Taken(RhinoDoc doc, EffectChain stack, OutputCapture capture, Fin<FileOutput> named, QueueSettings settings, QueuedRender entry)
        => from output in IO.lift(named)
           from moments in entry.Series.Traverse(series => RenderMoment.Of(doc, series.Sequence, series.Rate)).As()
           let shots = moments.ToSeq().Flatten()
           from names in IO.lift(capture.Parts.Traverse(row => output.Names(row.Target.Extension, int.Max(shots.Count, 1)).Map(listed => listed.Map(name => name with { Parts = row.Parts }))).As())
           select (Take: new RenderTake(entry.Job, output, frame =>
                       (from run in DarkroomEffect.Definition.Run(Some(frame.Document), stack)
                        from graded in use(GradedFrame.Open(run, frame.Session, frame.Camera))
                        from kept in KeptFrames.Keep(entry.Id, frame.Moment.Number.Map(static number => number.To()).IfNone(0), graded, settings.KeptSide)
                        select kept).Bracket()
                       .Bind(_ => capture.Files(stack)(frame))) { Moments = shots },
               Names: names.Flatten());
}
