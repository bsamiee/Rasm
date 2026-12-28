using System.ComponentModel;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Formats;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Queue;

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

internal sealed class QueuePlan(RhinoDoc document, Seq<QueuePlan.PlannedView> entries, Seq<FileOutput> outputs, Seq<RenderFinding> refusals) {
    internal sealed record Retention(Guid Work, DocumentStamp Stamp, Func<KeptGeneration, IO<Unit>> Record, Func<SequenceNumber, Error, IO<Unit>> Omit) {
        private static readonly StoreCodec<CameraView> s_camera = RhinoJson.Info<CameraView>();

        public Fin<Guid> Attempt(Guid entry, EncodedBytes grade, CameraView camera)
            => s_camera.Encode(camera).Map(encoded => ContentKeys.Of(nameof(Retention), hash => {
                ContentKeys.Id(hash, Work);
                ContentKeys.Id(hash, entry);
                ContentKeys.Bytes(hash, grade.Bytes.Span);
                return ContentKeys.Bytes(hash, encoded.Bytes.Span);
            }).Id);
    }

    internal sealed record PlannedView(int Index, QueuedRender Entry, EffectChain Grade, EncodedBytes FrozenGrade, JobPlan Job);

    public Seq<PlannedView> Entries { get; } = entries;
    public Seq<RenderFinding> Refusals { get; } = refusals;
    public RenderPlan Checked { get; } = new(document, entries.Map(static row => row.Job.Job).Strict(), outputs) { Unattended = true };

    // --- [PLANNING]

    internal QueuePlan Without(HashSet<int> excluded)
        => excluded.IsEmpty ? this : new(Checked.Document, Entries.Filter(row => !excluded.Contains(row.Index)).Strict(), Checked.Outputs, Refusals);

    [Description("Work for every view of the set. Those refused now come behind the others, render if what they lack is back by then, and else fail with the reason")]
    internal IO<Seq<(ViewWork Work, double Weight)>> Works(Guid run, ViewSet set, HashSet<int> refused)
        => toSeq(set.Entries.Map(static (entry, index) => (Entry: entry, Index: index)).OrderBy(row => refused.Contains(row.Index))).MapM(row => {
            Option<PlannedView> planned = Entries.Find(held => held.Index == row.Index);
            ViewWork work = new(run, row.Entry, planned.Map(static held => held.FrozenGrade), set.Output) { Document = set.Document, Date = set.Date };
            return planned.Match(Some: held => Recover(Extent(held).Map(static size => (double)size.Width * size.Height), static _ => 1d), None: static () => IO.pure(1d))
                .Map(weight => (work, weight));
        });

    public static IO<QueuePlan> Inspect(RhinoDoc doc, ViewSet set, QueueSettings settings, Retention? retention = null)
        => from open in IO.lift(() => Fault.Unless(!doc.IsClosing, RhinoReason.Exited, doc.RuntimeSerialNumber)).OnMainThread
           from current in LookLibrary.ReadWithGrade(doc)
           let grade = current.Grade
           let framed = !set.Output.Targets.IsEmpty || !set.Output.Beside.IsEmpty
           from targeted in IO.lift(Fault.Unless(!set.Output.Delivers || framed || set.Output.ExportLut, FinishingReason.Unplanned, nameof(OutputCapture.Targets)))
           from naming in !set.Output.Delivers || !framed ? IO.pure(Option<Func<QueuedRender, Fin<FileOutput>>>.None) :
               set.Output.Scoped(doc, current.Looks, grade.ActiveLook, grade.Stack, set.Date, set.Document).Map(static names => Some(names.Name))
           let views = set.Entries.Map((entry, index) => (Entry: entry, Index: index, Look: (entry.Look, entry.Grade, Frozen: set.Grades.Find(entry.Id)))).Strict()
           from grades in views.Map(static row => row.Look).Distinct().MapM(key =>
               Recover(from resolved in IO.lift(key.Frozen.Match(Some: ViewWork.Decoded, None: () => current.Looks.Resolve(key.Look, grade.Stack, key.Grade)))
                       from ready in LookLibrary.Ready(doc, resolved)
                       from frozen in IO.lift(key.Frozen.Match(Some: Fin.Succ, None: () => ViewWork.Encoded(resolved)))
                       select Fin.Succ((Grade: resolved, Frozen: frozen)), static error => error)
                   .Map(result => (key, result)))
           let graded = toHashMap(grades)
           from planned in Reviewed(doc, views.Map(row => (row.Entry, row.Index,
               from resolved in IO.lift(graded[row.Look])
               from placed in IO.lift(naming.Traverse(name => name(row.Entry)).As())
               from job in Opened(doc, settings.PreviewSide, row.Entry, resolved.Grade, resolved.Frozen, set.Output, placed, row.Entry.Caption(current.Looks, grade.ActiveLook, grade.Stack), retention)
               select new PlannedView(row.Index, row.Entry, resolved.Grade, resolved.Frozen, job))))
           select new QueuePlan(doc, planned.Ready, Conversions.Present(set.Output.Delivers, set.Output.Output).ToSeq(), planned.Refused);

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

    private static IO<JobPlan> Opened(RhinoDoc doc, int side, QueuedRender entry, EffectChain stack, EncodedBytes frozen, OutputCapture output, Option<FileOutput> placed,
        Seq<string> caption, Retention? retention)
        => from frames in IO.lift(Fault.Unless(entry.Frames > 0, RhinoReason.OutOfRange, entry.Frames))
           from job in entry.JobFor(doc)
           from moments in entry.Moments(doc, job.Camera)
           from opening in retention is null ? IO.pure(Option<CameraView>.None) : job.Camera.Match(
               Some: camera => IO.pure(Some(camera)),
               None: () => Recover(entry.Camera(doc).Map(Some), static _ => Option<CameraView>.None))
           let attempt = fun((JobFrame moment) => IO.lift((from held in Optional(retention) from camera in moment.Camera || opening select held.Attempt(entry.Id, frozen, camera)).Traverse(static tried => tried).As()))
           let record = fun((KeptGeneration kept) => retention?.Record(kept) ?? unitIO)
           let found = fun((JobFrame moment) => attempt(moment).Bind(tried => (from held in Optional(retention) from id in tried select KeptFrames.Recover(entry.Id, moment.Position, held.Stamp, id))
               .IfNone(static () => IO.pure(Option<KeptGeneration>.None))))
           let shot = fun((KeptGeneration kept) => entry.Series.Filter(_ => retention is not null).Match(
               Some: series => moments.MapM(Environment.ProcessorCount, found).Bind(rendered => KeptFrames.Shot(series, rendered.Somes())).Map(Some),
               None: () => KeptFrames.Shot(doc, kept)))
           let files = fun((RenderedView print, KeptGeneration kept) => placed.IsSome ? IO.lift(output.Files(print with { Shot = shot(kept), Noted = Optional(retention).Map<Func<Error, IO<Unit>>>(held => error => held.Omit(kept.Moment, error)) }, stack, entry.Print, caption, kept.Moment)) : IO.pure(Seq<StagedFile>()))
           select new JobPlan(job with { Closes = job.Region.IsNone || job.Output is not RegionOutput.Viewport }, placed, (moment, view) =>
               from tried in attempt(moment)
               from kept in KeptFrames.Capture(view, entry.Id, moment.Position, side, stack, Optional(retention).Map(static held => held.Stamp), tried)
               from recorded in record(kept)
               from made in files(view, kept)
               select made) {
               Frames = moments,
               RecoverFiles = retention is null ? null : moment => found(moment).Bind(held => held.Traverse(kept =>
                   record(kept) >> KeptFrames.Reading(doc, kept, KeptSize.Print, print => files(print, kept))).As()),
           };

    // --- [SIZES]

    internal IO<System.Drawing.Size> Extent(PlannedView row) => row.Job.Job.At(row.Job.Planned[0]).Extent(Checked.Document);

    internal IO<(long Kept, long Delivery, Seq<RenderFinding> Refusals)> RequiredStorage(ViewSet set, QueueSettings settings)
        => from bound in IO.lift(PixelExtent.Validated(settings.PreviewSide, settings.PreviewSide))
           let doc = Checked.Document
           from measured in Entries.MapM(row => {
               HashSet<SequenceNumber> kept = set.Saved.Find(row.Entry.Id).IfNone([]);
               return Capture(toSeq(row.Job.Planned.Filter(moment => !kept.Contains(moment.Position))
                   .GroupBy(moment => row.Job.Job.Overscan > 0d ? moment.Camera : Option<CameraView>.None)).MapM(moments => row.Job.Job.At(moments.First()).Extent(doc)
                   .Bind(size => IO.lift(PixelExtent.Validated(size.Width, size.Height))).Map(extent => (Extent: extent, Count: moments.Count()))),
                   error => QueueChecks.Refusal(doc, row.Entry, row.Index, error)).Map(result => (Row: row, Result: result));
           })
           let refused = measured.Choose(held => held.Result.Match(Left: Some, Right: static _ => Option<RenderFinding>.None))
           let sizes = measured.Bind(held => held.Result.ToOption().IfNone([]).Map(row => (row.Extent, row.Count, held.Row.Grade)))
           let delivery = !set.Output.Delivers ? (Int128)0 : sizes.Fold((Int128)0, (bytes, view) => bytes + (Int128)view.Count * set.Output.Targets.Fold((Int128)0,
                   (sum, target) => sum + target.EstimatedBytes(view.Extent, view.Grade, Some(GradedFrame.CaptureChannels)))
               + set.Output.Proof.Map(paper => new OutputExport.Proof(paper).EstimatedBytes(new System.Drawing.Size(view.Extent.Width, view.Extent.Height))).IfNone(0L))
           let kept = sizes.Fold((Int128)0, (bytes, view) => {
               PixelExtent proxy = view.Extent.Fitted(bound);
               return bytes + ((Int128)Pixels(view.Extent) + (proxy == view.Extent ? 0L : Pixels(proxy))) * view.Count * GradedFrame.BytesPerPixel;
           })
           select (Kept: long.CreateSaturating(kept), Delivery: long.CreateSaturating(delivery), Refusals: refused);

    private static long Pixels(PixelExtent extent) => (long)extent.Width * extent.Height;
}
