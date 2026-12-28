using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Text.Json.Serialization;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record JobFrame(Option<SequenceNumber> Number, Option<NodaTime.Duration> Time) {
    public Seq<Step<RenderSettings>> Settings { get; init; }
    public Option<CameraView> Camera { get; init; }

    internal SequenceNumber Position => Number.IfNone(SequenceNumber.MinValue);

    public static Fin<Seq<JobFrame>> Of(SunWindow window, double frameRate = 24d, Seq<Step<Sun>> site = default)
        => window.Frames.Map((local, index) => Numbered(index, frameRate).Map(frame => frame with {
            Settings = [RenderSettingsSource.Part(static settings => settings.Sun, SunSite.Shining(local, site))],
        })).Traverse(identity).As();

    public static IO<Seq<JobFrame>> Of(RhinoDoc doc, AnimationSequence sequence, double frameRate = 24d, Option<CameraView> opening = default)
        => sequence.Kind switch {
            AnimationKind.Sun { Place: var place, North: var north, Window: var window } => IO.lift(Of(window, frameRate, [SunSite.Located(place, north)])),
            AnimationKind.Orbit or AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough or AnimationKind.Keyframes =>
                sequence.Resolve(doc, opening).Bind(track => IO.lift(Of(track, frameRate))),
        };

    public static Fin<Seq<JobFrame>> Of(CameraTrack track, double frameRate = 24d)
        => toSeq(Enumerable.Range(0, track.Count)).Traverse(index => At(track, index, frameRate)).As();

    public static Fin<JobFrame> At(CameraTrack track, int index, double frameRate)
        => from frame in Numbered(index, frameRate)
           from camera in track.Frame(index)
           select frame with { Camera = Some(camera) };

    private static Fin<JobFrame> Numbered(int index, double frameRate)
        => from rate in Fault.Unless(frameRate is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, frameRate)
           from number in SequenceNumber.From(index)
           let seconds = index / frameRate
           from bounded in Fault.Unless(seconds <= NodaTime.Duration.MaxValue.TotalSeconds, RhinoReason.OutOfRange, (index, frameRate))
           select new JobFrame(Some(number), Some(NodaTime.Duration.FromSeconds(seconds)));
}

public sealed record StagedFile(Seq<NamePart> Parts, FileExtension Extension, Func<FilePath, IO<Unit>> Write) {
    internal static NamePart Publication { get; } = NamePart.Create(nameof(RenderBatch));

    public static IO<(Seq<(OutputName Name, FilePath Path)> Files, Option<StagedFrame> Receipt)> Publish(
        FileOutput output, OutputAddress place, Seq<StagedFile> files, Option<SequenceNumber> number = default, bool scopeParts = false,
        Option<(TimeProvider Clock, Func<StagedFrame, Option<OutputVersion>, IO<Unit>> Save)> journal = default) {
        Seq<OutputName> names = files.Map(file => scopeParts
            ? new OutputName(output.Scope + file.Parts, output.Version, [], number, file.Extension)
            : new OutputName(output.Scope, output.Version, file.Parts, number, file.Extension));
        return files.IsEmpty ? IO.pure((Seq<(OutputName, FilePath)>(), Option<StagedFrame>.None)) :
            output.Reserve(place, Publication, names, planned =>
                journal.Match(
                    Some: held => Recorded(planned, held.Clock, held.Save).Map(Some),
                    None: () => FilePublication.Together(planned.Zip(files).Map<(FilePath Target, BlobSource Source)>(static row =>
                        (row.First.Path, new BlobSource.PathWriter(row.Second.Write, Some(row.Second.Extension)))), output.Mode)
                        .Map(Option<StagedFrame>.None))
                .Map(receipt => (planned, receipt)));

        IO<StagedFrame> Recorded(Seq<(OutputName Name, FilePath Path)> planned, TimeProvider clock, Func<StagedFrame, Option<OutputVersion>, IO<Unit>> save) {
            Option<OutputVersion> version = planned.Map(static row => row.Name.Version).Distinct() is [OutputVersioning.Pinned pinned] ? Some(pinned.Version) : None;
            return new FolderAddress(place.Folder, Owner: FolderOwner.Caller).Use(IO.lift(clock.GetCurrentInstant), store =>
                StagedSet.PublishFiles(store, place.Folder, Guid.CreateVersion7(), Publication.To(),
                    planned.Zip(files).Map(static pair => (pair.First.Path, pair.Second.Write)),
                    manifest => save(new StagedFrame(number, output.Mode, manifest), version), Condition(output.Mode)))
                .Map(committed => new StagedFrame(number, output.Mode, committed));
        }
    }

    internal static Option<Precondition> Condition(FileWriteMode mode)
        => mode switch {
            FileWriteMode.CreateNew => Some<Precondition>(new Precondition.Absent()),
            FileWriteMode.Overwrite => None,
        };
}

public sealed record BatchJob(Guid Id, RenderJob Job, Option<FileOutput> Output, Func<JobFrame, RenderedView, IO<Seq<StagedFile>>> Files) {
    public Seq<JobFrame> Frames { get; init; }

    public Option<FolderPath> Kept { get; init; }

    public Func<JobFrame, IO<Option<Seq<StagedFile>>>>? RecoverFiles { get; init; }

    internal Seq<JobFrame> Planned => Frames.IsEmpty ? [new JobFrame(None, None)] : Frames;

    internal Fin<Option<FolderPath>> Tiles(JobFrame frame)
        => Kept.Traverse(folder => NamePart.From(frame.Position.To().ToString(CultureInfo.InvariantCulture)).Bind(name => folder.Subfolder([name]))).As();
}

public sealed record FrameTiming(NodaTime.Duration Setup, NodaTime.Duration Render, NodaTime.Duration Save);

public sealed record StagedFrame(Option<SequenceNumber> Number, FileWriteMode Mode, StageManifest Manifest) {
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

public sealed record FrameReceipt(Option<SequenceNumber> Number, Option<FrameTiming> Timing, Seq<FileReceipt> Files = default);

public sealed record JobProgress(Guid Job, Seq<FrameReceipt> Receipts = default) {
    public Option<OutputAddress> Destination { get; init; }
    public Option<StagedFrame> Pending { get; init; }
    public Option<OutputVersion> Version { get; init; }
    public int Attempts { get; init; }
    public Option<string> PriorFailure { get; init; }
    public Option<NodaTime.Instant> FinishedAt { get; init; }
    public Option<NodaTime.Instant> SkippedAt { get; init; }

    [JsonIgnore] public Option<string> Skipped => SkippedAt.Bind(_ => PriorFailure);
    [JsonIgnore] public Seq<Option<FrameTiming>> Frames => Receipts.Map(static row => row.Timing);
    [JsonIgnore] public Seq<SequenceNumber> CompletedPositions => Receipts.Map(static row => row.Number.IfNone(SequenceNumber.MinValue));
    [JsonIgnore] public Option<SequenceNumber> Last => CompletedPositions.Last;

    internal bool Finished(Seq<JobFrame> frames) => SkippedAt.IsSome || Receipts.Count == frames.Count;

    internal HashSet<Option<SequenceNumber>> Completed => toHashSet(Receipts.Map(static row => row.Number));
}

public sealed record BatchProgress(Seq<JobProgress> Jobs) {
    [JsonIgnore] public HashMap<Guid, JobProgress> ByJob => toHashMap(Jobs.Map(static job => (job.Job, job)));

    public long Completed => Jobs.Sum(static job => (long)job.Receipts.Count);
}

public closed record BatchEvent {
    public sealed record Rendering(int Job, JobFrame Frame) : BatchEvent;
    public sealed record Saved(int Job, JobFrame Frame, FrameTiming Timing, Seq<FilePath> Files) : BatchEvent {
        public Option<StagedFrame> Receipt { get; init; }
    }
    public sealed record Deferred(int Job, JobFrame Frame, Error Reason) : BatchEvent;
    public sealed record Skipped(int Job, JobFrame Frame, Error Reason) : BatchEvent;
    public sealed record Progressed(BatchProgress Progress) : BatchEvent;
}

public closed record JobFailure {
    public sealed record Stop : JobFailure;
    public sealed record Skip : JobFailure;

    public sealed record Last : JobFailure {
        public Last() => Retries = 1;
    }

    [Range(0, int.MaxValue)] public int Retries { get; init; }
}

public sealed record RenderBatch(Seq<BatchJob> Jobs) {
    public required TimeProvider Clock { get; init; }
    public JobFailure Failure { get; init; } = new JobFailure.Stop();
    public long Frames => Jobs.Sum(static job => (long)job.Planned.Count);

    // --- [RUNS]

    public IO<BatchProgress> Run(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, Option<BatchProgress> resumed = default)
        => IO.lift(Resume(resumed.Map(static state => state.Jobs).IfNone([]))).Bind(progress =>
            Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false),
                Monad.recur<IO, Pass, BatchProgress>(new(progress, toSeq(Range(0, Jobs.Count))), pass => pass.Order.IsEmpty
                    ? IO.pure(Next.Done<Pass, BatchProgress>(pass.Progress))
                    : Taken(doc, report, pass).Map(Next.Loop<Pass, BatchProgress>)).As()));

    private Fin<BatchProgress> Resume(Seq<JobProgress> prior) {
        HashMap<Guid, JobProgress> saved = toHashMap(prior.Map(static row => (row.Job, row)));
        HashSet<Guid> ids = toHashSet(Jobs.Map(static job => job.Id));
        return from unique in Fault.Unless(ids.Count == Jobs.Count && saved.Count == prior.Count && prior.ForAll(row => row.Pending.IsNone || ids.Contains(row.Job)),
                   RhinoReason.Mismatched, ids)
               from resumed in Calls.Each(Jobs, (job, index) => {
                   Seq<JobFrame> frames = job.Planned;
                   JobProgress held = saved.Find(job.Id).IfNone(() => new JobProgress(job.Id));
                   HashSet<Option<SequenceNumber>> completed = held.Completed;
                   return from ordered in Fault.Unless(frames.Count is 1 || (frames.ForAll(static frame => frame.Number.IsSome)
                              && frames.Zip(frames.Tail).ForAll(static pair => pair.First.Position < pair.Second.Position)), RhinoReason.Invalid, job.Id, index)
                          from matched in Fault.Unless(completed.Count == held.Receipts.Count && completed.IsSubsetOf(frames.Map(static frame => frame.Number))
                              && held.Pending.ForAll(pending => held.SkippedAt.IsNone && held.Destination.IsSome && job.Output.Exists(output => output.Mode == pending.Mode)
                                  && !completed.Contains(pending.Number) && frames.Exists(frame => frame.Number == pending.Number)), RhinoReason.Mismatched, held, index)
                          select held;
               })
               select new BatchProgress(resumed);
    }

    private sealed record Pass(BatchProgress Progress, Seq<int> Order, int Retry = 0) {
        internal int Index => Order[0];
        internal BatchProgress Placed(JobProgress next) => new([.. Progress.Jobs.Take(Index), next, .. Progress.Jobs.Skip(Index + 1)]);
        internal Pass Finished(JobProgress next) => new(Placed(next), Order.Tail);
    }

    private IO<Pass> Taken(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, Pass pass) {
        int index = pass.Index;
        BatchJob job = Jobs[index];
        Seq<JobFrame> frames = job.Planned;
        JobProgress start = pass.Progress.Jobs[index];
        return start.Finished(frames) ? IO.pure(pass with { Order = pass.Order.Tail }) :
            IO.lift(() => new JobJournal(start with { Attempts = checked(start.Attempts + 1), FinishedAt = None }, Record))
                .Bind(current => Process(current).Map(pass.Finished)
                    | @catch(error => current.CanRetry && !error.Is(Errors.Cancelled) && !error.IsCancellation && !StorageReason.Fenced.IsCauseOf(error),
                        error => current.Read.Bind(held => Recovered(current, held).Bind(next => next.Receipts.Count > held.Receipts.Count
                            ? IO.pure(new Pass(pass.Placed(next), pass.Order))
                            : Failed(next with { PriorFailure = Some(error.Message) }, error)))));

        IO<Unit> Record(JobProgress state) => report(new BatchEvent.Progressed(pass.Placed(state)));

        IO<JobProgress> Process(JobJournal current)
            => from initial in current.Read
               from destination in job.Output.Traverse(output => initial.Destination.Match(Some: IO.pure, None: () => output.Address(doc))).As()
               from restored in Recovered(current, initial)
               let completed = restored.Completed
               from done in frames.Zip(Option<CameraView>.None.Cons(frames.Map(static frame => frame.Camera))).FoldM(restored, (state, pair) =>
                   completed.Contains(pair.First.Number) ? IO.pure(state) : Produced(current, destination, pair.First, pair.Second))
               select done;

        IO<JobProgress> Produced(JobJournal current, Option<OutputAddress> destination, JobFrame frame, Option<CameraView> previous)
            => (job.RecoverFiles?.Invoke(frame) ?? IO.pure(Option<Seq<StagedFile>>.None)).Bind(recovered => recovered.Match(
                Some: files => Republished(job, frame, destination, files, current),
                None: () => Rendered(doc, report, index, job, frame, previous, destination, current)))
                .Bind(state => Cleared(frame).Map(_ => state));

        IO<Unit> Cleared(JobFrame frame)
            => IO.lift(() => job.Tiles(frame).Map(static kept => kept.Map(static folder => folder.To()).Filter(Directory.Exists).Iter(static folder => Directory.Delete(folder, recursive: true))))
                | @catch(static error => IO.lift(() => Session.Failed(error)));

        IO<JobProgress> Recovered(JobJournal current, JobProgress held)
            => (from place in held.Destination
                from pending in held.Pending
                select pending.Recover(place.Folder, Clock).Bind(committed =>
                    current.Checkpoint(committed.Match(
                        Some: files => Advanced(job, held, pending.Number, None, files),
                        None: () => held with { Pending = None })))).IfNone(() => IO.pure(held));

        IO<Pass> Failed(JobProgress held, Error error) {
            int retry = held.Receipts.Count == start.Receipts.Count ? pass.Retry : 0;
            HashSet<Option<SequenceNumber>> completed = held.Completed;
            return frames.Find(frame => !completed.Contains(frame.Number)).Match(
                Some: frame => Failure switch {
                    JobFailure.Last when held.Attempts <= Failure.Retries =>
                        Recorded(new BatchEvent.Deferred(index, frame, error), held, pass.Order.Tail.Add(index)),
                    JobFailure.Stop or JobFailure.Skip when retry < Failure.Retries => IO.pure(new Pass(pass.Placed(held), pass.Order, retry + 1)),
                    JobFailure.Stop => IO.fail<Pass>(error),
                    JobFailure.Last or JobFailure.Skip => Recorded(new BatchEvent.Skipped(index, frame, error),
                        held with { SkippedAt = Some(Clock.GetCurrentInstant()) }, pass.Order.Tail),
                },
                None: () => IO.fail<Pass>(error));
        }

        IO<Pass> Recorded(BatchEvent notice, JobProgress next, Seq<int> order) {
            BatchProgress progress = pass.Placed(next);
            return report(notice).Bind(_ => report(new BatchEvent.Progressed(progress))).Map(new Pass(progress, order));
        }
    }

    private IO<JobProgress> Republished(BatchJob job, JobFrame frame, Option<OutputAddress> destination,
        Seq<StagedFile> files, JobJournal current)
        => from publication in (from output in job.Output
                                from place in destination
                                select Published(output, place, frame, files, current))
                       .IfNone(static () => IO.pure((Files: Seq<FilePath>(), Receipt: Option<StagedFrame>.None)))
           from held in current.Read
           from advanced in current.Checkpoint(Advanced(job, held, frame.Number, None,
               publication.Receipt.Map(static staged => staged.Manifest.Receipts).IfNone([])))
           select advanced;

    private IO<JobProgress> Rendered(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, int index, BatchJob job, JobFrame frame, Option<CameraView> previous,
        Option<OutputAddress> destination, JobJournal current)
        => from opened in IO.lift(Clock.GetTimestamp)
           from announced in report(new BatchEvent.Rendering(index, frame))
           from started in IO.lift(Clock.GetTimestamp)
           from kept in IO.lift(job.Tiles(frame))
           from saved in job.Job.At(frame, previous).Render(doc, view =>
               from rendered in IO.lift(Clock.GetTimestamp)
               from files in job.Files(frame, view)
               from publication in (from output in job.Output
                                    from place in destination
                                    select Published(output, place, frame, files, current))
                       .IfNone(static () => IO.pure((Files: Seq<FilePath>(), Receipt: Option<StagedFrame>.None)))
               from committed in IO.lift(Clock.GetTimestamp)
               select (Rendered: rendered, Committed: committed, publication.Files, publication.Receipt), kept)
           let timing = new FrameTiming(Elapsed(opened, started), Elapsed(started, saved.Rendered), Elapsed(saved.Rendered, saved.Committed))
           from held in current.Read
           let next = Advanced(job, held, frame.Number, Some(timing), saved.Receipt.Map(static published => published.Manifest.Receipts).IfNone([]))
           from advanced in current.Checkpoint(next, () => report(new BatchEvent.Saved(index, frame, timing, saved.Files) { Receipt = saved.Receipt }))
           select advanced;

    private IO<(Seq<FilePath> Files, Option<StagedFrame> Receipt)> Published(FileOutput output, OutputAddress place, JobFrame frame, Seq<StagedFile> files, JobJournal current)
        => from held in current.Read
           let pinned = held.Version.Fold(output, static (target, version) => target with { Version = new OutputVersioning.Pinned(version) })
           from published in StagedFile.Publish(pinned, place, files, frame.Number,
               journal: Some<(TimeProvider, Func<StagedFrame, Option<OutputVersion>, IO<Unit>>)>(
                   (Clock, (staged, version) => current.Checkpoint(held with { Destination = Some(place), Pending = Some(staged), Version = version || held.Version }).Map(unit))))
           select (Files: published.Files.Map(static row => row.Path).Strict(), published.Receipt);

    // --- [PROGRESS]

    private sealed class JobJournal(JobProgress opening, Func<JobProgress, IO<Unit>> report) {
        private readonly Atom<(JobProgress Held, bool Retryable)> _progress = Atom((opening, opening.Pending.IsNone));

        internal IO<JobProgress> Read => _progress.ValueIO.Map(static state => state.Held);
        internal bool CanRetry => _progress.Value.Retryable;

        internal IO<JobProgress> Checkpoint(JobProgress next, Func<IO<Unit>>? saved = null)
            => _progress.SwapIO(_ => (next, false)).Bind(_ => report(next)).Bind(_ => saved?.Invoke() ?? unitIO)
                .Bind(_ => _progress.SwapIO(_ => (next, next.Pending.ForAll(static staged => staged.Manifest.State is StageState.Prepared)))).Map(next);
    }

    private JobProgress Advanced(BatchJob job, JobProgress held, Option<SequenceNumber> number, Option<FrameTiming> timing, Seq<FileReceipt> files)
        => held with {
            Receipts = held.Receipts.Add(new FrameReceipt(number, timing, files)),
            Pending = None,
            FinishedAt = held.Receipts.Count + 1 == job.Planned.Count ? Some(Clock.GetCurrentInstant()) : None,
        };

    private NodaTime.Duration Elapsed(long start, long end) => NodaTime.Duration.FromTimeSpan(Clock.GetElapsedTime(start, end));
}
