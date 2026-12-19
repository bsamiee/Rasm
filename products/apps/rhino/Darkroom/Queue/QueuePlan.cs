using System.Drawing;
using System.Text.Json.Nodes;
using System.Text.Json.Schema;
using Darkroom.Looks;
using Darkroom.Output;
using NodaTime;
using NodaTime.Text;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Telemetry;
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

    // --- [FILES]

    private static readonly FileExtension s_model = FileExtension.Create(".3dm");
    private static readonly FileExtension s_json = FileExtension.Create(".json");
    private static readonly NamePart s_schema = NamePart.Create("Schema");
    private static readonly StoreCodec<EffectChain> s_grade = EffectCatalog.Standard.Info;

    public static StoreCodec<QueueJob> Codec { get; } = DictionaryCodec.Info<QueueJob>();

    public Fin<string> Partition
        => Codec.Encode(this with {
            RhinoVersion = 0,
            Model = OwnedSnapshot ? Origin : Model,
            Document = (OwnedSnapshot ? Origin : Model).Map(static _ => 0u).IfNone(Document),
            Priority = 0,
            Starts = None,
            Date = None,
            Origin = None,
            Continuation = None,
            OwnedSnapshot = false,
            Target = None,
            Parent = None,
            Author = (OwnedSnapshot ? Origin : Model).IsNone ? Author : None,
        })
            .Map(static encoded => ContentKeys.Of(nameof(QueueJob), hash => ContentKeys.Bytes(hash, encoded.Bytes.Span)).Id.ToString("N"));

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

    public static IO<QueueJob> Read(FilePath path) => FilePublication.Read(path, Codec).Bind(found => IO.lift(found.ToFin(Fault.Of(DarkroomReason.Missing, path))));

    internal HashMap<Guid, EncodedBytes> GradesAt(Option<QueueProgress> checkpoint)
        => checkpoint.Fold(Grades, static (grades, progress) => grades.AddOrUpdateRange(progress.Grades.AsIterable()));

    internal Fin<EffectChain> Grade(QueuedRender entry, LookLibrary looks, EffectChain stack, Option<QueueProgress> checkpoint = default)
        => (checkpoint.Bind(progress => progress.Grades.Find(entry.Id)) || Grades.Find(entry.Id))
            .Match(Some: Decoded, None: () => looks.Resolve(entry.Look, stack));

    internal static Fin<EncodedBytes> Encoded(EffectChain grade) => s_grade.Encode(grade);

    internal static Fin<EffectChain> Decoded(EncodedBytes grade) => s_grade.Decode(grade);

    internal int Remaining(int index)
        => Continuation.Bind(progress => progress.Batch.Takes.At(index))
            .Map(take => take.SkippedAt.IsSome ? 0 : int.Max(0, Entries[index].Frames - take.Frames.Count)).IfNone(() => Entries[index].Frames);

    internal bool Pending(int index)
        => Continuation.Bind(progress => progress.Batch.Takes.At(index)).ForAll(take => take.SkippedAt.IsNone
            && (Entries[index].Frames <= 0 || take.Frames.Count < Entries[index].Frames || take.Pending.IsSome));

    public IO<QueueJob> Snapshot(RhinoDoc doc)
        => from author in WorkerId.Current
           from folder in Snapshots
           let copy = folder[NamePart.Create(Guid.CreateVersion7().ToString("N")), s_model]
           from written in FilePublication.WritePath(copy, path => Copy(doc, path).Map(unit), FileWriteMode.CreateNew, suffix: Some(s_model))
           select this with { Model = Some(copy), Origin = Origin || Model, OwnedSnapshot = true, Author = Some(author) };

    public IO<Unit> ReleaseSnapshot
        => from folder in Snapshots
           from open in IO.lift(() => Conversions.Rows(RhinoDoc.OpenDocuments())
               .Exists(doc => Model.Exists(path => string.Equals(path.To(), doc.Path, StringComparison.Ordinal)))).OnMainThread
           from deleted in Model.Filter(path => OwnedSnapshot && !open && !Origin.Exists(origin => origin == path) && path.Folder == folder && path.Extension == Some(s_model)
               && Guid.TryParseExact(Path.GetFileNameWithoutExtension(path.To()), "N", out _))
               .Traverse(path => IO.lift(() => File.Delete(path.To()))).As()
           select unit;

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
               var other => Fault.Of(DarkroomReason.Missing, other),
           })
           let packed = this with { Model = Some(paths.Model), Origin = Origin || Model, Output = delivery, Author = Some(author) }
           from keys in IO.lift((
               DeliveryPlan.RelativeKey(paths.Job.Folder, paths.Model),
               DeliveryPlan.RelativeKey(paths.Job.Folder, paths.Schema),
               DeliveryPlan.RelativeKey(paths.Job.Folder, paths.Job))
               .Apply(static (model, schema, job) => (Model: model, Schema: schema, Job: job)).As())
           from schemaBytes in IO.lift(StoreCodec.Json<JsonNode>(DictionaryCodec.Options).Encode(DictionaryCodec.Info<QueueJob>().GetJsonSchemaAsNode()))
           from jobBytes in IO.lift(Codec.Encode(packed))
           from staged in new FolderAddress(paths.Job.Folder).Use(IO.lift(static () => DarkroomPlugIn.Now), store =>
               StagedSet.Publish(store, Guid.CreateVersion7(), nameof(QueueJob), [
                   new StagedItem(keys.Model, keys.Model, new StagedSource.PathWriter(path => Copy(doc, path).Map(unit), Some(s_model))),
                   new StagedItem(keys.Schema, keys.Schema, new StagedSource.Bytes(schemaBytes.Bytes)),
                   new StagedItem(keys.Job, keys.Job, new StagedSource.Bytes(jobBytes.Bytes)),
               ], DigestKind.Xxh128, condition: Some<Precondition>(new Precondition.Absent())))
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

internal sealed class QueuePlan(RhinoDoc document, Seq<QueuePlan.PlannedTake> entries, Seq<FileOutput> outputs, TakeFailure failure,
    Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> formats, Seq<RenderFinding> refusals) {
    internal sealed record PlannedTake(int Index, QueuedRender Entry, EffectChain Grade, EncodedBytes FrozenGrade, RenderTake Take);

    public Seq<PlannedTake> Entries { get; } = entries;
    public Seq<RenderFinding> Refusals { get; } = refusals;
    public Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> Formats { get; } = formats;
    public RenderBatch Batch { get; } = new(entries.Map(static row => row.Take).Strict()) { Clock = DarkroomPlugIn.Clock, Failure = failure };
    public RenderPlan Checked { get; } = new(document, entries.Map(static row => row.Take.Job).Strict(), outputs);

    public RenderBatch Sampled => Batch with { Takes = Batch.Takes.Map(static take => take with { Moments = take.Moments.Take(2) }) };
    public Seq<(Guid Entry, Seq<OutputName> Names)> Names => Entries.Map(row => (row.Entry.Id,
        row.Take.Output.ToSeq().Bind(output => Formats.Bind(format =>
            (row.Take.Moments.IsEmpty ? Seq(Option<SequenceNumber>.None) : row.Take.Moments.Map(static moment => moment.Number))
                .Map(number => new OutputName(output.Scope, output.Version, format.Parts, number, format.Extension))))));

    internal QueuePlan Without(HashSet<int> excluded)
        => excluded.IsEmpty ? this : With(Entries.Filter(row => !excluded.Contains(row.Index)).Strict(), Refusals);

    private QueuePlan With(Seq<PlannedTake> rows, Seq<RenderFinding> findings)
        => new(Checked.Document, rows, Checked.Outputs, Batch.Failure, Formats, findings);

    // --- [PLANS]

    public static IO<QueuePlan> Of(RhinoDoc doc, QueueJob job, QueueSettings settings)
        => Inspect(doc, job, settings).Bind(static plan => plan.Materialized);

    public static IO<QueuePlan> Inspect(RhinoDoc doc, QueueJob job, QueueSettings settings, Func<KeptGeneration, IO<Unit>>? recorded = null)
        => from open in IO.lift(() => Fault.Unless(!doc.IsClosing, RhinoReason.Exited, doc.RuntimeSerialNumber)).OnMainThread
           from current in LookLibrary.ReadWithGrade(doc)
           let looks = current.Looks
           let grade = current.Grade
           from parts in job.DeliverOnComplete ? IO.lift(job.Output.Parts)
               : IO.pure(Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)>())
           from targeted in IO.lift(Fault.Unless(!job.DeliverOnComplete || !job.Output.Targets.IsEmpty || job.Output.ExportLut || job.Output.ExportStMap,
               DarkroomReason.Unplanned, nameof(OutputCapture.Targets)))
           from naming in parts.IsEmpty ? IO.pure(Option<Func<QueuedRender, Fin<FileOutput>>>.None) :
               job.Output.Scoped(doc, looks, grade.ActiveLook, grade.Stack, job.Date, job.Origin).Map(static names => Some(names.Name))
           let pending = job.Entries.Map(static (entry, index) => (Entry: entry, Index: index))
               .Filter(row => job.Pending(row.Index)).Strict()
           from grades in pending.Map(row => (row.Entry.Look, Frozen: job.Grades.Find(row.Entry.Id))).Distinct()
               .MapM(key => Capture(from resolved in Resolved(doc, looks, grade.Stack, key.Look, key.Frozen)
                                    from frozen in IO.lift(key.Frozen.Match(Some: Fin.Succ, None: () => QueueJob.Encoded(resolved)))
                                    select (Grade: resolved, Frozen: frozen)).Map(result => (key, result)))
           let graded = toHashMap(grades)
           from planned in pending.MapM(row =>
               Capture(from plannedGrade in graded[(row.Entry.Look, job.Grades.Find(row.Entry.Id))]
                           .Match(Right: IO.pure, Left: static refused => IO.fail<(EffectChain Grade, EncodedBytes Frozen)>(refused.Cause))
                       from take in Taken(doc, settings.KeptSide, row.Entry, plannedGrade.Grade, naming, parts, recorded)
                       select new PlannedTake(row.Index, row.Entry, plannedGrade.Grade, plannedGrade.Frozen, take))
                   .Map(result => (row.Entry, row.Index, Result: result)))
           let ready = planned.Choose(static row => row.Result.ToOption()).Strict()
           let refused = planned.Choose(row => row.Result.Match(Right: static _ => Option<RenderFinding>.None,
               Left: refusal => Some(QueueChecks.Refusal(doc, row.Entry, row.Index, refusal.Cause)))).Strict()
           select new QueuePlan(doc, ready, Conversions.Present(job.DeliverOnComplete, job.Output.Output).ToSeq(),
               job.Failure.IfNone(settings.Failure), parts, refused);

    public IO<QueuePlan> Materialized
        => Entries.MapM(row => Capture(row.Entry.Moments(Checked.Document, row.Take.Job.Camera)
            .Map(moments => row with { Take = row.Take with { Moments = moments } }))
            .Map(result => (Row: row, Result: result)))
            .Map(planned => With(planned.Choose(static row => row.Result.ToOption()).Strict(), Refusals + planned.Choose(row => row.Result.Match(
                Right: static _ => Option<RenderFinding>.None,
                Left: refusal => Some(QueueChecks.Refusal(Checked.Document, row.Row.Entry, row.Row.Index, refusal.Cause))))));

    internal sealed record Refused(Error Cause);

    internal static IO<Either<Refused, T>> Capture<T>(IO<T> work)
        => work.Map(static value => Right<Refused, T>(value)) | @catch(static error => !(error.Is(Errors.Cancelled) || error.IsCancellation || DataReason.Fenced.IsCauseOf(error)
            || error.Only(RhinoReason.Exited) || error.HasException<ObjectDisposedException>() || error.HasException<OutOfMemoryException>()),
            static error => IO.pure(Left<Refused, T>(new(error))));

    private static IO<EffectChain> Resolved(RhinoDoc doc, LookLibrary looks, EffectChain stack, Option<Guid> look, Option<EncodedBytes> frozen)
        => IO.lift(frozen.Match(Some: QueueJob.Decoded, None: () => looks.Resolve(look, stack)))
            .Bind(grade => LookLibrary.Ready(doc, grade).Map(_ => grade));

    private static IO<RenderTake> Taken(
        RhinoDoc doc, int side, QueuedRender entry, EffectChain stack, Option<Func<QueuedRender, Fin<FileOutput>>> naming,
        Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> parts, Func<KeptGeneration, IO<Unit>>? recorded)
        => from scope in IO.lift(naming.Traverse(name => name(entry)).As())
           from frames in IO.lift(Fault.Unless(entry.Frames > 0, RhinoReason.OutOfRange, entry.Frames))
           from job in entry.JobFor(doc)
           select new RenderTake(job with { Closes = job.Start is not RenderStart.Region { Output: RegionOutput.Viewport } }, scope,
               frame => (from stamp in DocumentEvents.Stamp(frame.Document)
                         from run in DarkroomEffect.Definition.Run(Some(frame.Document), stack)
                         from graded in use(GradedFrame.Open(run with { PreviousCamera = frame.PreviousCamera, Time = frame.Moment.Time }, frame.Session, frame.Camera))
                         from kept in KeptFrames.Save(entry.Id, frame.Moment.Number.IfNone(SequenceNumber.MinValue), graded, side, Some(stamp))
                         from saved in recorded is null ? unitIO : recorded(kept)
                         select unit).Bracket()
               >> (scope.IsSome
                   ? IO.lift(parts.Traverse(part => part.Target.Staged(FramePrint.Of(frame), stack, part.Parts, entry.PrintDensity)).As())
                   : IO.pure(Seq<StagedFile>())));

    // --- [STORAGE]

    public static IO<long> RequiredKeptBytes(RhinoDoc doc, QueueJob job, QueueSettings settings, HashSet<int> excluded = default)
        => Inspect(doc, job, settings).Bind(plan => plan.Without(excluded).RequiredStorage(job, settings)).Map(static budget => budget.Kept);

    internal IO<(long Kept, long Delivery, Seq<RenderFinding> Refusals)> RequiredStorage(QueueJob job, QueueSettings settings)
        => from bound in IO.lift(PixelExtent.Validated(settings.KeptSide, settings.KeptSide))
           let doc = Checked.Document
           from measured in toSeq(Entries.GroupBy(static row => (row.Entry.View, row.Entry.SourceId, row.Entry.Framing, row.Entry.Size, row.Entry.Overscan)))
               .MapM(views => Capture(Extent(doc, views.First().Entry)).Map(extent => (Extent: extent, Rows: toSeq(views).Strict())))
           let sizes = measured.Choose(set => set.Extent.ToOption().Map(extent => (Extent: extent, set.Rows))).Strict()
           let refused = measured.Bind(set => set.Extent.Match(Right: static _ => Seq<RenderFinding>(),
               Left: refusal => set.Rows.Map(row => QueueChecks.Refusal(doc, row.Entry, row.Index, refusal.Cause))))
           let delivery = !job.DeliverOnComplete ? (Int128)0 : sizes.Map(set => set.Rows.Map(row =>
               (Int128)job.Remaining(row.Index) * job.Output.Targets.Map(target =>
                   (Int128)target.EstimatedBytes(set.Extent, row.Grade, Some(GradedFrame.CaptureChannels))).Sum()).Sum()).Sum()
           let kept = sizes.Map(set => {
               PixelExtent proxy = set.Extent.Fitted(bound);
               return ((Int128)Pixels(set.Extent) + (proxy == set.Extent ? 0L : Pixels(proxy)))
                   * set.Rows.Sum(row => (long)job.Remaining(row.Index)) * GradedFrame.KeptPixelBytes;
           }).Sum()
           select (Kept: long.CreateSaturating(kept), Delivery: long.CreateSaturating(delivery), Refusals: refused);

    private static long Pixels(PixelExtent extent) => (long)extent.Width * extent.Height;

    private static IO<Size> Padded(RhinoDoc doc, QueuedRender entry, Size size)
        => entry.Camera(doc)
            .Bind(camera => IO.lift(() => camera.Sized(size).Bind(sized => sized.Overscanned(entry.Overscan)).Map(static result => result.Padded.Pixels)));

    private static IO<PixelExtent> Extent(RhinoDoc doc, QueuedRender entry)
        => from size in entry.Size switch {
            RenderSize.Fixed { Pixels: var pixels } => IO.pure(pixels),
            RenderSize.Viewport => entry.Source(doc).Bind(view => view.ViewportSize(doc)),
        }
           from padded in entry.Overscan > 0d ? Padded(doc, entry, size) : IO.pure(size)
           from extent in IO.lift(PixelExtent.Validated(padded.Width, padded.Height))
           select extent;
}
