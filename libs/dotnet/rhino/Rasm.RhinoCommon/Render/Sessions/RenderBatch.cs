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

// --- [TYPES] ---------------------------------------------------------------------------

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

public sealed record StagedFile(Seq<NamePart> Parts, FileExtension Extension, Func<FilePath, IO<Unit>> Write) {
    internal static NamePart Publication { get; } = NamePart.Create(nameof(RenderBatch));

    public static IO<(Seq<(OutputName Name, FilePath Path)> Files, Option<StagedShot> Receipt)> Publish(
        FileOutput output, OutputAddress place, Seq<StagedFile> files, Option<SequenceNumber> number = default, bool scopeParts = false,
        Option<(TimeProvider Clock, Func<StagedShot, Option<OutputVersion>, IO<Unit>> Save)> journal = default) {
        Seq<OutputName> names = files.Map(file => scopeParts
            ? new OutputName(output.Scope + file.Parts, output.Version, [], number, file.Extension)
            : new OutputName(output.Scope, output.Version, file.Parts, number, file.Extension));
        return files.IsEmpty ? IO.pure((Seq<(OutputName, FilePath)>(), Option<StagedShot>.None)) :
            output.Reserve(place, Publication, names, planned =>
                journal.Match(
                    Some: held => Recorded(planned, held.Clock, held.Save).Map(Some),
                    None: () => FilePublication.Together(planned.Zip(files).Map<(FilePath Target, BlobSource Source)>(static row =>
                        (row.First.Path, new BlobSource.PathWriter(row.Second.Write, Some(row.Second.Extension)))), output.Mode)
                        .Map(Option<StagedShot>.None))
                .Map(receipt => (planned, receipt)));

        IO<StagedShot> Recorded(Seq<(OutputName Name, FilePath Path)> planned, TimeProvider clock, Func<StagedShot, Option<OutputVersion>, IO<Unit>> save) {
            Option<OutputVersion> version = planned.Map(static row => row.Name.Version).Distinct() is [OutputVersioning.Pinned pinned] ? Some(pinned.Version) : None;
            return new FolderAddress(place.Folder, Owner: FolderOwner.Caller).Use(IO.lift(clock.GetCurrentInstant), store =>
                StagedSet.PublishFiles(store, place.Folder, Guid.CreateVersion7(), Publication.To(),
                    planned.Zip(files).Map(static pair => (pair.First.Path, pair.Second.Write)),
                    manifest => save(new StagedShot(number, output.Mode, manifest), version), Condition(output.Mode)))
                .Map(committed => new StagedShot(number, output.Mode, committed));
        }
    }

    internal static Option<Precondition> Condition(FileWriteMode mode)
        => mode switch {
            FileWriteMode.CreateNew => Some<Precondition>(new Precondition.Absent()),
            FileWriteMode.Overwrite => None,
        };
}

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

    public Func<RenderMoment, IO<Option<Seq<StagedFile>>>>? RecoverFiles { get; init; }

    internal Seq<RenderMoment> Shots => Moments.IsEmpty ? [new RenderMoment(None, None)] : Moments;
}

public sealed record FrameTiming(NodaTime.Duration Setup, NodaTime.Duration Render, NodaTime.Duration Save);

public sealed record StagedShot(Option<SequenceNumber> Number, FileWriteMode Mode, StageManifest Manifest) {
    public IO<Option<Seq<FileReceipt>>> Recover(FolderPath folder, TimeProvider clock) {
        FolderAddress address = new(folder, Owner: FolderOwner.Caller);
        return FilePublication.Serialized(address, StagedFile.Publication, address.Use(IO.lift(clock.GetCurrentInstant), store =>
            store.Run(Manifest.Recover(StagedFile.Condition(Mode))).Bind(recovered =>
                recovered.Filter(static row => row.State is StageState.Published).Match(
                    Some: static row => IO.pure(Some(row.Receipts)),
                    None: () => {
                        Seq<FileReceipt> files = recovered.Map(static row => row.Receipts).IfNone(Manifest.Receipts);
                        return files.MapM(receipt => store.Run(receipt.Confirm())).Map(rows =>
                            Conversions.Present(!rows.IsEmpty && rows.ForAll(identity), files));
                    }))));
    }
}

public sealed record ShotReceipt(Option<SequenceNumber> Number, Option<FrameTiming> Timing, Seq<FileReceipt> Files = default);

public sealed record TakeProgress(Guid Take, Seq<ShotReceipt> Receipts = default) {
    public Option<OutputAddress> Destination { get; init; }
    public Option<StagedShot> Pending { get; init; }
    public Option<OutputVersion> Version { get; init; }
    public int Attempts { get; init; }
    public Option<string> PriorFailure { get; init; }
    public Option<NodaTime.Instant> FinishedAt { get; init; }
    public Option<NodaTime.Instant> SkippedAt { get; init; }

    [JsonIgnore] public Option<string> Skipped => SkippedAt.Bind(_ => PriorFailure);
    [JsonIgnore] public Seq<Option<FrameTiming>> Frames => Receipts.Map(static row => row.Timing);
    [JsonIgnore] public Seq<SequenceNumber> CompletedPositions => Receipts.Map(static row => row.Number.IfNone(SequenceNumber.MinValue));
    [JsonIgnore] public Option<SequenceNumber> Last => CompletedPositions.Last;

    internal bool Finished(Seq<RenderMoment> shots) => SkippedAt.IsSome || Receipts.Count == shots.Count;

    internal HashSet<Option<SequenceNumber>> Completed => toHashSet(Receipts.Map(static row => row.Number));
}

public sealed record BatchProgress(Seq<TakeProgress> Takes) {
    [JsonIgnore] public HashMap<Guid, TakeProgress> ByTake => toHashMap(Takes.Map(static take => (take.Take, take)));

    public long Completed => Takes.Sum(static take => (long)take.Receipts.Count);
}

public closed record BatchEvent {
    public sealed record Rendering(int Take, RenderMoment Moment) : BatchEvent;
    public sealed record Saved(int Take, RenderMoment Moment, FrameTiming Timing, Seq<FilePath> Files) : BatchEvent {
        public Option<StagedShot> Receipt { get; init; }
    }
    public sealed record Deferred(int Take, RenderMoment Moment, Error Reason) : BatchEvent;
    public sealed record Skipped(int Take, RenderMoment Moment, Error Reason) : BatchEvent;
    public sealed record Progressed(BatchProgress Progress) : BatchEvent;
}

public closed record TakeFailure {
    public sealed record Stop : TakeFailure;
    public sealed record Skip : TakeFailure;

    public sealed record Last : TakeFailure {
        public Last() => Retries = 1;
    }

    [Range(0, int.MaxValue)] public int Retries { get; init; }
}

public sealed record RenderBatch(Seq<RenderTake> Takes) {
    public required TimeProvider Clock { get; init; }
    public TakeFailure Failure { get; init; } = new TakeFailure.Stop();
    public long Frames => Takes.Sum(static take => (long)take.Shots.Count);

    // --- [RUNS]

    public IO<BatchProgress> Run(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, Option<BatchProgress> resumed = default)
        => IO.lift(Resume(resumed.Map(static state => state.Takes).IfNone([]))).Bind(progress =>
            Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false),
                Monad.recur<IO, Pass, BatchProgress>(new(progress, toSeq(Range(0, Takes.Count))), pass => pass.Order.IsEmpty
                    ? IO.pure(Next.Done<Pass, BatchProgress>(pass.Progress))
                    : Taken(doc, report, pass).Map(Next.Loop<Pass, BatchProgress>)).As()));

    private Fin<BatchProgress> Resume(Seq<TakeProgress> prior) {
        HashMap<Guid, TakeProgress> saved = toHashMap(prior.Map(static row => (row.Take, row)));
        HashSet<Guid> ids = toHashSet(Takes.Map(static take => take.Id));
        return from unique in Fault.Unless(ids.Count == Takes.Count && saved.Count == prior.Count && prior.ForAll(row => row.Pending.IsNone || ids.Contains(row.Take)),
                   RhinoReason.Mismatched, ids)
               from resumed in Calls.Each(Takes, (take, index) => {
                   Seq<RenderMoment> shots = take.Shots;
                   TakeProgress held = saved.Find(take.Id).IfNone(() => new TakeProgress(take.Id));
                   HashSet<Option<SequenceNumber>> completed = held.Completed;
                   return from ordered in Fault.Unless(shots.Count is 1 || (shots.ForAll(static shot => shot.Number.IsSome)
                              && shots.Zip(shots.Tail).ForAll(static pair => pair.First.Position < pair.Second.Position)), RhinoReason.Invalid, take.Id, index)
                          from matched in Fault.Unless(completed.Count == held.Receipts.Count && completed.IsSubsetOf(shots.Map(static shot => shot.Number))
                              && held.Pending.ForAll(pending => held.SkippedAt.IsNone && held.Destination.IsSome && take.Output.Exists(output => output.Mode == pending.Mode)
                                  && !completed.Contains(pending.Number) && shots.Exists(shot => shot.Number == pending.Number)), RhinoReason.Mismatched, held, index)
                          select held;
               })
               select new BatchProgress(resumed);
    }

    private sealed record Pass(BatchProgress Progress, Seq<int> Order, int Retry = 0) {
        internal int Index => Order[0];
        internal BatchProgress Placed(TakeProgress next) => new([.. Progress.Takes.Take(Index), next, .. Progress.Takes.Skip(Index + 1)]);
        internal Pass Finished(TakeProgress next) => new(Placed(next), Order.Tail);
    }

    private IO<Pass> Taken(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, Pass pass) {
        int index = pass.Index;
        RenderTake take = Takes[index];
        Seq<RenderMoment> shots = take.Shots;
        TakeProgress start = pass.Progress.Takes[index];
        return start.Finished(shots) ? IO.pure(pass with { Order = pass.Order.Tail }) :
            IO.lift(() => new TakeJournal(start with { Attempts = checked(start.Attempts + 1), FinishedAt = None }, Record))
                .Bind(current => Process(current).Map(pass.Finished)
                    | @catch(error => current.CanRetry && !error.Is(Errors.Cancelled) && !error.IsCancellation && !StorageReason.Fenced.IsCauseOf(error),
                        error => current.Read.Bind(held => Recovered(current, held).Bind(next => next.Receipts.Count > held.Receipts.Count
                            ? IO.pure(new Pass(pass.Placed(next), pass.Order))
                            : Failed(next with { PriorFailure = Some(error.Message) }, error)))));

        IO<Unit> Record(TakeProgress state) => report(new BatchEvent.Progressed(pass.Placed(state)));

        IO<TakeProgress> Process(TakeJournal current)
            => from initial in current.Read
               from destination in take.Output.Traverse(output => initial.Destination.Match(Some: IO.pure, None: () => output.Address(doc))).As()
               from restored in Recovered(current, initial)
               let completed = restored.Completed
               from done in shots.Zip(Option<CameraView>.None.Cons(shots.Map(static moment => moment.Camera))).FoldM(restored, (state, shot) =>
                   completed.Contains(shot.First.Number) ? IO.pure(state) : Produced(current, destination, shot.First, shot.Second))
               select done;

        IO<TakeProgress> Produced(TakeJournal current, Option<OutputAddress> destination, RenderMoment moment, Option<CameraView> previous)
            => (take.RecoverFiles?.Invoke(moment) ?? IO.pure(Option<Seq<StagedFile>>.None)).Bind(recovered => recovered.Match(
                Some: files => Republished(take, moment, destination, files, current),
                None: () => Rendered(doc, report, index, take, moment, previous, destination, current)));

        IO<TakeProgress> Recovered(TakeJournal current, TakeProgress held)
            => (from place in held.Destination
                from pending in held.Pending
                select pending.Recover(place.Folder, Clock).Bind(committed =>
                    current.Checkpoint(committed.Match(
                        Some: files => Advanced(take, held, pending.Number, None, files),
                        None: () => held with { Pending = None })))).IfNone(() => IO.pure(held));

        IO<Pass> Failed(TakeProgress held, Error error) {
            int retry = held.Receipts.Count == start.Receipts.Count ? pass.Retry : 0;
            HashSet<Option<SequenceNumber>> completed = held.Completed;
            return shots.Find(moment => !completed.Contains(moment.Number)).Match(
                Some: moment => Failure switch {
                    TakeFailure.Last when held.Attempts <= Failure.Retries =>
                        Recorded(new BatchEvent.Deferred(index, moment, error), held, pass.Order.Tail.Add(index)),
                    TakeFailure.Stop or TakeFailure.Skip when retry < Failure.Retries => IO.pure(new Pass(pass.Placed(held), pass.Order, retry + 1)),
                    TakeFailure.Stop => IO.fail<Pass>(error),
                    TakeFailure.Last or TakeFailure.Skip => Recorded(new BatchEvent.Skipped(index, moment, error),
                        held with { SkippedAt = Some(Clock.GetCurrentInstant()) }, pass.Order.Tail),
                },
                None: () => IO.fail<Pass>(error));
        }

        IO<Pass> Recorded(BatchEvent notice, TakeProgress next, Seq<int> order) {
            BatchProgress progress = pass.Placed(next);
            return report(notice).Bind(_ => report(new BatchEvent.Progressed(progress))).Map(new Pass(progress, order));
        }
    }

    private IO<TakeProgress> Republished(RenderTake take, RenderMoment moment, Option<OutputAddress> destination,
        Seq<StagedFile> files, TakeJournal current)
        => from publication in (from output in take.Output
                                from place in destination
                                select Published(output, place, moment, files, current))
                       .IfNone(static () => IO.pure((Files: Seq<FilePath>(), Receipt: Option<StagedShot>.None)))
           from held in current.Read
           from advanced in current.Checkpoint(Advanced(take, held, moment.Number, None,
               publication.Receipt.Map(static shot => shot.Manifest.Receipts).IfNone([])))
           select advanced;

    private IO<TakeProgress> Rendered(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, int index, RenderTake take, RenderMoment moment, Option<CameraView> previous,
        Option<OutputAddress> destination, TakeJournal current)
        => from opened in IO.lift(Clock.GetTimestamp)
           from announced in report(new BatchEvent.Rendering(index, moment))
           from started in IO.lift(Clock.GetTimestamp)
           let job = take.Job.ForMoment(moment, previous)
           from shot in job.Run(doc, session =>
               from rendered in IO.lift(Clock.GetTimestamp)
               from frame in TakeFrame.Read(doc, job, moment, session)
               from files in take.Files(frame)
               from publication in (from output in take.Output
                                    from place in destination
                                    select Published(output, place, moment, files, current))
                       .IfNone(static () => IO.pure((Files: Seq<FilePath>(), Receipt: Option<StagedShot>.None)))
               from committed in IO.lift(Clock.GetTimestamp)
               select (Rendered: rendered, Committed: committed, publication.Files, publication.Receipt))
           let timing = new FrameTiming(Elapsed(opened, started), Elapsed(started, shot.Rendered), Elapsed(shot.Rendered, shot.Committed))
           from held in current.Read
           let next = Advanced(take, held, moment.Number, Some(timing), shot.Receipt.Map(static published => published.Manifest.Receipts).IfNone([]))
           from advanced in current.Checkpoint(next, () => report(new BatchEvent.Saved(index, moment, timing, shot.Files) { Receipt = shot.Receipt }))
           select advanced;

    private IO<(Seq<FilePath> Files, Option<StagedShot> Receipt)> Published(FileOutput output, OutputAddress place, RenderMoment moment, Seq<StagedFile> files, TakeJournal current)
        => from held in current.Read
           let pinned = held.Version.Fold(output, static (target, version) => target with { Version = new OutputVersioning.Pinned(version) })
           from published in StagedFile.Publish(pinned, place, files, moment.Number,
               journal: Some<(TimeProvider, Func<StagedShot, Option<OutputVersion>, IO<Unit>>)>(
                   (Clock, (shot, version) => current.Checkpoint(held with { Destination = Some(place), Pending = Some(shot), Version = version || held.Version }).Map(unit))))
           select (Files: published.Files.Map(static row => row.Path).Strict(), published.Receipt);

    // --- [PROGRESS]

    private sealed class TakeJournal(TakeProgress opening, Func<TakeProgress, IO<Unit>> report) {
        private readonly Atom<(TakeProgress Held, bool Retryable)> _progress = Atom((opening, opening.Pending.IsNone));

        internal IO<TakeProgress> Read => _progress.ValueIO.Map(static state => state.Held);
        internal bool CanRetry => _progress.Value.Retryable;

        internal IO<TakeProgress> Checkpoint(TakeProgress next, Func<IO<Unit>>? saved = null)
            => _progress.SwapIO(_ => (next, false)).Bind(_ => report(next)).Bind(_ => saved?.Invoke() ?? unitIO)
                .Bind(_ => _progress.SwapIO(_ => (next, next.Pending.ForAll(static shot => shot.Manifest.State is StageState.Prepared)))).Map(next);
    }

    private TakeProgress Advanced(RenderTake take, TakeProgress held, Option<SequenceNumber> number, Option<FrameTiming> timing, Seq<FileReceipt> files)
        => held with {
            Receipts = held.Receipts.Add(new ShotReceipt(number, timing, files)),
            Pending = None,
            FinishedAt = held.Receipts.Count + 1 == take.Shots.Count ? Some(Clock.GetCurrentInstant()) : None,
        };

    private NodaTime.Duration Elapsed(long start, long end) => NodaTime.Duration.FromTimeSpan(Clock.GetElapsedTime(start, end));
}
