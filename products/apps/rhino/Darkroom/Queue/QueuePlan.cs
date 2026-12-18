using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.Json.Nodes;
using System.Text.Json.Schema;
using Darkroom.Looks;
using Darkroom.Output;
using NodaTime;
using NodaTime.Text;
using Rasm.Data;
using Rasm.Data.Files;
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
using Rasm.RhinoCommon.Viewport.Cameras;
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
    public bool DeliverOnComplete { get; init; }

    // --- [FILES]

    private static readonly FileExtension s_model = FileExtension.Create(".3dm");
    private static readonly FileExtension s_json = FileExtension.Create(".json");
    private static readonly NamePart s_schema = NamePart.Create("Schema");

    public static StoreCodec<QueueJob> Codec { get; } = DictionaryCodec.Info<QueueJob>();

    public Fin<string> Partition
        => Codec.Encode(this with {
            RhinoVersion = 0,
            Document = Model.Map(static _ => 0u).IfNone(Document),
            Priority = 0,
            Starts = None,
            Date = None,
            Origin = None,
            Continuation = None,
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

    public IO<QueueJob> Snapshot(RhinoDoc doc)
        => from modified in IO.lift(() => doc.Modified).OnMainThread
           from saved in IO.lift(() => Model.Exists(path => File.Exists(path.To())))
           from snapshot in (modified || !saved)
               ? from folder in Snapshots
                 let copy = folder[NamePart.Create(Guid.CreateVersion7().ToString("N")), s_model]
                 from written in Copy(doc, copy)
                 select this with { Model = Some(copy), Origin = Origin || Model }
               : IO.pure(this)
           select snapshot;

    public IO<Unit> ReleaseSnapshot
        => from folder in Snapshots
           from open in IO.lift(() => Conversions.Rows(RhinoDoc.OpenDocuments())
               .Exists(doc => Model.Exists(path => string.Equals(path.To(), doc.Path, StringComparison.Ordinal)))).OnMainThread
           from deleted in Model.Filter(path => !open && !Origin.Exists(origin => origin == path) && path.Folder == folder && path.Extension == Some(s_model)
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
               ? (Output.Folder.Of(Model), Output.Stem.Of(Model)).Apply((placed, named) => Output with {
                   Folder = new OutputFolder.Absolute(placed),
                   Stem = new Stem.Literal(named),
               }).As()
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
           from copied in Copy(doc, paths.Model)
           let packed = this with { Model = Some(paths.Model), Origin = Origin || Model, Output = delivery }
           from schema in FilePublication.Write(paths.Schema, DictionaryCodec.Info<QueueJob>().GetJsonSchemaAsNode(), DictionaryCodec.Info<JsonNode>(), FileWriteMode.CreateNew)
           from job in FilePublication.Write(paths.Job, packed, Codec, FileWriteMode.CreateNew)
           select (packed, paths.Job);

    private static IO<FileWritten> Copy(RhinoDoc doc, FilePath path) => Exchange.Write(doc, new WriteTarget.Copy(path), ModelFormat.Default with { Bitmaps = true, RenderMeshes = true });

    public IO<Unit> Deliver(RhinoDoc doc, BatchProgress batch) {
        Seq<(QueuedRender First, TakeProgress Second)> finished = Entries.Zip(batch.Takes)
            .Filter(static row => !row.Second.Frames.IsEmpty).Strict();
        HashSet<(Guid Entry, int Moment)> included = toHashSet(finished.Bind(static row =>
            toSeq(Enumerable.Range(SequenceNumber.MinValue.To(), row.Second.Frames.Count)).Map(moment => (row.First.Id, moment))));
        return !Output.ExportLut && !Output.ExportStMap ? unitIO :
            from catalogs in LookLibrary.Of(doc).Read
            from looks in IO.lift(catalogs.Head.ToFin(Fault.Of(DarkroomReason.Missing, nameof(LookLibrary))))
            from active in LookLibrary.ActiveLook(doc).Read
            from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
            from plan in DeliveryPlan.For(doc, Output with { Targets = [] }, looks, active.Head.Flatten(), stack,
                finished.Map(static row => row.First), Some(included), Date)
            from published in DeliveryReading.Publish(doc, plan)
            select unit;
    }
}

internal sealed record QueuePlan(RenderBatch Batch, RenderPlan Checked, Seq<(Guid Entry, Seq<OutputName> Names)> Names) {
    public RenderBatch Sampled => Batch with { Takes = Batch.Takes.Map(static take => take with { Moments = take.Moments.Take(2) }) };

    // --- [PLANS]

    public static IO<QueuePlan> Of(RhinoDoc doc, QueueJob job, QueueSettings settings)
        => from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
           from libraries in LookLibrary.Of(doc).Read
           from looks in IO.lift(libraries.Head.ToFin(Fault.Of(DarkroomReason.Missing, nameof(LookLibrary))))
           from active in LookLibrary.ActiveLook(doc).Read
           from naming in job.Output.Scoped(doc, looks, active.Head.Flatten(), stack, job.Date)
           from parts in IO.lift(job.Output.Parts)
           from targeted in IO.lift(Fault.Unless(!job.DeliverOnComplete || !job.Output.Targets.IsEmpty || job.Output.ExportLut || job.Output.ExportStMap,
               DarkroomReason.Unplanned, nameof(OutputCapture.Targets)))
           from takes in job.Entries
               .Map(static (entry, index) => (Entry: entry, Index: index))
               .MapM(row => Taken(doc, job.DeliverOnComplete, settings.KeptSide, row.Entry, row.Entry.Stack(looks, stack), naming.Name(row.Entry), parts)
                   .MapFail(error => error.Is(Errors.Cancelled) ? error : Fault.Of(DarkroomReason.Unplanned, row.Entry.Label, row.Index, error)))
           select new QueuePlan(
               new RenderBatch(takes.Map(static taken => taken.Take)) { Clock = DarkroomPlugIn.Clock, Failure = settings.Failure },
               new RenderPlan(doc, takes.Map(static taken => taken.Take.Job), Conversions.Present(job.DeliverOnComplete, job.Output.Output).ToSeq()),
               job.Entries.Zip(takes).Map(static row => (Entry: row.First.Id, row.Second.Names)));

    private static IO<(RenderTake Take, Seq<OutputName> Names)> Taken(
        RhinoDoc doc, bool deliver, int side, QueuedRender entry, EffectChain stack, Fin<FileOutput> named,
        Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> parts)
        => from scope in IO.lift(deliver ? named.Map(Some) : named.ToOption())
           from moments in entry.Series.Traverse(series => RenderMoment.Of(doc, series.Sequence, series.Rate)).As()
           let shots = moments.ToSeq().Flatten()
           let numbers = shots.IsEmpty ? Seq(Option<SequenceNumber>.None) : shots.Map(static shot => shot.Number)
           let names = scope.ToSeq().Bind(held => parts.Bind(part =>
               numbers.Map(number => new OutputName(held.Scope, held.Version, part.Parts, number, part.Extension))))
           let delivered = scope.Filter(_ => deliver && !parts.IsEmpty)
           select (new RenderTake(entry.Job, delivered, frame => Kept(entry, stack, side, frame)
               >> (delivered.IsSome
                   ? IO.lift(parts.Traverse(part => part.Target.Staged(FramePrint.Of(frame), stack, part.Parts)).As())
                   : IO.pure(Seq<StagedFile>()))) { Moments = shots }, names);

    private static IO<Unit> Kept(QueuedRender entry, EffectChain stack, int side, TakeFrame frame)
        => (from stamp in DocumentEvents.Stamp(frame.Document)
            from run in DarkroomEffect.Definition.Run(Some(frame.Document), stack)
            from graded in use(GradedFrame.Open(run with { PreviousCamera = frame.PreviousCamera }, frame.Session, frame.Camera))
            from kept in KeptFrames.Keep(entry.Id, frame.Moment.Number.Map(static number => number.To()).IfNone(SequenceNumber.MinValue.To()),
                graded, side, Some(stamp))
            select kept).Bracket();

    // --- [STORAGE]

    public static IO<long> RequiredKeptBytes(RhinoDoc doc, QueueJob job, QueueSettings settings, HashSet<int> excluded = default)
        => from bound in IO.lift(PixelExtent.Validated(settings.KeptSide, settings.KeptSide))
           let pending = job.Entries.Map((entry, index) => {
               Option<TakeProgress> previous = job.Continuation.Bind(progress => progress.Batch.Takes.At(index));
               int done = previous.Map(static take => take.Frames.Count).IfNone(0);
               return (Entry: entry, Frames: excluded.Contains(index) || previous.Exists(static take => take.SkippedAt.IsSome) ? 0 : int.Max(0, entry.Frames - done));
           })
               .Filter(static row => row.Frames > 0).Strict()
           from sizes in toSeq(pending.GroupBy(static row => (row.Entry.View, row.Entry.Size, row.Entry.Overscan)))
               .MapM(views => Extent(doc, views.First().Entry).Map(extent => (Extent: extent, Frames: views.Sum(static entry => (long)entry.Frames))))
           let planes = toSeq(GuideRole.Items).Count + 1
           select long.CreateSaturating(sizes.Map(row => ((Int128)Pixels(row.Extent) + Pixels(row.Extent.Fitted(bound)))
               * row.Frames * planes * Unsafe.SizeOf<Vector4>()).Sum());

    private static long Pixels(PixelExtent extent) => (long)extent.Width * extent.Height;

    private static IO<Size> Padded(RhinoDoc doc, QueuedRender entry, Size size)
        => new CameraSource.Rendered(Some(entry.View)).Read(doc)
            .Bind(camera => IO.lift(() => camera.Sized(size).Bind(sized => sized.Overscanned(entry.Overscan)).Map(static result => result.Padded.Pixels)));

    private static IO<PixelExtent> Extent(RhinoDoc doc, QueuedRender entry)
        => from size in entry.Size switch {
            RenderSize.Fixed { Pixels: var pixels } => IO.pure(pixels),
            RenderSize.Viewport => RenderSettingsSource.Within(doc, [entry.View.Chosen, entry.Size.Chosen], RenderFraming.Extent.Read(doc)).OnMainThread,
        }
           from padded in entry.Overscan > 0d ? Padded(doc, entry, size) : IO.pure(size)
           from extent in IO.lift(PixelExtent.Validated(padded.Width, padded.Height))
           select extent;
}
