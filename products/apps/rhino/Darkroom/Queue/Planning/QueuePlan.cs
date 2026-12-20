using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Runs;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue.Planning;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed class QueuePlan(RhinoDoc document, Seq<QueuePlan.PlannedTake> entries, Seq<FileOutput> outputs, TakeFailure failure,
    Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> formats, Seq<RenderFinding> refusals) {
    internal sealed record PlannedTake(int Index, QueuedRender Entry, EffectChain Grade, EncodedBytes FrozenGrade, RenderTake Take);

    public Seq<PlannedTake> Entries { get; } = entries;
    public Seq<RenderFinding> Refusals { get; } = refusals;
    public Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> Formats { get; } = formats;
    public RenderBatch Batch { get; } = new(entries.Map(static row => row.Take).Strict()) { Clock = DarkroomPlugIn.Clock, Failure = failure };
    public RenderPlan Checked { get; } = new(document, entries.Map(static row => row.Take.Job).Strict(), outputs);

    internal RenderBatch Sample(int frames) => Batch with { Takes = Batch.Takes.Map(take => take with { Moments = take.Moments.Take(frames) }) };
    internal Seq<OutputName> NamesFor(FileOutput output, Seq<Option<SequenceNumber>> positions)
        => Formats.Bind(format => positions.Map(position => new OutputName(output.Scope, output.Version, format.Parts, position, format.Extension)));

    internal QueuePlan Without(HashSet<int> excluded)
        => excluded.IsEmpty ? this : With(Entries.Filter(row => !excluded.Contains(row.Index)).Strict(), Refusals);

    private QueuePlan With(Seq<PlannedTake> rows, Seq<RenderFinding> findings)
        => new(Checked.Document, rows, Checked.Outputs, Batch.Failure, Formats, findings);

    // --- [PLANS]

    public static IO<QueuePlan> Inspect(RhinoDoc doc, QueueJob job, QueueSettings settings, Func<KeptGeneration, IO<Unit>>? recorded = null)
        => from open in IO.lift(() => Fault.Unless(!doc.IsClosing, RhinoReason.Exited, doc.RuntimeSerialNumber)).OnMainThread
           from current in LookLibrary.ReadWithGrade(doc)
           let grade = current.Grade
           from parts in job.DeliverOnComplete ? IO.lift(job.Output.Parts)
               : IO.pure(Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)>())
           from targeted in IO.lift(Fault.Unless(!job.DeliverOnComplete || !job.Output.Targets.IsEmpty || job.Output.ExportLut || job.Output.ExportStMap,
               DarkroomReason.Unplanned, nameof(OutputCapture.Targets)))
           from naming in parts.IsEmpty ? IO.pure(Option<Func<QueuedRender, Fin<FileOutput>>>.None) :
               job.Output.Scoped(doc, current.Looks, grade.ActiveLook, grade.Stack, job.Date, job.Origin).Map(static names => Some(names.Name))
           let pending = job.Entries.Map((entry, index) => (Entry: entry, Index: index, Look: (entry.Look, Frozen: job.Grades.Find(entry.Id))))
               .Filter(row => job.Pending(row.Index)).Strict()
           from grades in pending.Map(static row => row.Look).Distinct().MapM(key =>
               Capture(from resolved in IO.lift(key.Frozen.Match(Some: QueueJob.Decoded, None: () => current.Looks.Resolve(key.Look, grade.Stack)))
                       from ready in LookLibrary.Ready(doc, resolved)
                       from frozen in IO.lift(key.Frozen.Match(Some: Fin.Succ, None: () => QueueJob.Encoded(resolved)))
                       select (Grade: resolved, Frozen: frozen)).Map(result => (key, result)))
           let graded = toHashMap(grades)
           from planned in Reviewed(doc, pending.Map(row => (row.Entry, row.Index,
               from resolved in graded[row.Look].Match(Right: IO.pure, Left: IO.fail<(EffectChain Grade, EncodedBytes Frozen)>)
               from take in Taken(doc, settings.KeptSide, row.Entry, resolved.Grade, naming, parts, recorded)
               select new PlannedTake(row.Index, row.Entry, resolved.Grade, resolved.Frozen, take))))
           select new QueuePlan(doc, planned.Ready, Conversions.Present(job.DeliverOnComplete, job.Output.Output).ToSeq(),
               job.Failure.IfNone(settings.Failure), parts, planned.Refused);

    public IO<QueuePlan> Materialized
        => Reviewed(Checked.Document, Entries.Map(row => (row.Entry, row.Index, row.Entry.Moments(Checked.Document, row.Take.Job.Camera)
            .Map(moments => row with { Take = row.Take with { Moments = moments } }))))
            .Map(planned => With(planned.Ready, Refusals + planned.Refused));

    private static IO<(Seq<PlannedTake> Ready, Seq<RenderFinding> Refused)> Reviewed(RhinoDoc doc, Seq<(QueuedRender Entry, int Index, IO<PlannedTake> Work)> rows)
        => rows.MapM(row => Capture(row.Work, error => QueueChecks.Refusal(doc, row.Entry, row.Index, error)))
            .Map(planned => (planned.Choose(static row => row.ToOption()).Strict(),
                planned.Choose(static row => row.Match(Right: static _ => Option<RenderFinding>.None, Left: Some)).Strict()));

    internal static IO<Either<Error, T>> Capture<T>(IO<T> work) => Capture(work, identity);

    private static IO<Either<TFailure, T>> Capture<T, TFailure>(IO<T> work, Func<Error, TFailure> describe)
        => work.Map(static value => Right<TFailure, T>(value)) | @catch(static error => !(error.Is(Errors.Cancelled) || error.IsCancellation || StorageReason.Fenced.IsCauseOf(error)
            || error.Only(RhinoReason.Exited) || error.HasException<ObjectDisposedException>() || error.HasException<OutOfMemoryException>()),
            error => IO.pure(Left<TFailure, T>(describe(error))));

    private static IO<RenderTake> Taken(
        RhinoDoc doc, int side, QueuedRender entry, EffectChain stack, Option<Func<QueuedRender, Fin<FileOutput>>> naming,
        Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> parts, Func<KeptGeneration, IO<Unit>>? recorded)
        => from scope in IO.lift(naming.Traverse(name => name(entry)).As())
           from frames in IO.lift(Fault.Unless(entry.Frames > 0, RhinoReason.OutOfRange, entry.Frames))
           from job in entry.JobFor(doc)
           select new RenderTake(entry.Id, job with { Closes = job.Start is not RenderStart.Region { Output: RegionOutput.Viewport } }, scope,
               frame => KeptFrames.Capture(frame, entry.Id, side, stack).Bind(kept => recorded is null ? unitIO : recorded(kept))
               >> (scope.IsSome
                   ? IO.lift(parts.Traverse(part => part.Target.Staged(FramePrint.Of(frame), stack, part.Parts, entry.PrintDensity)).As())
                   : IO.pure(Seq<StagedFile>())));

    // --- [STORAGE]

    internal IO<(long Kept, long Delivery, Seq<RenderFinding> Refusals)> RequiredStorage(QueueJob job, QueueSettings settings)
        => from bound in IO.lift(PixelExtent.Validated(settings.KeptSide, settings.KeptSide))
           let doc = Checked.Document
           from measured in toSeq(Entries.GroupBy(static row => (row.Entry.View, row.Entry.SourceId, row.Entry.Framing, row.Entry.Size, row.Entry.Region, row.Entry.Overscan)))
               .MapM(views => Capture(views.First().Take.Job.Extent(doc).Bind(size => IO.lift(PixelExtent.Validated(size.Width, size.Height))))
                   .Map(extent => (Extent: extent, Rows: toSeq(views).Strict())))
           let sizes = measured.Choose(set => set.Extent.ToOption().Map(extent => (Extent: extent, set.Rows))).Strict()
           let refused = measured.Bind(set => set.Extent.Match(Right: static _ => Seq<RenderFinding>(),
               Left: error => set.Rows.Map(row => QueueChecks.Refusal(doc, row.Entry, row.Index, error))))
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
}
