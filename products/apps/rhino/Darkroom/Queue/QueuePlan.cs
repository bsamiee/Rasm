using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Formats;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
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
    internal sealed record Here : QueueTarget;
    internal sealed record JobFile(OutputFolder Folder) : QueueTarget;

    internal sealed record OtherRhino : QueueTarget {
        public bool Quits { get; init; }
    }

    private static readonly NamePart s_jobs = NamePart.Create("jobs");

    internal (string Command, string Label) Choice => this switch {
        Here => (nameof(Here), "Queue.Place.Here"),
        OtherRhino { Quits: true } => ("OtherRhinoQuitThis", "Queue.Place.OtherQuit"),
        OtherRhino => (nameof(OtherRhino), "Queue.Place.Other"),
        JobFile => ("OtherFolder", "Queue.Place.JobFile"),
    };

    public static Seq<QueueTarget> All(OutputCapture output) {
        Fin<OutputFolder> jobs = output.Folder switch {
            OutputFolder.Absolute { Folder: var held } => held.Subfolder([s_jobs]).Map<OutputFolder>(static folder => new OutputFolder.Absolute(folder)),
            OutputFolder.BesideDocument { Segments: var segments } => new OutputFolder.BesideDocument(segments.Add(s_jobs)),
        };
        return [new Here(), new OtherRhino(), new OtherRhino { Quits = true }, .. jobs.Map<QueueTarget>(static folder => new JobFile(folder)).ToSeq()];
    }
}

internal sealed class QueuePlan(RhinoDoc document, Seq<QueuePlan.PlannedView> entries, Seq<FileOutput> outputs, Seq<RenderFinding> refusals) {
    internal sealed record Retention(Guid Work, DocumentStamp Stamp, Func<KeptGeneration, IO<Unit>> Record, Func<SequenceNumber, Error, IO<Unit>> Omit) {
        public Fin<Guid> Attempt(Guid entry, EncodedBytes grade, CameraView camera)
            => ViewWork.Cameras.Encode(camera).Map(encoded => ContentKeys.Of(nameof(Retention),
                hash => hash.Id(Work).Id(entry).Bytes(grade.Bytes.Span).Bytes(encoded.Bytes.Span)).Id);
    }

    internal sealed record PlannedView(int Index, QueuedRender Entry, EffectChain Grade, EncodedBytes FrozenGrade, JobPlan Job, Seq<string> Caption);

    public Seq<PlannedView> Entries { get; } = entries;
    public Seq<RenderFinding> Refusals { get; } = refusals;
    public RenderPlan Checked { get; } = new(document, entries.Map(static row => row.Job.Job).Strict(), outputs) { Unattended = true };

    // --- [PLANNING]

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
               Recover(from resolved in IO.lift(key.Frozen.Match(Some: ViewWork.Effects.Decode, None: () => current.Looks.Resolve(key.Look, grade.Stack, key.Grade)))
                       from ready in LookLibrary.Ready(doc, resolved)
                       from frozen in IO.lift(key.Frozen.Match(Some: Fin.Succ, None: () => ViewWork.Effects.Encode(resolved)))
                       select Fin.Succ((Grade: resolved, Frozen: frozen)), static error => error)
                   .Map(result => (key, result)))
           let graded = toHashMap(grades)
           from planned in Reviewed(doc, views.Map(row => (row.Entry, row.Index,
               from resolved in IO.lift(graded[row.Look])
               from placed in IO.lift(naming.Traverse(name => name(row.Entry)).As())
               let caption = row.Entry.Caption(current.Looks, grade.ActiveLook, grade.Stack)
               from job in Opened(doc, settings.PreviewSide, row.Entry, resolved.Grade, resolved.Frozen, set.Output, placed, caption, retention)
               select new PlannedView(row.Index, row.Entry, resolved.Grade, resolved.Frozen, job, caption))))
           select new QueuePlan(doc, planned.Ready, Conversions.Present(set.Output.Delivers, set.Output.Output).ToSeq(), planned.Refused);

    private static IO<(Seq<T> Ready, Seq<RenderFinding> Refused)> Reviewed<T>(RhinoDoc doc, Seq<(QueuedRender Entry, int Index, IO<T> Work)> rows)
        => rows.MapM(row => Recover(row.Work.Map(static value => Right<RenderFinding, T>(value)), error => QueueChecks.Refusal(doc, row.Entry, row.Index, error)))
            .Map(static planned => (planned.Choose(static row => row.ToOption()).Strict(), planned.Choose(static row => row.Swap().ToOption()).Strict()));

    private static IO<JobPlan> Opened(RhinoDoc doc, int side, QueuedRender entry, EffectChain stack, EncodedBytes frozen, OutputCapture output, Option<FileOutput> placed,
        Seq<string> caption, Retention? retention)
        => from frames in IO.lift(Fault.Unless(entry.Frames > 0, RhinoReason.OutOfRange, entry.Frames))
           from job in entry.JobFor(doc)
           from moments in entry.Moments(doc, job.Camera)
           from opening in retention is null ? IO.pure(Option<CameraView>.None) : Opening(doc, entry, job)
           let attempt = fun((JobFrame moment) => IO.lift((from held in Optional(retention) from camera in moment.Camera || opening select held.Attempt(entry.Id, frozen, camera)).Traverse(static tried => tried).As()))
           let found = fun((JobFrame moment) => attempt(moment).Bind(tried => (from held in Optional(retention) from id in tried select KeptFrames.Recover(entry.Id, moment.Position, held.Stamp, id))
               .IfNone(static () => IO.pure(Option<KeptGeneration>.None))))
           from sequence in atomIO(Option<FrameSequence>.None)
           let loaded = fun((FrameSequence next) => sequence.SwapIO(_ => Some(next)))
           let record = fun((KeptGeneration kept, bool matched) => (retention?.Record(kept) ?? unitIO) >> sequence.ValueIO.Bind(known =>
               known.Filter(_ => matched).Traverse(current => KeptFrames.Shot(current, [kept]).Bind(loaded)).As().Map(unit)))
           let shot = fun((KeptGeneration kept) => entry.Series.Filter(_ => retention is not null).Match(
               Some: series => sequence.ValueIO.Bind(known => known.IsSome ? IO.pure(known)
                   : moments.MapM(Environment.ProcessorCount, found).Bind(rendered => KeptFrames.Shot(series, rendered.Somes())).Bind(loaded)),
               None: () => KeptFrames.Shot(doc, kept)))
           let files = fun((RenderedView print, KeptGeneration kept) => placed.IsSome ? IO.lift(output.Files(print with { Shot = shot(kept), Noted = Optional(retention).Map<Func<Error, IO<Unit>>>(held => error => held.Omit(kept.Moment, error)) }, stack, entry.Print, caption, kept.Moment)) : IO.pure(Seq<StagedFile>()))
           select new JobPlan(job with { Closes = job.Region.IsNone || job.Output is not RegionOutput.Viewport }, placed, (moment, view) =>
               from tried in attempt(moment)
               from kept in KeptFrames.Capture(view, entry.Id, moment.Position, side, stack, Optional(retention).Map(static held => held.Stamp), tried)
               from recorded in record(kept, tried.IsSome)
               from made in files(view, kept)
               select made) {
               Frames = moments,
               RecoverFiles = retention is null ? null : moment => found(moment).Bind(held => held.Traverse(kept =>
                   record(kept, true) >> KeptFrames.Reading(doc, kept, print => files(print, kept))).As()),
           };

    internal QueuePlan Without(HashSet<int> excluded)
        => excluded.IsEmpty ? this : new(Checked.Document, Entries.Filter(row => !excluded.Contains(row.Index)).Strict(), Checked.Outputs, Refusals);

    internal IO<Seq<(ViewWork Work, double Weight, Option<string> Key)>> Works(Guid run, ViewSet set, HashSet<int> refused, DocumentStamp stamp) {
        HashMap<int, PlannedView> views = toHashMap(Entries.Map(static row => (row.Index, row)));
        (Seq<int> blocked, Seq<int> ready) = toSeq(Enumerable.Range(0, set.Entries.Count)).Partition(refused.Contains);
        return (ready + blocked).MapM(index => {
            Option<PlannedView> planned = views.Find(index);
            ViewWork work = new(run, set.Entries[index], planned.Map(static held => held.FrozenGrade), set.Output) { Document = set.Document, Date = set.Date };
            return planned.Match(
                Some: held => from weight in Recover(Extent(held).Map(static size => (double)size.Width * size.Height), static _ => 1d)
                              from camera in Opening(Checked.Document, held.Entry, held.Job.Job)
                              from key in IO.lift(camera.Traverse(view => work.Key(stamp, view, held.Job.Output, held.Caption)).As())
                              select (work, weight, key),
                None: () => IO.pure((work, 1d, Option<string>.None)));
        });
    }

    internal static IO<T> Recover<T>(IO<T> work, Func<Error, T> fallback)
        => work | @catch(static error => RhinoResults.NotCancelled(error) && !(StorageReason.Fenced.IsCauseOf(error)
            || error.Only(RhinoReason.Exited) || error.HasException<ObjectDisposedException>() || error.HasException<OutOfMemoryException>()),
            error => IO.pure(fallback(error)));

    // --- [SIZES]

    private static IO<Option<CameraView>> Opening(RhinoDoc doc, QueuedRender entry, RenderJob job)
        => job.Camera.IsSome ? IO.pure(job.Camera) : Recover(entry.Camera(doc).Map(Some), static _ => Option<CameraView>.None);

    internal IO<System.Drawing.Size> Extent(PlannedView row) => row.Job.Job.At(row.Job.Planned[0]).Extent(Checked.Document);

    internal IO<(long Kept, long Delivery, Seq<RenderFinding> Refusals)> RequiredStorage(ViewSet set, QueueSettings settings)
        => from bound in IO.lift(PixelExtent.Validated(settings.PreviewSide, settings.PreviewSide))
           let doc = Checked.Document
           let output = set.Output
           let exports = output.Delivers ? output.Beside : []
           from measured in Reviewed(doc, Entries.Map(row => {
               HashSet<SequenceNumber> saved = set.Saved.Find(row.Entry.Id).IfNone([]);
               Seq<JobFrame> pending = row.Job.Planned.Filter(moment => !saved.Contains(moment.Position));
               return (row.Entry, row.Index, toSeq(pending.GroupBy(moment => row.Job.Job.Overscan > 0d ? moment.Camera : Option<CameraView>.None)).MapM(moments =>
                   from size in row.Job.Job.At(moments.First()).Extent(doc)
                   from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                   from opening in output.Delivers && output.ExportStMap && moments.Any(static moment => moment.Camera.IsNone)
                       ? Opening(doc, row.Entry, row.Job.Job) : IO.pure(Option<CameraView>.None)
                   let proxy = extent.Fitted(bound)
                   let count = moments.Count()
                   let images = !output.Delivers ? (Int128)0 : output.Targets.Fold((Int128)0,
                       (sum, target) => sum + target.EstimatedBytes(extent, row.Grade, Some(GradedFrame.CaptureChannels)))
                   let extras = exports.Fold((Int128)0, (sum, export) => sum + (Int128)export.EstimatedBytes(size)
                       * moments.Count(moment => export.Fits(moment.Camera || opening, row.Grade, moment.Position)))
                   select (Kept: ((Int128)Pixels(extent) + (proxy == extent ? 0L : Pixels(proxy))) * count * GradedFrame.BytesPerPixel, Delivery: images * count + extras)));
           }))
           let sizes = measured.Ready.Flatten()
           let delivery = sizes.Fold((Int128)(output.Delivers && output.ExportLut && !Entries.IsEmpty ? OutputExport.Lut.Default.EstimatedTableBytes : 0L), static (sum, size) => sum + size.Delivery)
           let kept = sizes.Fold((Int128)0, static (sum, size) => sum + size.Kept)
           select (Kept: long.CreateSaturating(kept), Delivery: long.CreateSaturating(delivery), Refusals: measured.Refused);

    private static long Pixels(PixelExtent extent) => (long)extent.Width * extent.Height;
}
