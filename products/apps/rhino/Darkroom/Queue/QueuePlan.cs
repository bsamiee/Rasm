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
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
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
        })
            .Map(static encoded => ContentKeys.Of(nameof(QueueJob), hash => hash.Bytes(encoded.Bytes.Span)).Id.ToString("N"));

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

    public IO<QueueJob> Graded(RhinoDoc doc)
        => from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
           from libraries in LookLibrary.Of(doc).Read
           let looks = libraries.Head.IfNone(LookLibrary.Empty)
           from grades in Entries.Filter(entry => !Grades.ContainsKey(entry.Id)).MapM(entry =>
               from grade in looks.Resolve(doc, entry.Look, stack)
               from ready in IO.lift(s_grade.Encode(grade))
               select (entry.Id, ready))
           select this with { Grades = Grades + toHashMap(grades) };

    internal Fin<EffectChain> Grade(QueuedRender entry, LookLibrary looks, EffectChain stack)
        => Grades.Find(entry.Id).Match(Some: s_grade.Decode, None: () => looks.Resolve(entry.Look, stack));

    public IO<QueueJob> Snapshot(RhinoDoc doc)
        => from folder in Snapshots
           let copy = folder[NamePart.Create(Guid.CreateVersion7().ToString("N")), s_model]
           from written in Copy(doc, copy)
           select this with { Model = Some(copy), Origin = Origin || Model, OwnedSnapshot = true };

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
           let packed = this with { Model = Some(paths.Model), Origin = Origin || Model, Output = delivery }
           from staged in new FolderAddress(paths.Job.Folder).Use(IO.lift(static () => DarkroomPlugIn.Now), store =>
               StagedSet.PublishFiles(store, paths.Job.Folder, Guid.CreateVersion7(), nameof(QueueJob), [
                   (paths.Model, path => Copy(doc, path).Map(unit)),
                   (paths.Schema, path => FilePublication.Write(path, DictionaryCodec.Info<QueueJob>().GetJsonSchemaAsNode(), DictionaryCodec.Info<JsonNode>(), FileWriteMode.CreateNew)),
                   (paths.Job, path => FilePublication.Write(path, packed, Codec, FileWriteMode.CreateNew)),
               ], static _ => unitIO, Some<Precondition>(new Precondition.Absent())))
           select (packed, paths.Job);

    private static IO<FileWritten> Copy(RhinoDoc doc, FilePath path) => Exchange.Write(doc, new WriteTarget.Copy(path), ModelFormat.Default with { Bitmaps = true, RenderMeshes = true });

    public IO<Unit> Deliver(RhinoDoc doc, QueueProgress progress) {
        Seq<(QueuedRender First, TakeProgress Second)> finished = Entries.Zip(progress.Batch.Takes)
            .Filter(static row => !row.Second.Frames.IsEmpty).Strict();
        HashMap<Guid, HashSet<SequenceNumber>> included = toHashMap(finished.Map(static row =>
            (row.First.Id, toHashSet(row.Second.CompletedPositions))));
        return !HasSidecars ? unitIO :
            from catalogs in LookLibrary.Of(doc).Read
            from looks in IO.lift(catalogs.Head.ToFin(Fault.Of(DarkroomReason.Missing, nameof(LookLibrary))))
            from active in LookLibrary.ActiveLook(doc).Read
            from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
            from plan in DeliveryPlan.For(doc, Output with { Targets = [] }, looks, active.Head.Flatten(), stack,
                finished.Map(static row => row.First), included, Date, Origin, progress.Committed(Entries), Grades)
            from published in DeliveryReading.Publish(doc, plan)
            select unit;
    }
}

internal sealed record QueuePlan(RenderBatch Batch, RenderPlan Checked, Seq<Guid> Entries,
    Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> Formats) {
    public RenderBatch Sampled => Batch with { Takes = Batch.Takes.Map(static take => take with { Moments = take.Moments.Take(2) }) };
    public Seq<(Guid Entry, Seq<OutputName> Names)> Names => Entries.Zip(Batch.Takes).Map(row => (row.First,
        row.Second.Output.ToSeq().Bind(output => Formats.Bind(format =>
            (row.Second.Moments.IsEmpty ? Seq(Option<SequenceNumber>.None) : row.Second.Moments.Map(static moment => moment.Number))
                .Map(number => new OutputName(output.Scope, output.Version, format.Parts, number, format.Extension))))));

    // --- [PLANS]

    public static IO<QueuePlan> Of(RhinoDoc doc, QueueJob job, QueueSettings settings)
        => Inspect(doc, job, settings).Bind(plan => plan.Materialized(job.Entries));

    public static IO<QueuePlan> Inspect(RhinoDoc doc, QueueJob job, QueueSettings settings, Func<KeptGeneration, IO<Unit>>? recorded = null)
        => from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
           from libraries in LookLibrary.Of(doc).Read
           from looks in IO.lift(libraries.Head.ToFin(Fault.Of(DarkroomReason.Missing, nameof(LookLibrary))))
           from active in LookLibrary.ActiveLook(doc).Read
           from naming in job.Output.Scoped(doc, looks, active.Head.Flatten(), stack, job.Date, job.Origin)
           from parts in IO.lift(job.Output.Parts)
           from targeted in IO.lift(Fault.Unless(!job.DeliverOnComplete || !job.Output.Targets.IsEmpty || job.Output.ExportLut || job.Output.ExportStMap,
               DarkroomReason.Unplanned, nameof(OutputCapture.Targets)))
           from takes in job.Entries
               .Map(static (entry, index) => (Entry: entry, Index: index))
               .MapM(row => IO.lift(job.Grade(row.Entry, looks, stack))
                   .Bind(grade => Taken(doc, job.DeliverOnComplete, settings.KeptSide, row.Entry, grade, naming.Name(row.Entry), parts, recorded))
                   .MapFail(error => error.Is(Errors.Cancelled) ? error : Fault.Of(DarkroomReason.Unplanned, row.Entry.Label, row.Index, error)))
           select new QueuePlan(
               new RenderBatch(takes) { Clock = DarkroomPlugIn.Clock, Failure = job.Failure.IfNone(settings.Failure) },
               new RenderPlan(doc, takes.Map(static take => take.Job), Conversions.Present(job.DeliverOnComplete, job.Output.Output).ToSeq()),
               job.Entries.Map(static entry => entry.Id), parts);

    public IO<QueuePlan> Materialized(Seq<QueuedRender> entries)
        => entries.Zip(Batch.Takes).MapM(row => row.First.Moments(Checked.Document, row.Second.Job.Camera)
            .Map(moments => row.Second with { Moments = moments })).Map(takes => this with { Batch = Batch with { Takes = takes } });

    private static IO<RenderTake> Taken(
        RhinoDoc doc, bool deliver, int side, QueuedRender entry, EffectChain stack, Fin<FileOutput> named,
        Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> parts, Func<KeptGeneration, IO<Unit>>? recorded)
        => from scope in IO.lift(deliver && !parts.IsEmpty ? named.Map(Some) : Fin.Succ(Option<FileOutput>.None))
           from frames in IO.lift(Fault.Unless(entry.Frames > 0, RhinoReason.OutOfRange, entry.Frames))
           from job in entry.JobFor(doc)
           select new RenderTake(job with { Closes = job.Start is not RenderStart.Region { Output: RegionOutput.Viewport } }, scope,
               frame => Kept(entry, stack, side, frame, recorded)
               >> (scope.IsSome
                   ? IO.lift(parts.Traverse(part => part.Target.Staged(FramePrint.Of(frame), stack, part.Parts, entry.PrintDensity)).As())
                   : IO.pure(Seq<StagedFile>())));

    private static IO<Unit> Kept(QueuedRender entry, EffectChain stack, int side, TakeFrame frame, Func<KeptGeneration, IO<Unit>>? recorded)
        => (from stamp in DocumentEvents.Stamp(frame.Document)
            from run in DarkroomEffect.Definition.Run(Some(frame.Document), stack)
            from graded in use(GradedFrame.Open(run with { PreviousCamera = frame.PreviousCamera, Time = frame.Moment.Time }, frame.Session, frame.Camera))
            from kept in KeptFrames.Save(entry.Id, frame.Moment.Number.IfNone(SequenceNumber.MinValue),
                graded, side, Some(stamp))
            from saved in recorded is null ? unitIO : recorded(kept)
            select unit).Bracket();

    // --- [STORAGE]

    public static IO<long> RequiredKeptBytes(RhinoDoc doc, QueueJob job, QueueSettings settings, HashSet<int> excluded = default)
        => RequiredStorage(doc, job, settings, excluded).Map(static budget => budget.Kept);

    public static IO<(long Kept, long Delivery)> RequiredStorage(RhinoDoc doc, QueueJob job, QueueSettings settings, HashSet<int> excluded)
        => from bound in IO.lift(PixelExtent.Validated(settings.KeptSide, settings.KeptSide))
           let pending = job.Entries.Map((entry, index) => {
               Option<TakeProgress> previous = job.Continuation.Bind(progress => progress.Batch.Takes.At(index));
               int done = previous.Map(static take => take.Frames.Count).IfNone(0);
               return (Entry: entry, Frames: excluded.Contains(index) || previous.Exists(static take => take.SkippedAt.IsSome) ? 0 : int.Max(0, entry.Frames - done));
           })
               .Filter(static row => row.Frames > 0).Strict()
           from sizes in toSeq(pending.GroupBy(static row => (row.Entry.View, row.Entry.Framing, row.Entry.Size, row.Entry.Overscan)))
               .MapM(views => Extent(doc, views.First().Entry).Map(extent => (Extent: extent, Rows: toSeq(views).Strict())))
           from delivery in job.DeliverOnComplete && !sizes.IsEmpty && !job.Output.Targets.IsEmpty
               ? from current in EffectList.State<DarkroomEffect, EffectChain>(doc)
                 from catalogs in LookLibrary.Of(doc).Read
                 let looks = catalogs.Head.IfNone(LookLibrary.Empty)
                 from quotes in IO.lift(sizes.Bind(size => size.Rows.Map(row => (size.Extent, row.Entry, row.Frames)))
                     .Traverse(row => job.Grade(row.Entry, looks, current).Map(grade => (Int128)row.Frames * job.Output.Targets.Map(target =>
                         (Int128)target.EstimatedBytes(row.Extent, grade, Some(GradedFrame.CaptureChannels))).Sum())).As())
                 select quotes.Sum()
               : IO.pure((Int128)0)
           select (Kept: long.CreateSaturating(sizes.Map(row => {
               PixelExtent proxy = row.Extent.Fitted(bound);
               return ((Int128)Pixels(row.Extent) + (proxy == row.Extent ? 0L : Pixels(proxy)))
                   * row.Rows.Sum(static entry => (long)entry.Frames) * GradedFrame.KeptPixelBytes;
           }).Sum()), Delivery: long.CreateSaturating(delivery));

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
