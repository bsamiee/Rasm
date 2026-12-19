using System.ComponentModel.DataAnnotations;
using System.Text.Json.Serialization;
using Rasm.Data;
using Rasm.Data.Files;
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

    // --- [SUN]

    public static Fin<Seq<RenderMoment>> Of(SunWindow window, double frameRate = 24d, Seq<Step<Sun>> site = default)
        => Fault.Unless(frameRate is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, frameRate)
            .Bind(_ => window.Frames
                .Map((local, index) => (Local: local, Index: index))
                .Traverse(frame => Numbered(frame.Index, frameRate)
                    .Map(moment => moment with { Settings = [RenderSettingsSource.Part(static settings => settings.Sun, [.. site, SunSite.At(frame.Local)])] }))
                .As());

    // --- [ANIMATION]

    public static IO<Seq<RenderMoment>> Of(RhinoDoc doc, AnimationSequence sequence, double frameRate = 24d, Option<CameraView> opening = default)
        => sequence.Kind switch {
            AnimationKind.Sun { Place: var place, North: var north, Window: var window } => IO.lift(Of(window, frameRate, [SunSite.Located(place, north)])),
            AnimationKind.Orbit or AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough or AnimationKind.Keyframes =>
                sequence.Resolve(doc, opening).Bind(track => IO.lift(Of(track, frameRate))),
        };

    public static Fin<Seq<RenderMoment>> Of(CameraTrack track, double frameRate = 24d)
        => Fault.Unless(frameRate is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, frameRate)
            .Bind(_ => toSeq(Enumerable.Range(0, track.Count)).Traverse(index => Framed(track, index, frameRate)).As());

    public static Fin<RenderMoment> At(CameraTrack track, int index, double frameRate)
        => Fault.Unless(frameRate is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, frameRate)
            .Bind(_ => Framed(track, index, frameRate));

    private static Fin<RenderMoment> Framed(CameraTrack track, int index, double frameRate)
        => from camera in track.Frame(index)
           from moment in Numbered(index, frameRate)
           select moment with { Camera = Some(camera) };

    private static Fin<RenderMoment> Numbered(int index, double frameRate)
        => from number in SequenceNumber.From(index)
           let seconds = index / frameRate
           from bounded in Fault.Unless(seconds <= NodaTime.Duration.MaxValue.TotalSeconds, RhinoReason.OutOfRange, (index, frameRate))
           select new RenderMoment(Some(number), Some(NodaTime.Duration.FromSeconds(seconds)));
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
        => from valid in IO.lift(Calls.Each(Takes, static (take, index) => {
            Seq<RenderMoment> shots = take.Shots;
            return Fault.Unless(shots.Count is 1 || (shots.ForAll(static shot => shot.Number.IsSome)
                && shots.Zip(shots.Tail).ForAll(static pair => pair.First.Position < pair.Second.Position)),
                RhinoReason.Invalid, take.Moments.Map(static moment => moment.Number), index);
        }))
           let progress = new BatchProgress(Takes.Map((_, index) => resumed.Bind(held => held.Takes.At(index)).IfNone(static () => new TakeProgress(None, [], None))))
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
                .Bind(current => Process(current) | @catch(static error => !error.Is(Errors.Cancelled) && !DataReason.Fenced.IsCauseOf(error),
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
                    _ when held.Pending.Exists(static pending => pending.State is not StageState.Prepared) => IO.fail<TakeProgress>(error),
                    TakeFailure.Last when held.Attempts <= Failure.Retries =>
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
           from started in IO.lift(Clock.GetTimestamp)
           from shot in (take.Job with {
               Camera = moment.Camera || take.Job.Camera,
               Settings = take.Job.Settings + moment.Settings,
               Time = moment.Time || take.Job.Time,
               PreviousCamera = previous || take.Job.PreviousCamera,
           }).Run(doc, session => Saved(doc, take, folder, moment, previous, session, current)).Bracket()
           let timing = new FrameTiming(Elapsed(opened, started), Elapsed(started, shot.Rendered), Elapsed(shot.Rendered, shot.Committed))
           from held in current.Read
           let next = Advanced(take, held, moment, Some(timing))
           from advanced in current.Checkpoint(next)
           from saved in report(new BatchEvent.Saved(index, moment, timing, shot.Files))
           select advanced;

    private IO<(long Rendered, long Committed, Seq<FilePath> Files)> Saved(
        RhinoDoc doc, RenderTake take, Option<FolderPath> folder, RenderMoment moment, Option<CameraView> previous, RenderSession session, TakeJournal current)
        => from rendered in IO.lift(Clock.GetTimestamp)
           from camera in session.Camera
           from preceding in (previous || take.Job.PreviousCamera).Traverse(session.Reframe).As()
           from files in take.Files(new TakeFrame(doc, moment with { Time = moment.Time || take.Job.Time }, session, camera) {
               PreviousCamera = preceding || moment.Camera.Map(_ => camera),
           })
           from paths in (from output in take.Output
                          from path in folder
                          select Published(doc, output, path, moment, files, current)).IfNone(static () => IO.pure(Seq<FilePath>()))
           from committed in IO.lift(Clock.GetTimestamp)
           select (rendered, committed, paths);

    // --- [PUBLICATION]

    private IO<Seq<FilePath>> Published(RhinoDoc doc, FileOutput output, FolderPath folder, RenderMoment moment, Seq<StagedFile> files,
        TakeJournal current)
        => files.IsEmpty ? IO.pure(Seq<FilePath>()) : FilePublication.Serialized(folder, s_publication,
            from held in current.Read
            let version = held.Version.Map<OutputVersioning>(static pinned => new OutputVersioning.Pinned(pinned)).IfNone(output.Version)
            from named in output.Resolve(doc, files.Map(file => new OutputName(output.Scope, version, file.Parts, moment.Number, file.Extension)))
            let chosen = named.Head.Bind(static row => row.Name.Version is OutputVersioning.Pinned pinned ? Some(pinned.Version) : Option<OutputVersion>.None)
            let paths = named.Map(static row => row.Path).Strict()
            from committed in Staged(folder, store => StagedSet.PublishFiles(store, folder, Guid.CreateVersion7(), nameof(RenderBatch),
                paths.Zip(files).Map(static row => (Path: row.First, row.Second.Write)), manifest => current.Stage(manifest, chosen), Condition(output)))
            select paths);

    private IO<TakeProgress> Recover(FolderPath folder, RenderTake take, TakeProgress held)
        => held.Pending.Match(
            Some: pending => FilePublication.Serialized(folder, s_publication, Staged(folder, store =>
                from recovered in store.Run(pending.Recover(take.Output.Bind(Condition)))
                from committed in recovered.Exists(static row => row.State is StageState.Committed)
                    ? IO.pure(value: true) : Matches(store, pending.Receipts)
                select (committed ? take.Shots.Find(moment => !held.Holds(moment)) : None)
                    .Map(moment => Advanced(take, held, moment, None))
                    .IfNone(held with { Pending = None }))),
            None: () => IO.pure(held));

    private static IO<bool> Matches(Store store, Seq<FileReceipt> receipts)
        => receipts.MapM(receipt => store.Run(receipt.Confirm()))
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

        internal IO<TakeProgress> Checkpoint(TakeProgress next) => report(next).Bind(_ => Restore(next));

        internal IO<Unit> Stage(StageManifest manifest, Option<OutputVersion> version)
            => Read.Bind(held => Checkpoint(held with {
                Pending = Some(manifest),
                Version = manifest.State is StageState.Prepared ? held.Version : version || held.Version,
            })).Map(unit);
    }

    private TakeProgress Advanced(RenderTake take, TakeProgress held, RenderMoment moment, Option<FrameTiming> timing)
        => held with {
            Last = Some(moment.Position),
            Frames = held.Frames.Add(timing),
            Positions = held.Positions.IsEmpty && !held.Frames.IsEmpty
                ? take.Shots.Take(held.Frames.Count + 1).Map(static shot => shot.Position)
                : held.Positions.Add(moment.Position),
            Pending = None,
            FinishedAt = moment.Position >= take.Shots[^1].Position ? Some(Clock.GetCurrentInstant()) : None,
        };

    private static BatchProgress Placed(BatchProgress progress, int index, TakeProgress next) => progress with { Takes = [.. progress.Takes.Take(index), next, .. progress.Takes.Skip(index + 1)] };

    private NodaTime.Duration Elapsed(long start, long end) => NodaTime.Duration.FromTimeSpan(Clock.GetElapsedTime(start, end));
}
