using System.ComponentModel.DataAnnotations;
using System.Text.Json.Serialization;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Sessions;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RenderMoment(Option<SequenceNumber> Number, Option<NodaTime.Duration> Time) {
    public Seq<Step<RenderSettings>> Settings { get; init; }

    public Option<CameraView> Camera { get; init; }

    internal SequenceNumber Position => Number.IfNone(SequenceNumber.MinValue);

    public static Fin<Seq<RenderMoment>> Of(SunWindow window, double frameRate = 24d, Seq<Step<Sun>> site = default)
        => window.Frames.Map((local, index) => Numbered(index, frameRate).Map(moment => moment with {
            Settings = [RenderSettingsSource.Part(static settings => settings.Sun, [.. site, SunSite.At(local)])],
        })).Traverse(identity).As();

    public static IO<Seq<RenderMoment>> Of(RhinoDoc doc, AnimationSequence sequence, double frameRate = 24d, Option<CameraView> opening = default)
        => sequence.Kind switch {
            AnimationKind.Sun { Place: var place, North: var north, Window: var window } => IO.lift(Of(window, frameRate, [SunSite.Located(place, north)])),
            AnimationKind.Orbit or AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough or AnimationKind.Keyframes =>
                sequence.Resolve(doc, opening).Bind(track => IO.lift(Of(track, frameRate))),
        };

    public static Fin<Seq<RenderMoment>> Of(CameraTrack track, double frameRate = 24d)
        => toSeq(Enumerable.Range(0, track.Count)).Traverse(index => At(track, index, frameRate)).As();

    public static Fin<RenderMoment> At(CameraTrack track, int index, double frameRate)
        => from moment in Numbered(index, frameRate)
           from camera in track.Frame(index)
           select moment with { Camera = Some(camera) };

    private static Fin<RenderMoment> Numbered(int index, double frameRate)
        => from rate in Fault.Unless(frameRate is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, frameRate)
           from number in SequenceNumber.From(index)
           let seconds = index / frameRate
           from bounded in Fault.Unless(seconds <= NodaTime.Duration.MaxValue.TotalSeconds, RhinoReason.OutOfRange, (index, frameRate))
           select new RenderMoment(Some(number), Some(NodaTime.Duration.FromSeconds(seconds)));
}

public sealed record StagedFile(Seq<NamePart> Parts, FileExtension Extension, Func<FilePath, IO<Unit>> Write);

public sealed record TakeFrame(RhinoDoc Document, RenderMoment Moment, RenderSession Session, CameraView Camera) {
    public Option<CameraView> PreviousCamera { get; init; }

    internal static IO<TakeFrame> Read(RhinoDoc doc, RenderJob job, RenderMoment moment, RenderSession session)
        => from camera in session.Camera
           from previous in IO.lift(job.PreviousCamera.Traverse(candidate => session.Reframe(candidate, camera)).As())
           select new TakeFrame(doc, moment with { Time = job.Time }, session, camera) {
               PreviousCamera = previous || moment.Camera.Map(_ => camera),
           };
}

public sealed record RenderTake(Guid Id, RenderJob Job, Option<FileOutput> Output, Func<TakeFrame, IO<Seq<StagedFile>>> Files) {
    public Seq<RenderMoment> Moments { get; init; }

    internal Seq<RenderMoment> Shots => Moments.IsEmpty ? [new RenderMoment(None, None)] : Moments;
}

public sealed record FrameTiming(NodaTime.Duration Setup, NodaTime.Duration Render, NodaTime.Duration Save);

public sealed record StagedShot(Guid Take, Option<SequenceNumber> Number, FolderPath Folder, StageManifest Manifest);

public sealed record TakeProgress(Option<SequenceNumber> Last, Seq<Option<FrameTiming>> Frames, Option<OutputVersion> Version) {
    public Option<StagedShot> Pending { get; init; }

    public Seq<SequenceNumber> Positions { get; init; }

    [JsonIgnore]
    public Seq<SequenceNumber> CompletedPositions => Positions.IsEmpty && !Frames.IsEmpty
        ? toSeq(Enumerable.Range(int.Max(SequenceNumber.MinValue.To(), Last.Map(static number => number.To()).IfNone(Frames.Count - 1) - Frames.Count + 1), Frames.Count))
            .Map(static index => SequenceNumber.From(index).ThrowIfFail())
        : Positions;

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
        public Last() => Retries = 1;
    }
}

public sealed record RenderBatch(Seq<RenderTake> Takes) {
    private static readonly NamePart s_publication = NamePart.Create(nameof(RenderBatch));
    public required TimeProvider Clock { get; init; }
    public TakeFailure Failure { get; init; } = new TakeFailure.Stop();
    public long Frames => Takes.Sum(static take => (long)take.Shots.Count);

    // --- [RUNS]

    public IO<BatchProgress> Run(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, Option<BatchProgress> resumed = default)
        => from progress in IO.pure(new BatchProgress(Takes.Map((_, index) => resumed.Bind(held => held.Takes.At(index)).IfNone(static () => new TakeProgress(None, [], None))).Strict()))
           from valid in IO.lift(Calls.Each(Takes, (take, index) => {
            Seq<RenderMoment> shots = take.Shots;
            TakeProgress held = progress.Takes[index];
            return from ordered in Fault.Unless(shots.Count is 1 || (shots.ForAll(static shot => shot.Number.IsSome)
                       && shots.Zip(shots.Tail).ForAll(static pair => pair.First.Position < pair.Second.Position)), RhinoReason.Invalid, take.Moments.Map(static moment => moment.Number), index)
                   from matched in Fault.Unless(held.Pending.ForAll(pending => take.Output.IsSome && take.Id == pending.Take
                       && shots.Find(shot => !held.Holds(shot)).Exists(shot => shot.Number == pending.Number)), RhinoReason.Mismatched, held.Pending, index)
                   select unit;
        }))
           from done in Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false),
               Pass(doc, report, progress, Takes.Map(static (_, index) => index)))
           select done;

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
                .Bind(current => Process(current) | @catch(static error => !error.Is(Errors.Cancelled) && !StorageReason.Fenced.IsCauseOf(error),
                    error => current.Read.Bind(held => Failed(held with { PriorFailure = Some(error.Message) }, held.Last == prior.Last ? retry : 0, error))));

        IO<TakeProgress> Process(TakeJournal current)
            => from folder in take.Output.Traverse(output => IO.lift(() => output.Folder.Of(
                   Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption())))).As()
               from restored in current.Read.Bind(initial => (from path in folder
                                                                from pending in initial.Pending
                                                                select Recover(path, take, initial, pending).Bind(current.Checkpoint)).IfNone(() => IO.pure(initial)))
               from done in shots.Zip(Option<CameraView>.None.Cons(shots.Map(static moment => moment.Camera))).FoldM(restored, (state, shot) => state.Holds(shot.First)
                   ? IO.pure(state)
                   : Rendered(doc, report, index, take, shot.First, shot.Second, folder, current))
               select done;

        IO<TakeProgress> Failed(TakeProgress held, int retry, Error error)
            => shots.Find(moment => !held.Holds(moment)).Match(
                Some: moment => Failure switch {
                    _ when held.Pending.Exists(static pending => pending.Manifest.State is not StageState.Prepared) => IO.fail<TakeProgress>(error),
                    TakeFailure.Last when held.Attempts <= Failure.Retries =>
                        Recorded(new BatchEvent.Deferred(index, moment, error), held),
                    TakeFailure.Stop or TakeFailure.Skip when retry < Failure.Retries => Attempt(held, retry + 1),
                    TakeFailure.Stop => IO.fail<TakeProgress>(error),
                    TakeFailure.Last or TakeFailure.Skip => Recorded(new BatchEvent.Skipped(index, moment, error),
                        held with { SkippedAt = Some(Clock.GetCurrentInstant()), Pending = None }),
                },
                None: () => IO.fail<TakeProgress>(error));

        IO<TakeProgress> Recorded(BatchEvent notice, TakeProgress next) => report(notice).Bind(_ => Record(next)).Map(_ => next);
    }

    private IO<TakeProgress> Rendered(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, int index, RenderTake take, RenderMoment moment, Option<CameraView> previous,
        Option<FolderPath> folder, TakeJournal current)
        => from opened in IO.lift(Clock.GetTimestamp)
           from announced in report(new BatchEvent.Rendering(index, moment))
           from started in IO.lift(Clock.GetTimestamp)
           let job = take.Job.ForMoment(moment, previous)
           from shot in job.Run(doc, session =>
               from rendered in IO.lift(Clock.GetTimestamp)
               from frame in TakeFrame.Read(doc, job, moment, session)
               from files in take.Files(frame)
               from paths in (from output in take.Output
                              from path in folder
                              select Published(doc, take.Id, output, path, moment, files, current)).IfNone(static () => IO.pure(Seq<FilePath>()))
               from committed in IO.lift(Clock.GetTimestamp)
               select (Rendered: rendered, Committed: committed, Files: paths))
           let timing = new FrameTiming(Elapsed(opened, started), Elapsed(started, shot.Rendered), Elapsed(shot.Rendered, shot.Committed))
           from held in current.Read
           let next = Advanced(take, held, moment.Position, Some(timing))
           from advanced in current.Checkpoint(next)
           from saved in report(new BatchEvent.Saved(index, moment, timing, shot.Files))
           select advanced;

    // --- [PUBLICATION]

    private IO<Seq<FilePath>> Published(RhinoDoc doc, Guid take, FileOutput output, FolderPath folder, RenderMoment moment, Seq<StagedFile> files,
        TakeJournal current)
        => files.IsEmpty ? IO.pure(Seq<FilePath>()) : FilePublication.Serialized(folder, s_publication,
            from held in current.Read
            let version = held.Version.Map<OutputVersioning>(static pinned => new OutputVersioning.Pinned(pinned)).IfNone(output.Version)
            from named in output.Resolve(doc, files.Map(file => new OutputName(output.Scope, version, file.Parts, moment.Number, file.Extension)))
            let chosen = named.Head.Bind(static row => row.Name.Version is OutputVersioning.Pinned pinned ? Some(pinned.Version) : Option<OutputVersion>.None)
            let paths = named.Map(static row => row.Path).Strict()
            from committed in Staged(folder, store => StagedSet.PublishFiles(store, folder, Guid.CreateVersion7(), nameof(RenderBatch),
                paths.Zip(files).Map(static row => (Path: row.First, row.Second.Write)),
                manifest => current.Stage(new StagedShot(take, moment.Number, folder, manifest), chosen), Condition(output)))
            select paths);

    private IO<TakeProgress> Recover(FolderPath folder, RenderTake take, TakeProgress held, StagedShot pending)
        => IO.lift(Fault.Unless(pending.Folder == folder, RhinoReason.Mismatched, (pending.Folder, folder)))
            >> FilePublication.Serialized(folder, s_publication, Staged(folder, store =>
                from recovered in store.Run(pending.Manifest.Recover(take.Output.Bind(Condition)))
                from committed in recovered.Exists(static row => row.State is StageState.Committed)
                    ? IO.pure(value: true)
                    : pending.Manifest.Receipts.MapM(receipt => store.Run(receipt.Confirm())).Map(static rows => !rows.IsEmpty && rows.ForAll(identity))
                select committed ? Advanced(take, held, pending.Number.IfNone(SequenceNumber.MinValue), None) : held with { Pending = None }));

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

        internal IO<TakeProgress> Checkpoint(TakeProgress next) => report(next).Bind(_ => _progress.SwapIO(_ => next));

        internal IO<Unit> Stage(StagedShot shot, Option<OutputVersion> version)
            => Read.Bind(held => Checkpoint(held with {
                Pending = Some(shot),
                Version = shot.Manifest.State is StageState.Prepared ? held.Version : version || held.Version,
            })).Map(unit);
    }

    private TakeProgress Advanced(RenderTake take, TakeProgress held, SequenceNumber position, Option<FrameTiming> timing)
        => held with {
            Last = Some(position),
            Frames = held.Frames.Add(timing),
            Positions = held.Positions.IsEmpty && !held.Frames.IsEmpty
                ? take.Shots.Take(held.Frames.Count + 1).Map(static shot => shot.Position)
                : held.Positions.Add(position),
            Pending = None,
            FinishedAt = position >= take.Shots[^1].Position ? Some(Clock.GetCurrentInstant()) : None,
        };

    private static BatchProgress Placed(BatchProgress progress, int index, TakeProgress next) => progress with { Takes = [.. progress.Takes.Take(index), next, .. progress.Takes.Skip(index + 1)] };

    private NodaTime.Duration Elapsed(long start, long end) => NodaTime.Duration.FromTimeSpan(Clock.GetElapsedTime(start, end));
}
