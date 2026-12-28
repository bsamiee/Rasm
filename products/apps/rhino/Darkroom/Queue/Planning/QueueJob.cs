using System.Text.Json.Nodes;
using System.Text.Json.Schema;
using Darkroom.Looks;
using Darkroom.Output.Delivery;
using Darkroom.Output;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Runs;
using NodaTime.Text;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rhino;

namespace Darkroom.Queue.Planning;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record QueueTarget {
    private static readonly NamePart s_jobs = NamePart.Create("jobs");

    internal sealed record Here : QueueTarget;

    internal sealed record JobFile(OutputFolder Folder, Stem Stem) : QueueTarget;

    internal sealed record OtherRhino(OutputFolder Folder, Stem Stem) : QueueTarget {
        public bool Quits { get; init; }
    }

    public static Fin<OutputFolder> Jobs(OutputFolder folder)
        => folder switch {
            OutputFolder.Absolute { Folder: var held } => FolderPath.From(Path.Join(held.To(), s_jobs.To())).Map<OutputFolder>(static jobs => new OutputFolder.Absolute(jobs)),
            OutputFolder.BesideDocument { Segments: var segments } => new OutputFolder.BesideDocument(segments.Add(s_jobs)),
        };

    public static Seq<QueueTarget> All(OutputCapture output)
        => [new Here(), .. Jobs(output.Folder).Map(folder => new OtherRhino(folder, output.Stem)).ToSeq()
            .Bind(static other => Seq<QueueTarget>(other, other with { Quits = true }, new JobFile(other.Folder, other.Stem)))];
}

internal sealed record QueueJob(Option<FilePath> Model, uint Document, Seq<QueuedRender> Entries, OutputCapture Output, int RhinoVersion) {
    private static readonly FileExtension s_model = FileExtension.Create(".3dm");
    private static readonly FileExtension s_json = FileExtension.Create(".json");
    private static readonly NamePart s_schema = NamePart.Create("Schema");

    public int Priority { get; init; }
    public Option<LocalTime> Starts { get; init; }
    public Option<LocalDate> Date { get; init; }
    public Option<FilePath> Origin { get; init; }
    public Option<QueueProgress> Continuation { get; init; }
    public bool OwnedSnapshot { get; init; }
    public Option<QueueTarget> Target { get; init; }
    public Option<TakeFailure> Failure { get; init; }
    public HashMap<Guid, EncodedBytes> Grades { get; init; }
    public Option<WorkerId> Parent { get; init; }
    public Option<WorkerId> Author { get; init; }
    public HashMap<Guid, string> Omitted { get; init; }
    public bool DeliverOnComplete { get; init; }
    public bool HasSidecars => DeliverOnComplete && (Output.ExportLut || Output.ExportStMap);

    internal DocumentSource Open()
        => Model.Match<DocumentSource>(
            Some: model => new DocumentSource.Window(model) { Close = OwnedSnapshot && OperatingSystem.IsMacOS() },
            None: () => new DocumentSource.Keyed(Document));

    internal Option<RhinoDoc> OpenOrigin()
        => Optional(RhinoDoc.FromRuntimeSerialNumber(Document)).Filter(doc => Belongs(doc)(this))
            || Origin.Bind(static path => Optional(RhinoDoc.FromFilePath(path.To())))
            || Model.Bind(static path => Optional(RhinoDoc.FromFilePath(path.To())));

    internal static Func<QueueJob, bool> Belongs(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        Option<FilePath> source = Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption());
        return job => source.Exists(path => job.Model == Some(path) || job.Origin == Some(path))
            || (job.Document == serial && job.Author.Match(Some: static author => author.IsCurrent(),
                None: () => source.IsNone && job.Origin.IsNone));
    }

    public static StoreCodec<QueueJob> Codec { get; } = DictionaryCodec.Info<QueueJob>();

    public Fin<string> Partition {
        get {
            Option<FilePath> source = OwnedSnapshot ? Origin : Model;
            return Codec.Encode(this with {
                Entries = Entries.Map(static entry => entry.RenderIdentity()).Strict(),
                RhinoVersion = 0,
                Model = source,
                Document = source.Map(static _ => 0u).IfNone(Document),
                Priority = 0,
                Starts = None,
                Date = None,
                Origin = None,
                Continuation = None,
                OwnedSnapshot = false,
                Target = None,
                Parent = None,
                Author = source.IsNone ? Author : None,
            }).Map(static encoded => ContentKeys.Of(nameof(QueueJob), encoded.Bytes.Span).Id.ToString("N"));
        }
    }

    public static IO<QueueJob> Of(RhinoDoc doc, RenderQueue queue)
        => IO.lift(() => {
            Option<FilePath> model = Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption());
            return new QueueJob(model, doc.RuntimeSerialNumber, queue.Entries.Filter(static entry => entry.Active), queue.Output, RhinoApp.ExeVersion) {
                Priority = queue.Priority,
                Starts = queue.Starts,
                Origin = model,
                Date = Some(DarkroomPlugIn.Today),
                DeliverOnComplete = queue.Target is QueueTarget.JobFile,
            };
        }).OnMainThread;

    public static IO<QueueJob> Read(FilePath path) => FilePublication.Read(path, Codec).Bind(found => IO.lift(found.ToFin(Fault.Of(FinishingReason.Missing, path))));

    internal HashMap<Guid, EncodedBytes> GradesAt(Option<QueueProgress> checkpoint)
        => checkpoint.Fold(Grades, static (grades, progress) => grades.AddOrUpdateRange(progress.Grades.AsIterable()));

    internal Fin<EffectChain> Grade(QueuedRender entry, LookLibrary looks, EffectChain stack, Option<QueueProgress> checkpoint = default)
        => (checkpoint.Bind(progress => progress.Grades.Find(entry.Id)) || Grades.Find(entry.Id))
            .Match(Some: Decoded, None: () => looks.Resolve(entry.Look, stack));

    private static readonly StoreCodec<EffectChain> s_effects = EffectCatalog.Standard.Info;

    internal static Fin<EncodedBytes> Encoded(EffectChain grade) => s_effects.Encode(grade);

    internal static Fin<EffectChain> Decoded(EncodedBytes grade) => s_effects.Decode(grade);

    internal int Remaining(int index)
        => Continuation.Bind(progress => progress.Take(Entries[index].Id))
            .Map(take => take.SkippedAt.IsSome ? 0 : int.Max(0, Entries[index].Frames - take.Frames.Count)).IfNone(() => Entries[index].Frames);

    internal bool Pending(int index)
        => Continuation.Bind(progress => progress.Take(Entries[index].Id)).ForAll(take => take.SkippedAt.IsNone
            && (Entries[index].Frames <= 0 || take.Frames.Count < Entries[index].Frames || take.Pending.IsSome));

    public IO<QueueJob> Snapshot(RhinoDoc doc)
        => from author in WorkerId.Current
           from folder in Snapshots
           let copy = folder[NamePart.Create(Guid.CreateVersion7().ToString("N")), s_model]
           from written in FilePublication.WritePath(copy, path => Copy(doc, path).Map(unit), FileWriteMode.CreateNew, suffix: Some(s_model))
           select this with { Model = Some(copy), Origin = Origin || Model, OwnedSnapshot = true, Author = Some(author) };

    public IO<Unit> ReleaseSnapshot
        => Model.Filter(path => OwnedSnapshot && Origin != Some(path) && path.Extension == Some(s_model)
                && Guid.TryParseExact(Path.GetFileNameWithoutExtension(path.To()), "N", out _))
            .Traverse(path =>
                from folder in Snapshots
                from open in IO.lift(() => RhinoDoc.FromFilePath(path.To()) is not null).OnMainThread
                from deleted in when(!open && path.Folder == folder, IO.lift(() => File.Delete(path.To()))).As()
                select unit).As().Map(unit);

    private static IO<FolderPath> Snapshots
        => KeptFrames.Folder.Bind(parent => IO.lift(() =>
            FolderPath.From(Directory.CreateDirectory(Path.Join(parent.To(), nameof(QueueJob))).FullName)));

    public IO<(QueueJob Job, FilePath File)> Packed(RhinoDoc doc, OutputFolder folder, Stem stem)
        => from stamp in IO.lift(static () => NamePart.From(LocalDateTimePattern.ExtendedIso.Format(
               DarkroomPlugIn.Clock.GetLocalNow().DateTime.ToLocalDateTime().With(TimeAdjusters.TruncateToSecond))))
           from author in WorkerId.Current
           let scope = Seq(stamp, NamePart.Create(Guid.CreateVersion7().ToString("N")))
           let version = new OutputVersioning.Unversioned()
           from delivery in IO.lift(DeliverOnComplete
               ? Output.Folder.Of(Model).Map(placed => Output with { Folder = new OutputFolder.Absolute(placed) })
               : Output)
           from placed in new FileOutput(folder, stem).Resolve(doc, [
               new OutputName(scope, version, [], None, s_model),
               new OutputName(scope, version, [], None, s_json),
               new OutputName(scope, version, [s_schema], None, s_json),
           ])
           from paths in IO.lift(placed.Map(static row => row.Path) switch {
               [var model, var job, var schema] => Fin.Succ((Model: model, Job: job, Schema: schema)),
               var other => Fault.Of(FinishingReason.Missing, other),
           })
           let packed = this with { Model = Some(paths.Model), Origin = Origin || Model, Output = delivery, Author = Some(author) }
           from staged in new FolderAddress(paths.Job.Folder).Use(IO.lift(static () => DarkroomPlugIn.Now), store =>
               StagedSet.PublishFiles(store, paths.Job.Folder, Guid.CreateVersion7(), nameof(QueueJob), [
                   (paths.Model, path => Copy(doc, path).Map(unit)),
                   (paths.Schema, static path => FilePublication.Write(path, DictionaryCodec.Info<QueueJob>().GetJsonSchemaAsNode(),
                       StoreCodec.Json<JsonNode>(DictionaryCodec.Options))),
                   (paths.Job, path => FilePublication.Write(path, packed, Codec)),
               ], static _ => unitIO, condition: Some<Precondition>(new Precondition.Absent())))
           select (packed, paths.Job);

    private static IO<FileWritten> Copy(RhinoDoc doc, FilePath path) => Exchange.Write(doc, new WriteTarget.Copy(path), ModelFormat.Default with { Bitmaps = true, RenderMeshes = true });

    public IO<Unit> Deliver(RhinoDoc doc, QueueProgress progress) {
        Seq<(QueuedRender First, TakeProgress Second)> finished = Entries.Zip(progress.Batch.Takes)
            .Filter(static row => !row.Second.Frames.IsEmpty).Strict();
        HashMap<Guid, HashSet<SequenceNumber>> included = toHashMap(finished.Map(static row =>
            (row.First.Id, toHashSet(row.Second.CompletedPositions))));
        return !HasSidecars ? unitIO :
            from current in LookLibrary.ReadWithGrade(doc)
            from plan in DeliveryPlan.For(doc, Output with { Targets = [] }, current.Looks, current.Grade.ActiveLook, current.Grade.Stack,
                finished.Map(static row => row.First), included, Date, Origin, progress.Committed(Entries), GradesAt(Some(progress)))
            from published in DeliveryReading.Publish(doc, plan)
            select unit;
    }
}
