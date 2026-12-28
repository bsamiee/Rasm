using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Formats;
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
using Rasm.RhinoCommon.Render.Queues;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue.Planning;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record QueueTarget {
    private static readonly NamePart s_jobs = NamePart.Create("jobs");

    internal sealed record Here : QueueTarget;

    internal sealed record JobFile(OutputFolder Folder) : QueueTarget;

    internal sealed record OtherRhino : QueueTarget {
        public bool Quits { get; init; }
    }

    private static Fin<OutputFolder> Jobs(OutputFolder folder)
        => folder switch {
            OutputFolder.Absolute { Folder: var held } => FolderPath.From(Path.Join(held.To(), s_jobs.To())).Map<OutputFolder>(static jobs => new OutputFolder.Absolute(jobs)),
            OutputFolder.BesideDocument { Segments: var segments } => new OutputFolder.BesideDocument(segments.Add(s_jobs)),
        };

    public static Seq<QueueTarget> All(OutputCapture output)
        => [new Here(), new OtherRhino(), new OtherRhino { Quits = true }, .. Jobs(output.Folder).Map<QueueTarget>(static folder => new JobFile(folder)).ToSeq()];
}

internal sealed class QueuePlan(RhinoDoc document, Seq<QueuePlan.PlannedView> entries, Seq<FileOutput> outputs,
    Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> formats, Seq<RenderFinding> refusals) {
    internal sealed record Retention(Guid Work, DocumentStamp Stamp, Func<KeptGeneration, IO<Unit>> Record) {
        private static readonly StoreCodec<CameraView> s_camera = DictionaryCodec.Info<CameraView>();

        public Fin<Guid> Attempt(Guid entry, EncodedBytes grade, CameraView camera)
            => s_camera.Encode(camera).Map(encoded => ContentKeys.Of(nameof(Retention), hash => {
                ContentKeys.Id(hash, Work);
                ContentKeys.Id(hash, entry);
                ContentKeys.Bytes(hash, grade.Bytes.Span);
                return ContentKeys.Bytes(hash, encoded.Bytes.Span);
            }).Id);
    }

    internal sealed record PlannedView(int Index, QueuedRender Entry, EffectChain Grade, EncodedBytes FrozenGrade, JobPlan Job) {
        internal ViewWork Work(Guid run, ViewSet set) => new(run, Entry, FrozenGrade, set.Output) { Document = set.Document, Date = set.Date, Delivers = set.Delivers };
    }

    public Seq<PlannedView> Entries { get; } = entries;
    public Seq<RenderFinding> Refusals { get; } = refusals;
    public Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)> Formats { get; } = formats;
    public RenderPlan Checked { get; } = new(document, entries.Map(static row => row.Job.Job).Strict(), outputs);

    // --- [PLANNING]

    internal Seq<OutputName> NamesFor(FileOutput output, Seq<Option<SequenceNumber>> positions)
        => Formats.Bind(format => positions.Map(position => new OutputName(output.Scope, output.Version, format.Parts, position, format.Extension)));

    internal QueuePlan Without(HashSet<int> excluded)
        => excluded.IsEmpty ? this : new(Checked.Document, Entries.Filter(row => !excluded.Contains(row.Index)).Strict(),
            Checked.Outputs, Formats, Refusals);

    public static IO<QueuePlan> Inspect(RhinoDoc doc, ViewSet set, QueueSettings settings, Retention? retention = null)
        => from open in IO.lift(() => Fault.Unless(!doc.IsClosing, RhinoReason.Exited, doc.RuntimeSerialNumber)).OnMainThread
           from current in LookLibrary.ReadWithGrade(doc)
           let grade = current.Grade
           from parts in set.Delivers ? IO.lift(set.Output.Parts)
               : IO.pure(Seq<(OutputTarget Target, FileExtension Extension, Seq<NamePart> Parts)>())
           from targeted in IO.lift(Fault.Unless(!set.Delivers || !set.Output.Targets.IsEmpty || set.HasSidecars,
               FinishingReason.Unplanned, nameof(OutputCapture.Targets)))
           from naming in parts.IsEmpty ? IO.pure(Option<Func<QueuedRender, Fin<FileOutput>>>.None) :
               set.Output.Scoped(doc, current.Looks, grade.ActiveLook, grade.Stack, set.Date, set.Document).Map(static names => Some(names.Name))
           let views = set.Entries.Map((entry, index) => (Entry: entry, Index: index, Look: (entry.Look, Frozen: set.Grades.Find(entry.Id)))).Strict()
           from grades in views.Map(static row => row.Look).Distinct().MapM(key =>
               Recover(from resolved in IO.lift(key.Frozen.Match(Some: ViewWork.Decoded, None: () => current.Looks.Resolve(key.Look, grade.Stack)))
                       from ready in LookLibrary.Ready(doc, resolved)
                       from frozen in IO.lift(key.Frozen.Match(Some: Fin.Succ, None: () => ViewWork.Encoded(resolved)))
                       select Fin.Succ((Grade: resolved, Frozen: frozen)), static error => error)
                   .Map(result => (key, result)))
           let graded = toHashMap(grades)
           from planned in Reviewed(doc, views.Map(row => (row.Entry, row.Index,
               from resolved in IO.lift(graded[row.Look])
               from job in Opened(doc, settings.PreviewSide, row.Entry, resolved.Grade, resolved.Frozen, naming, parts, retention)
               from moments in row.Entry.Moments(doc, job.Job.Camera)
               select new PlannedView(row.Index, row.Entry, resolved.Grade, resolved.Frozen, job with { Frames = moments }))))
           select new QueuePlan(doc, planned.Ready, Conversions.Present(set.Delivers, set.Output.Output).ToSeq(), parts, planned.Refused);

    private static IO<(Seq<PlannedView> Ready, Seq<RenderFinding> Refused)> Reviewed(RhinoDoc doc, Seq<(QueuedRender Entry, int Index, IO<PlannedView> Work)> rows)
        => rows.MapM(row => Capture(row.Work, error => QueueChecks.Refusal(doc, row.Entry, row.Index, error)))
            .Map(planned => (planned.Choose(static row => row.ToOption()).Strict(),
                planned.Choose(static row => row.Match(Left: Some, Right: static _ => Option<RenderFinding>.None)).Strict()));

    internal static IO<Either<TFailure, T>> Capture<T, TFailure>(IO<T> work, Func<Error, TFailure> describe)
        => Recover(work.Map(static value => Right<TFailure, T>(value)), error => describe(error));

    internal static IO<T> Recover<T>(IO<T> work, Func<Error, T> fallback)
        => work | @catch(static error => !(error.Is(Errors.Cancelled) || error.IsCancellation || StorageReason.Fenced.IsCauseOf(error)
            || error.Only(RhinoReason.Exited) || error.HasException<ObjectDisposedException>() || error.HasException<OutOfMemoryException>()),
            error => IO.pure(fallback(error)));

    private static IO<JobPlan> Opened(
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
                   new StagedFile(part.Parts, part.Extension, path => KeptFrames.Reading(doc, generation, KeptSize.Print, print =>
                       IO.lift(part.Target.Staged(print, stack, part.Parts, entry.Print)).Bind(staged => staged.Write(path))))).Strict())).As()
               select recovered;

        return from scope in IO.lift(naming.Traverse(name => name(entry)).As())
               from frames in IO.lift(Fault.Unless(entry.Frames > 0, RhinoReason.OutOfRange, entry.Frames))
               from job in entry.JobFor(doc)
               from opening in retention is null ? IO.pure(Option<CameraView>.None) : job.Camera.Match(
                   Some: camera => IO.pure(Some(camera)),
                   None: () => Recover(entry.Camera(doc).Map(Some), static _ => Option<CameraView>.None))
               select new JobPlan(job with { Closes = job.Start is not RenderStart.Region { Output: RegionOutput.Viewport } }, scope,
                   (moment, view) => (from attempt in retention is not null ? Attempt(retention, moment, opening) : IO.pure(Option<Guid>.None)
                                      from kept in KeptFrames.Capture(view, entry.Id, moment.Number.IfNone(SequenceNumber.MinValue), side, stack, stamp, attempt)
                                      from recorded in Record(kept)
                                      from files in scope.IsSome ? Files(view with { Shot = KeptFrames.Shot(doc, kept) }) : IO.pure(Seq<StagedFile>())
                                      select files)) {
                   RecoverFiles = retention is not null ? moment => RecoveredFiles(retention, moment, opening) : null,
               };
    }

    // --- [SIZES]

    internal IO<System.Drawing.Size> Extent(PlannedView row) => row.Job.Job.At(row.Job.Frames.Head.IfNone(static () => new JobFrame(None, None))).Extent(Checked.Document);

    internal IO<(long Kept, long Delivery, Seq<RenderFinding> Refusals)> RequiredStorage(ViewSet set, QueueSettings settings)
        => from bound in IO.lift(PixelExtent.Validated(settings.PreviewSide, settings.PreviewSide))
           let doc = Checked.Document
           from measured in Entries.MapM(row => {
               HashSet<SequenceNumber> kept = set.Saved.Find(row.Entry.Id).IfNone([]);
               Seq<JobFrame> remaining = row.Job.Frames.IsEmpty ? [new JobFrame(None, None)] : row.Job.Frames;
               System.Collections.Generic.IEnumerable<IGrouping<Option<CameraView>, JobFrame>> groups = remaining.Where(moment => !kept.Contains(moment.Number.IfNone(SequenceNumber.MinValue)))
                   .GroupBy(moment => row.Job.Job.Overscan > 0d ? moment.Camera : Option<CameraView>.None);
               return Capture(toSeq(groups).MapM(moments => row.Job.Job.At(moments.First()).Extent(doc)
                   .Bind(size => IO.lift(PixelExtent.Validated(size.Width, size.Height))).Map(extent => (Extent: extent, Count: moments.Count()))),
                   error => QueueChecks.Refusal(doc, row.Entry, row.Index, error)).Map(result => (Row: row, Result: result));
           })
           let refused = measured.Choose(held => held.Result.Match(Left: Some, Right: static _ => Option<RenderFinding>.None))
           let sizes = measured.Bind(held => held.Result.ToOption().IfNone([]).Map(row => (row.Extent, row.Count, held.Row.Grade)))
           let delivery = !set.Delivers ? (Int128)0 : sizes.Fold((Int128)0, (bytes, view) => bytes + (Int128)view.Count * set.Output.Targets.Fold((Int128)0,
                   (sum, target) => sum + target.EstimatedBytes(view.Extent, view.Grade, Some(GradedFrame.CaptureChannels))))
           let kept = sizes.Fold((Int128)0, (bytes, view) => {
               PixelExtent proxy = view.Extent.Fitted(bound);
               return bytes + ((Int128)Pixels(view.Extent) + (proxy == view.Extent ? 0L : Pixels(proxy))) * view.Count * GradedFrame.BytesPerPixel;
           })
           select (Kept: long.CreateSaturating(kept), Delivery: long.CreateSaturating(delivery), Refusals: refused);

    private static long Pixels(PixelExtent extent) => (long)extent.Width * extent.Height;
}
