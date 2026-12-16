using System.ComponentModel.DataAnnotations;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Sessions;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RenderMoment(Option<SequenceNumber> Number, Option<NodaTime.Duration> Time) {
    public Seq<Step<RenderSettings>> Settings { get; init; }

    public Option<CameraView> Camera { get; init; }

    internal SequenceNumber Position => Number.IfNone(SequenceNumber.MinValue);

    // --- [SUN]

    public static Fin<Seq<RenderMoment>> Of(SunWindow window, double frameRate = 24d, Seq<Step<Sun>> site = default)
        => Fault.Unless(frameRate is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, frameRate)
            .Bind(_ => window.Frames
                .Map((local, index) => (Local: local, Index: index))
                .Traverse(frame => Numbered(frame.Index, frameRate)
                    .Map(moment => moment with { Settings = [RenderSettingsSource.Part(static settings => settings.Sun, [.. site, SunSite.At(frame.Local)])] }))
                .As());

    // --- [ANIMATION]

    public static IO<Seq<RenderMoment>> Of(RhinoDoc doc, AnimationSequence sequence, double frameRate = 24d)
        => sequence.Kind switch {
            AnimationKind.Sun { Place: var place, North: var north, Window: var window } => IO.lift(Of(window, frameRate, [SunSite.Located(place, north)])),
            AnimationKind.Turntable { Camera: var cameras, Target: var targets } => Posed(doc, sequence, frameRate, IO.pure(cameras.Zip(targets))),
            AnimationKind.CameraAndTarget { Camera: var camera, Target: var target } => Posed(doc, sequence, frameRate,
                from located in Divided(doc, camera, sequence.Frames)
                from aimed in Divided(doc, target, sequence.Frames)
                select located.Zip(aimed)),
            AnimationKind.Flythrough { Path: var path } => Posed(doc, sequence, frameRate, Divided(doc, path, sequence.Frames + 1).Map(static points => points.Zip(points.Tail))),
        };

    private static IO<Seq<RenderMoment>> Posed(RhinoDoc doc, AnimationSequence sequence, double frameRate, IO<Seq<(Point3d First, Point3d Second)>> pairs)
        => from rate in IO.lift(Fault.Unless(frameRate is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, frameRate))
           from lens in new CameraSource.Port(new ViewportTarget.Named(sequence.ViewportName)).Read(doc)
           from rows in pairs
           from moments in IO.lift(rows
               .Map((pair, index) => (Pair: pair, Index: index))
               .Traverse(row => Aimed(lens, row.Pair.First, row.Pair.Second, row.Index, frameRate))
               .As())
           select moments;

    private static Fin<RenderMoment> Aimed(CameraView lens, Point3d eye, Point3d target, int index, double rate)
        => from moment in Numbered(index, rate)
           let direction = target - eye
           let level = Vector3d.CrossProduct(direction, Vector3d.ZAxis)
           let right = level.IsTiny() ? Vector3d.CrossProduct(direction, Vector3d.YAxis) : level
           let frame = new Plane(eye, right, Vector3d.CrossProduct(right, direction))
           from aimed in Fault.Unless(direction.IsValid && !direction.IsZero && frame.IsValid, RhinoReason.Invalid, (eye, target), index)
           select moment with { Camera = Some(lens with { Pose = new CameraPose(frame, target, lens.Pose.Lens) }) };

    private static IO<Seq<Point3d>> Divided(RhinoDoc doc, AnimationPath path, int count)
        => (path switch {
            AnimationPath.FromCurve { CurveId: var id } => IO.lift(() => Conversions.Required(Optional(doc.Objects.FindId(id))
                .Bind(static held => Optional(held.Geometry as Curve)), subject: id)),
            AnimationPath.FromPoints { Points: var points } => use(() => (Curve)new PolylineCurve(points)),
        })
            .Bind(curve => IO.lift(() => Conversions.Required(curve.DivideByCount(curve.IsClosed ? count : count - 1, includeEnds: true), subject: (path, count))
                .Map(parameters => toSeq(parameters).Map(curve.PointAt).Strict())))
            .Bracket();

    private static Fin<RenderMoment> Numbered(int index, double frameRate)
        => SequenceNumber.From(index).Map(number => new RenderMoment(Some(number), Some(NodaTime.Duration.FromSeconds(index / frameRate))));
}

public sealed record StagedFile(Seq<NamePart> Parts, FileExtension Extension, Func<FilePath, IO<Unit>> Write);

public sealed record TakeFrame(RhinoDoc Document, RenderMoment Moment, RenderSession Session, CameraView Camera) {
    public Option<CameraView> PreviousCamera { get; init; }
}

public sealed record RenderTake(RenderJob Job, Option<FileOutput> Output, Func<TakeFrame, IO<Seq<StagedFile>>> Files) {
    public Seq<RenderMoment> Moments { get; init; }

    internal Seq<RenderMoment> Shots
        => Moments switch {
            { IsEmpty: true } => [new RenderMoment(None, None)],
            var listed => listed,
        };
}

public sealed record FrameTiming(NodaTime.Duration Setup, NodaTime.Duration Render, NodaTime.Duration Save);

public sealed record TakeProgress(Option<SequenceNumber> Last, Seq<Option<FrameTiming>> Frames, Option<OutputVersion> Version) {
    public Option<StageManifest> Pending { get; init; }

    public int Attempts { get; init; }
    public Option<string> PriorFailure { get; init; }
    public Option<NodaTime.Instant> FinishedAt { get; init; }
    public Option<NodaTime.Instant> SkippedAt { get; init; }

    public Option<string> Skipped => SkippedAt.Bind(_ => PriorFailure);

    internal bool Holds(RenderMoment moment) => SkippedAt.IsSome || Last.Exists(last => moment.Position <= last);
}

public sealed record BatchProgress(Seq<TakeProgress> Takes) {
    public long Completed => Takes.Sum(static take => (long)take.Frames.Count);
}

public closed record BatchEvent {
    public sealed record Rendering(int Take, RenderMoment Moment) : BatchEvent;

    public sealed record Saved(int Take, RenderMoment Moment, FrameTiming Timing, Seq<FilePath> Files) : BatchEvent;

    public sealed record Deferred(int Take, RenderMoment Moment, Error Reason) : BatchEvent;

    public sealed record Skipped(int Take, RenderMoment Moment, Error Reason) : BatchEvent;

    public sealed record Progressed(BatchProgress Progress) : BatchEvent;
}

public closed record TakeFailure {
    public sealed record Stop : TakeFailure;

    public sealed record Skip : TakeFailure;

    [Range(0, int.MaxValue)] public int Retries { get; init; }

    public sealed record Last : TakeFailure {
        [Range(1, int.MaxValue)] public new int Retries { get; init; } = 1;
    }
}

public sealed record RenderBatch(Seq<RenderTake> Takes) {
    public required TimeProvider Clock { get; init; }
    public TakeFailure Failure { get; init; } = new TakeFailure.Stop();
    public long Frames => Takes.Sum(static take => (long)take.Shots.Count);

    // --- [RUNS]

    public IO<BatchProgress> Run(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, Option<BatchProgress> resumed = default)
        => Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false),
            Pass(doc, report, new BatchProgress(Takes.Map((_, index) => resumed.Bind(held => held.Takes.At(index)).IfNone(static () => new TakeProgress(None, [], None)))),
                Takes.Map(static (_, index) => index)));

    private IO<BatchProgress> Pass(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, BatchProgress progress, Seq<int> order)
        => order.FoldM((Progress: progress, Deferred: Seq<int>()), (pass, index) =>
                Taken(doc, report, pass.Progress, index).Map(next => (
                    Progress: Placed(pass.Progress, index, next),
                    Deferred: next.Holds(Takes[index].Shots[^1]) ? pass.Deferred : pass.Deferred.Add(index))))
            .Bind(pass => pass.Deferred.IsEmpty ? IO.pure(pass.Progress) : Pass(doc, report, pass.Progress, pass.Deferred));

    private IO<TakeProgress> Taken(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, BatchProgress progress, int index) {
        RenderTake take = Takes[index];
        Seq<RenderMoment> shots = take.Shots;
        TakeProgress start = progress.Takes[index];
        return start.Holds(shots[^1]) ? IO.pure(start) : Attempt(start, 0);

        IO<Unit> Record(TakeProgress state) => report(new BatchEvent.Progressed(Placed(progress, index, state)));

        IO<TakeProgress> Attempt(TakeProgress prior, int retry)
            => IO.lift(() => new TakeJournal(prior with { Attempts = checked(prior.Attempts + 1), FinishedAt = None }, Record))
                .Bind(current => Process(current) | @catch(static error => !error.Is(Errors.Cancelled) && !error.IsCancellation && !DataReason.Fenced.IsCauseOf(error),
                    error => current.Read.Bind(held => Failed(held with { PriorFailure = Some(error.Message) }, held.Last == prior.Last ? retry : 0, error))));

        IO<TakeProgress> Process(TakeJournal current)
            => from folder in take.Output.Traverse(output => IO.lift(() => output.Folder.Of(
                   Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption())))).As()
               from initial in current.Read
               from resumed in folder.Map(path => Recover(path, take, initial)).IfNone(() => IO.pure(initial))
               from restored in current.Restore(resumed)
               from reported in initial.Pending.IsSome ? Record(restored) : unitIO
               from done in shots.Zip(Option<CameraView>.None.Cons(shots.Map(static moment => moment.Camera))).FoldM(restored, (state, shot) => state.Holds(shot.First)
                   ? IO.pure(state)
                   : Rendered(doc, report, index, take, shot.First, shot.Second, folder, current))
               select done;

        IO<TakeProgress> Failed(TakeProgress held, int retry, Error error)
            => shots.Find(moment => !held.Holds(moment)).Match(
                Some: moment => Failure switch {
                    TakeFailure.Last last when held.Attempts <= last.Retries =>
                        Recorded(new BatchEvent.Deferred(index, moment, error), held),
                    TakeFailure.Stop or TakeFailure.Skip when retry < Failure.Retries => Attempt(held, retry + 1),
                    TakeFailure.Stop => IO.fail<TakeProgress>(error),
                    TakeFailure.Last or TakeFailure.Skip => Recorded(new BatchEvent.Skipped(index, moment, error),
                        held with { SkippedAt = Some(Clock.GetCurrentInstant()) }),
                },
                None: () => IO.fail<TakeProgress>(error));

        IO<TakeProgress> Recorded(BatchEvent notice, TakeProgress next) => report(notice).Bind(_ => Record(next)).Map(_ => next);
    }

    private IO<TakeProgress> Rendered(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, int index, RenderTake take, RenderMoment moment, Option<CameraView> previous,
        Option<FolderPath> folder, TakeJournal current)
        => from opened in IO.lift(Clock.GetTimestamp)
           from announced in report(new BatchEvent.Rendering(index, moment))
           from shot in moment.Camera.Fold(
               from started in IO.lift(Clock.GetTimestamp)
               from saved in (take.Job with { Settings = take.Job.Settings + moment.Settings, Time = moment.Time || take.Job.Time })
                   .Run(doc, session => Saved(doc, take, folder, moment, previous, session, current))
               select (Started: started, Saved: saved),
               (body, camera) => camera.Within(doc, take.Job.View.Map(static view => view.Target).IfNone(static () => new ViewportTarget.Active()), body))
           let timing = new FrameTiming(Elapsed(opened, shot.Started), Elapsed(shot.Started, shot.Saved.Rendered), Elapsed(shot.Saved.Rendered, shot.Saved.Committed))
           from held in current.Read
           let next = Advanced(take, held, moment, Some(timing))
           from progressed in current.Report(next)
           from saved in report(new BatchEvent.Saved(index, moment, timing, shot.Saved.Files))
           from advanced in current.Restore(next)
           select advanced;

    private IO<(long Rendered, long Committed, Seq<FilePath> Files)> Saved(
        RhinoDoc doc, RenderTake take, Option<FolderPath> folder, RenderMoment moment, Option<CameraView> previous, RenderSession session, TakeJournal current)
        => from rendered in IO.lift(Clock.GetTimestamp)
           from camera in new CameraSource.Rendered(take.Job.View).Read(doc)
           from files in take.Files(new TakeFrame(doc, moment, session, camera) { PreviousCamera = previous || moment.Camera.Map(_ => camera) })
           from paths in (from output in take.Output
                          from path in folder
                          select Published(doc, output, path, moment, files, current)).IfNone(static () => IO.pure(Seq<FilePath>()))
           from committed in IO.lift(Clock.GetTimestamp)
           select (rendered, committed, paths);

    // --- [PUBLICATION]

    private IO<Seq<FilePath>> Published(RhinoDoc doc, FileOutput output, FolderPath folder, RenderMoment moment, Seq<StagedFile> files,
        TakeJournal current)
        => from held in current.Read
           let version = held.Version.Map<OutputVersioning>(static pinned => new OutputVersioning.Pinned(pinned)).IfNone(output.Version)
           from named in output.Resolve(doc, files.Map(file => new OutputName(output.Scope, version, file.Parts, moment.Number, file.Extension)))
           let chosen = named.Head.Bind(static row => row.Name.Version is OutputVersioning.Pinned pinned ? Some(pinned.Version) : Option<OutputVersion>.None)
           from pinned in when(chosen.IsSome && held.Version.IsNone, current.Pin(chosen)).As()
           let paths = named.Map(static row => row.Path).Strict()
           from committed in Staged(folder, store => Commit(store, folder, paths, files, current, Condition(output)))
           select paths;

    private static IO<StageManifest> Commit(Store store, FolderPath folder, Seq<FilePath> paths, Seq<StagedFile> files,
        TakeJournal current, Option<Precondition> condition)
        => from prepared in store.Run(StagedSet.Prepare(Guid.NewGuid(), nameof(RenderBatch),
               paths.Map(path => (RelativeName: Path.GetFileName(path.To()), DestinationKey: Path.GetRelativePath(folder.To(), path.To())))))
           from tracked in current.Stage(prepared)
           from written in files.Zip(prepared.Entries).MapM(row => IO.lift(FilePath.From(Path.Join(folder.To(), row.Second.StagedKey))).Bind(row.First.Write))
           from manifest in store.Run(prepared.Seal(DigestKind.Xxh128))
           from pending in current.Stage(manifest)
           from published in store.Run(manifest.Commit(condition))
           select published;

    private IO<TakeProgress> Recover(FolderPath folder, RenderTake take, TakeProgress held)
        => Staged(folder, store =>
            from recovered in store.Run(StagedSet.Recover(nameof(RenderBatch), NodaTime.Duration.Zero, take.Output.Bind(Condition)))
            from committed in held.Pending.Map(pending => recovered.Exists(row => row.StageId == pending.StageId && row.State is StageState.Committed)
                ? IO.pure(value: true)
                : Published(store, pending)).IfNone(static () => IO.pure(value: false))
            select (committed ? take.Shots.Find(moment => !held.Holds(moment)) : None)
                .Map(moment => Advanced(take, held, moment, None))
                .IfNone(held with { Pending = None }));

    private static IO<bool> Published(Store store, StageManifest manifest)
        => manifest.State switch {
            StageState.Prepared => IO.pure(value: false),
            StageState.Sealed { Receipts: var receipts } => Matches(store, receipts),
            StageState.Committed { Receipts: var receipts } => Matches(store, receipts),
        };

    private static IO<bool> Matches(Store store, Seq<FileReceipt> receipts)
        => receipts.MapM(receipt => store.Run(Blob.Head(receipt.Key)).Map(found =>
                found.Exists(file => file.ByteCount == receipt.ByteCount && file.Digest == Some(receipt.Digest))))
            .Map(rows => !rows.IsEmpty && rows.ForAll(identity));

    private static Option<Precondition> Condition(FileOutput output)
        => output.Mode switch {
            FileWriteMode.CreateNew => Some<Precondition>(new Precondition.Absent()),
            FileWriteMode.Overwrite => None,
        };

    private IO<T> Staged<T>(FolderPath folder, Func<Store, IO<T>> body) => new FolderAddress(folder).Use(IO.lift(Clock.GetCurrentInstant), body);

    // --- [PROGRESS]

    private sealed class TakeJournal(TakeProgress opening, Func<TakeProgress, IO<Unit>> report) {
        private readonly Atom<TakeProgress> _progress = Atom(opening);

        internal IO<TakeProgress> Read => _progress.ValueIO;

        internal IO<TakeProgress> Restore(TakeProgress next) => _progress.SwapIO(_ => next);

        internal IO<Unit> Report(TakeProgress next) => report(next);

        internal IO<Unit> Pin(Option<OutputVersion> version) => _progress.SwapIO(held => held with { Version = version }).Bind(report);

        internal IO<Unit> Stage(StageManifest manifest) => _progress.SwapIO(held => held with { Pending = Some(manifest) }).Bind(report);
    }

    private TakeProgress Advanced(RenderTake take, TakeProgress held, RenderMoment moment, Option<FrameTiming> timing)
        => held with {
            Last = Some(moment.Position),
            Frames = held.Frames.Add(timing),
            Pending = None,
            FinishedAt = moment.Position >= take.Shots[^1].Position ? Some(Clock.GetCurrentInstant()) : None,
        };

    private static BatchProgress Placed(BatchProgress progress, int index, TakeProgress next)
        => progress with { Takes = [.. progress.Takes.Take(index), next, .. progress.Takes.Skip(index + 1)] };

    private NodaTime.Duration Elapsed(long start, long end) => NodaTime.Duration.FromTimeSpan(Clock.GetElapsedTime(start, end));
}
