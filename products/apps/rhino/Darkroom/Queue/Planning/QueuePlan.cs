using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Formats;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Runs;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue.Planning;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class QueuePlan(RhinoDoc document, Seq<QueuePlan.PlannedTake> entries, Seq<FileOutput> outputs, JobFailure failure,
    Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> formats, Seq<RenderFinding> refusals) {
    internal sealed record Retention(WorkId Work, string Plan, DocumentStamp Stamp, HashMap<Guid, Guid> Recaptures, Func<KeptGeneration, IO<Unit>> Record) {
        private static readonly StoreCodec<CameraView> s_camera = DictionaryCodec.Info<CameraView>();

        public Fin<Guid> Attempt(Guid entry, EncodedBytes grade, CameraView camera)
            => s_camera.Encode(camera).Map(encoded => ContentKeys.Of(nameof(Retention), hash => {
                ContentKeys.Id(hash, Work.To());
                ContentKeys.Text(hash, Plan);
                ContentKeys.Id(hash, entry);
                ContentKeys.Id(hash, Recaptures.Find(entry).IfNone(Guid.Empty));
                ContentKeys.Bytes(hash, grade.Bytes.Span);
                return ContentKeys.Bytes(hash, encoded.Bytes.Span);
            }).Id);
    }

    internal sealed record PlannedTake(int Index, QueuedRender Entry, EffectChain Grade, EncodedBytes FrozenGrade, BatchJob Take);

    public Seq<PlannedTake> Entries { get; } = entries;
    public Seq<RenderFinding> Refusals { get; } = refusals;
    public Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> Formats { get; } = formats;
    public RenderBatch Batch { get; } = new(entries.Map(static row => row.Take).Strict()) { Clock = DarkroomPlugIn.Clock, Failure = failure };
    public RenderPlan Checked { get; } = new(document, entries.Map(static row => row.Take.Job).Strict(), outputs);

    // --- [PLANNING]

    internal RenderBatch Sample(int frames) => Batch with { Jobs = Batch.Jobs.Map(take => take with { Frames = take.Frames.Take(frames) }) };

    internal Seq<OutputName> NamesFor(FileOutput output, Seq<Option<SequenceNumber>> positions)
        => Formats.Bind(format => positions.Map(position => new OutputName(output.Scope, output.Version, format.Parts, position, format.Extension)));

    internal QueuePlan Without(HashSet<int> excluded)
        => excluded.IsEmpty ? this : new(Checked.Document, Entries.Filter(row => !excluded.Contains(row.Index)).Strict(),
            Checked.Outputs, Batch.Failure, Formats, Refusals);

    public static IO<QueuePlan> Inspect(RhinoDoc doc, QueueJob job, QueueSettings settings, Retention? retention = null)
        => from open in IO.lift(() => Fault.Unless(!doc.IsClosing, RhinoReason.Exited, doc.RuntimeSerialNumber)).OnMainThread
           from current in LookLibrary.ReadWithGrade(doc)
           let grade = current.Grade
           from parts in job.DeliverOnComplete ? IO.lift(job.Output.Parts)
               : IO.pure(Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)>())
           from targeted in IO.lift(Fault.Unless(!job.DeliverOnComplete || !job.Output.Targets.IsEmpty || job.Output.ExportLut || job.Output.ExportStMap,
               FinishingReason.Unplanned, nameof(OutputCapture.Targets)))
           from naming in parts.IsEmpty ? IO.pure(Option<Func<QueuedRender, Fin<FileOutput>>>.None) :
               job.Output.Scoped(doc, current.Looks, grade.ActiveLook, grade.Stack, job.Date, job.Origin).Map(static names => Some(names.Name))
           let pending = job.Entries.Map((entry, index) => (Entry: entry, Index: index, Look: (entry.Look, Frozen: job.Grades.Find(entry.Id))))
               .Filter(row => job.Pending(row.Index)).Strict()
           from grades in pending.Map(static row => row.Look).Distinct().MapM(key =>
               Recover(from resolved in IO.lift(key.Frozen.Match(Some: QueueJob.Decoded, None: () => current.Looks.Resolve(key.Look, grade.Stack)))
                       from ready in LookLibrary.Ready(doc, resolved)
                       from frozen in IO.lift(key.Frozen.Match(Some: Fin.Succ, None: () => QueueJob.Encoded(resolved)))
                       select Fin.Succ((Grade: resolved, Frozen: frozen)), static error => error)
                   .Map(result => (key, result)))
           let graded = toHashMap(grades)
           from planned in Reviewed(doc, pending.Map(row => (row.Entry, row.Index,
               from resolved in IO.lift(graded[row.Look])
               from take in Taken(doc, settings.KeptSide, row.Entry, resolved.Grade, resolved.Frozen, naming, parts, retention)
               from moments in row.Entry.Moments(doc, take.Job.Camera)
               select new PlannedTake(row.Index, row.Entry, resolved.Grade, resolved.Frozen, take with { Frames = moments }))))
           select new QueuePlan(doc, planned.Ready, Conversions.Present(job.DeliverOnComplete, job.Output.Output).ToSeq(),
               job.Failure.IfNone(settings.Failure), parts, planned.Refused);

    private static IO<(Seq<PlannedTake> Ready, Seq<RenderFinding> Refused)> Reviewed(RhinoDoc doc, Seq<(QueuedRender Entry, int Index, IO<PlannedTake> Work)> rows)
        => rows.MapM(row => Capture(row.Work, error => QueueChecks.Refusal(doc, row.Entry, row.Index, error)))
            .Map(planned => (planned.Choose(static row => row.ToOption()).Strict(),
                planned.Choose(static row => row.Match(Left: Some, Right: static _ => Option<RenderFinding>.None)).Strict()));

    internal static IO<Either<TFailure, T>> Capture<T, TFailure>(IO<T> work, Func<Error, TFailure> describe)
        => Recover(work.Map(static value => Right<TFailure, T>(value)), error => describe(error));

    internal static IO<T> Recover<T>(IO<T> work, Func<Error, T> fallback)
        => work | @catch(static error => !(error.Is(Errors.Cancelled) || error.IsCancellation || StorageReason.Fenced.IsCauseOf(error)
            || error.Only(RhinoReason.Exited) || error.HasException<ObjectDisposedException>() || error.HasException<OutOfMemoryException>()),
            error => IO.pure(fallback(error)));

    private static IO<BatchJob> Taken(
        RhinoDoc doc, int side, QueuedRender entry, EffectChain stack, EncodedBytes frozen, Option<Func<QueuedRender, Fin<FileOutput>>> naming,
        Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> parts, Retention? retention) {
        Option<DocumentStamp> stamp = Optional(retention).Map(static held => held.Stamp);
        IO<Unit> Record(KeptGeneration kept) => retention?.Record(kept) ?? unitIO;
        IO<Seq<StagedFile>> Files(RenderedView print)
            => IO.lift(parts.Traverse(part => part.Target.Staged(print, stack, part.Parts, entry.Print)).As());
        IO<Option<Guid>> Attempt(Retention held, JobFrame moment, Option<CameraView> opening)
            => IO.lift((moment.Camera || opening).Traverse(camera => held.Attempt(entry.Id, frozen, camera)).As());
        IO<Option<Seq<StagedFile>>> RecoveredFiles(Retention held, JobFrame moment, Option<CameraView> opening)
            => from id in Attempt(held, moment, opening)
               from found in id.Traverse(attempt => KeptFrames.Recover(entry.Id, moment.Number.IfNone(SequenceNumber.MinValue), held.Stamp, attempt)).As()
               from recovered in found.Flatten().Traverse(generation => Record(generation).Map(_ => parts.Map(part =>
                   new StagedFile(part.Parts, part.Extension, path =>
                       (from frame in use(KeptFrames.Find(doc, generation, KeptSize.Print)
                           .Bind(found => IO.lift(found.ToFin(Fault.Of(FinishingReason.Missing, generation)))))
                        from print in IO.lift(frame.Rendered)
                        from staged in IO.lift(part.Target.Staged(print, stack, part.Parts, entry.Print))
                        from written in staged.Write(path)
                        select written).Bracket())).Strict())).As()
               select recovered;

        return from scope in IO.lift(naming.Traverse(name => name(entry)).As())
               from frames in IO.lift(Fault.Unless(entry.Frames > 0, RhinoReason.OutOfRange, entry.Frames))
               from job in entry.JobFor(doc)
               from opening in retention is null ? IO.pure(Option<CameraView>.None) : job.Camera.Match(
                   Some: camera => IO.pure(Some(camera)),
                   None: () => Recover(entry.Camera(doc).Map(Some), static _ => Option<CameraView>.None))
               select new BatchJob(entry.Id, job with { Closes = job.Start is not RenderStart.Region { Output: RegionOutput.Viewport } }, scope,
                   (moment, view) => (from attempt in retention is not null ? Attempt(retention, moment, opening) : IO.pure(Option<Guid>.None)
                                      from kept in KeptFrames.Capture(view, entry.Id, moment.Number.IfNone(SequenceNumber.MinValue), side, stack, stamp, attempt)
                                      from recorded in Record(kept)
                                      from files in scope.IsSome ? Files(view) : IO.pure(Seq<StagedFile>())
                                      select files)) {
                   RecoverFiles = retention is not null ? moment => RecoveredFiles(retention, moment, opening) : null,
               };
    }

    // --- [STORAGE]

    internal IO<(long Kept, long Delivery, Seq<RenderFinding> Refusals)> RequiredStorage(QueueJob job, QueueSettings settings)
        => from bound in IO.lift(PixelExtent.Validated(settings.KeptSide, settings.KeptSide))
           let doc = Checked.Document
           let completed = job.Continuation.Map(static progress => progress.Batch.ByJob).IfNone([])
           from measured in Entries.MapM(row => {
               HashSet<SequenceNumber> kept = completed.Find(row.Entry.Id).Map(static take => toHashSet(take.CompletedPositions)).IfNone([]);
               Seq<JobFrame> remaining = row.Take.Frames.IsEmpty ? [new JobFrame(None, None)] : row.Take.Frames;
               System.Collections.Generic.IEnumerable<IGrouping<Option<CameraView>, JobFrame>> groups = remaining.Where(moment => !kept.Contains(moment.Number.IfNone(SequenceNumber.MinValue)))
                   .GroupBy(moment => row.Take.Job.Overscan > 0d ? moment.Camera : Option<CameraView>.None);
               return Capture(toSeq(groups).MapM(moments => row.Take.Job.At(moments.First()).Extent(doc)
                   .Bind(size => IO.lift(PixelExtent.Validated(size.Width, size.Height))).Map(extent => (Extent: extent, Count: moments.Count()))),
                   error => QueueChecks.Refusal(doc, row.Entry, row.Index, error)).Map(result => (Row: row, Result: result));
           })
           let refused = measured.Choose(held => held.Result.Match(Left: Some, Right: static _ => Option<RenderFinding>.None))
           let sizes = measured.Bind(held => held.Result.ToOption().IfNone([]).Map(row => (row.Extent, row.Count, held.Row.Grade)))
           let delivery = !job.DeliverOnComplete ? (Int128)0 : sizes.Fold((Int128)0, (bytes, set) => bytes + (Int128)set.Count * job.Output.Targets.Fold((Int128)0,
                   (sum, target) => sum + target.EstimatedBytes(set.Extent, set.Grade, Some(GradedFrame.CaptureChannels))))
           let kept = sizes.Fold((Int128)0, (bytes, set) => {
               PixelExtent proxy = set.Extent.Fitted(bound);
               return bytes + ((Int128)Pixels(set.Extent) + (proxy == set.Extent ? 0L : Pixels(proxy))) * set.Count * GradedFrame.BytesPerPixel;
           })
           select (Kept: long.CreateSaturating(kept), Delivery: long.CreateSaturating(delivery), Refusals: refused);

    private static long Pixels(PixelExtent extent) => (long)extent.Width * extent.Height;
}
