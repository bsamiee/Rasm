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
        => Fault.Unless(frameRate > 0d, RhinoReason.OutOfRange, frameRate)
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
        => from rate in IO.lift(Fault.Unless(frameRate > 0d, RhinoReason.OutOfRange, frameRate))
           from lens in new CameraSource.Port(new ViewportTarget.Named(sequence.ViewportName)).Read(doc)
           from rows in pairs
           from moments in IO.lift(rows
               .Map((pair, index) => (Pair: pair, Index: index))
               .Traverse(row =>
                   from moment in Numbered(row.Index, frameRate)
                   let right = Vector3d.CrossProduct(row.Pair.Second - row.Pair.First, Vector3d.ZAxis)
                   let frame = new Plane(row.Pair.First, right, Vector3d.CrossProduct(right, row.Pair.Second - row.Pair.First))
                   from aimed in Fault.Unless(frame.IsValid, RhinoReason.Invalid, row.Pair, row.Index)
                   select moment with { Camera = Some(lens with { Pose = new CameraPose(frame, row.Pair.Second, lens.Pose.Lens) }) })
               .As())
           select moments;

    private static IO<Seq<Point3d>> Divided(RhinoDoc doc, AnimationPath path, int count)
        => (path switch {
            AnimationPath.FromCurve { CurveId: var id } => IO.lift(() => Conversions.Required(Optional(doc.Objects.FindId(id)).Bind(static held => Optional(held.Geometry as Curve)), subject: id)),
            AnimationPath.FromPoints { Points: var points } => use(() => (Curve)new PolylineCurve(points)),
        })
            .Bind(curve => IO.lift(() => Conversions.Required(curve.DivideByCount(curve.IsClosed switch { true => count, false => count - 1 }, includeEnds: true), subject: (path, count))
                .Map(parameters => toSeq(parameters).Map(curve.PointAt).Strict())))
            .Bracket();

    private static Fin<RenderMoment> Numbered(int index, double frameRate)
        => SequenceNumber.From(index).Map(number => new RenderMoment(Some(number), Some(NodaTime.Duration.FromSeconds(index / frameRate))));
}

public sealed record StagedFile(Seq<NamePart> Parts, FileExtension Extension, Func<FilePath, IO<Unit>> Write);

public sealed record TakeFrame(RhinoDoc Document, RenderMoment Moment, RenderSession Session, CameraView Camera);

public sealed record RenderTake(RenderJob Job, FileOutput Output, Func<TakeFrame, IO<IterableNE<StagedFile>>> Files) {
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

    public Option<string> Skipped { get; init; }

    internal bool Holds(RenderMoment moment) => Skipped.IsSome || Last.Exists(last => moment.Position <= last);
}

public sealed record BatchProgress(Seq<TakeProgress> Takes) {
    public long Completed => Takes.Sum(static take => (long)take.Frames.Count);
}

public closed record BatchEvent {
    public sealed record Rendering(int Take, RenderMoment Moment) : BatchEvent;

    public sealed record Saved(int Take, RenderMoment Moment, FrameTiming Timing, Seq<FilePath> Files) : BatchEvent;

    public sealed record Skipped(int Take, RenderMoment Moment, Error Reason) : BatchEvent;

    public sealed record Progressed(BatchProgress Progress) : BatchEvent;
}

public closed record TakeFailure {
    public sealed record Stop : TakeFailure;

    public sealed record Skip : TakeFailure;

    [Range(0, int.MaxValue)] public int Retries { get; init; }

    internal IO<T> Within<T>(IO<T> take, Func<Error, IO<T>> skipped)
        => this switch {
            Stop => Retried(take),
            Skip => Retried(take) | @catch(Recoverable, skipped),
        };

    private IO<T> Retried<T>(IO<T> take) => take.RetryWhile(Schedule.recurs(Retries), Recoverable);

    private static bool Recoverable(Error error) => !error.Is(Errors.Cancelled) && !DataReason.Fenced.IsCauseOf(error);
}

public sealed record RenderBatch(Seq<RenderTake> Takes) {
    private const string StagePrefix = nameof(RenderBatch);

    public required TimeProvider Clock { get; init; }

    public TakeFailure Failure { get; init; } = new TakeFailure.Stop();

    public long Frames => Takes.Sum(static take => (long)take.Shots.Count);

    // --- [RUNS]

    public IO<BatchProgress> Run(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, Option<BatchProgress> resumed = default)
        => Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false), Takes
            .Map((take, index) => (Take: take, Index: index))
            .FoldM(
                new BatchProgress(Takes.Map((_, index) => resumed.Bind(held => held.Takes.At(index)).IfNone(static () => new TakeProgress(None, [], None)))),
                (progress, row) => Taken(doc, report, progress, row.Index, row.Take)));

    private IO<BatchProgress> Taken(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, BatchProgress progress, int index, RenderTake take)
        => from folder in IO.lift(take.Output.Folder.Of(Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption())))
           from recovered in Staged(folder, static store => store.Run(StagedSet.Recover(StagePrefix, NodaTime.Duration.Zero)))
           from done in take.Shots.FoldM(Placed(progress, index, Resumed(take, progress.Takes[index])), (held, moment) => held.Takes[index].Holds(moment) switch {
               true => IO.pure(held),
               false => Failure.Within(Rendered(doc, report, held, index, take, folder, moment), reason => Skipped(report, held, index, moment, reason)),
           })
           select done;

    private IO<BatchProgress> Rendered(RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, BatchProgress progress, int index, RenderTake take, FolderPath folder, RenderMoment moment)
        => from opened in IO.lift(Clock.GetTimestamp)
           from announced in report(new BatchEvent.Rendering(index, moment))
           from shot in moment.Camera.Fold(
               from started in IO.lift(Clock.GetTimestamp)
               from saved in (take.Job with { Settings = take.Job.Settings + moment.Settings, Time = moment.Time || take.Job.Time })
                   .Run(doc, session => Saved(doc, report, progress, index, take, folder, moment, session))
               select (Started: started, Saved: saved),
               (body, camera) => camera.Within(doc, take.Job.View.Map(static view => view.Target).IfNone(static () => new ViewportTarget.Active()), body))
           let timing = new FrameTiming(Elapsed(opened, shot.Started), Elapsed(shot.Started, shot.Saved.Rendered), Elapsed(shot.Saved.Rendered, shot.Saved.Committed))
           let held = progress.Takes[index]
           let next = Placed(progress, index, held with {
               Last = Some(moment.Position),
               Frames = held.Frames.Add(Some(timing)),
               Version = shot.Saved.Named.Head.Bind(static row => row.Name.Version switch {
                   OutputVersioning.Pinned { Version: var version } => Some(version),
                   OutputVersioning.Unversioned or OutputVersioning.Next => Option<OutputVersion>.None,
               }) || held.Version,
               Pending = None,
           })
           from saved in report(new BatchEvent.Saved(index, moment, timing, shot.Saved.Named.Map(static row => row.Path)))
           from progressed in report(new BatchEvent.Progressed(next))
           select next;

    private IO<(long Rendered, long Committed, Seq<(OutputName Name, FilePath Path)> Named)> Saved(
        RhinoDoc doc, Func<BatchEvent, IO<Unit>> report, BatchProgress progress, int index, RenderTake take, FolderPath folder, RenderMoment moment, RenderSession session)
        => from rendered in IO.lift(Clock.GetTimestamp)
           from camera in new CameraSource.Rendered(take.Job.View).Read(doc)
           from files in take.Files(new TakeFrame(doc, moment, session, camera))
           let listed = toSeq(files).Strict()
           let versioning = progress.Takes[index].Version.Map(static version => (OutputVersioning)new OutputVersioning.Pinned(version)).IfNone(take.Output.Version)
           from named in take.Output.Resolve(doc, listed.Map(file => new OutputName(take.Output.Scope, versioning, file.Parts, moment.Number, file.Extension)))
           from committed in Staged(folder, IO<long> (Store store) =>
               from prepared in store.Run(StagedSet.Prepare(Guid.NewGuid(), StagePrefix,
                   named.Map(row => (RelativeName: Path.GetFileName(row.Path.To()), DestinationKey: Path.GetRelativePath(folder.To(), row.Path.To())))))
               from written in listed.Zip(prepared.Entries).MapM(IO<Unit> ((StagedFile First, StageEntry Second) row) => IO.lift(FilePath.From(Path.Join(folder.To(), row.Second.StagedKey))).Bind(row.First.Write))
               from manifest in store.Run(prepared.Seal(DigestKind.Xxh128))
               from pending in report(new BatchEvent.Progressed(Placed(progress, index, progress.Takes[index] with { Pending = Some(manifest) })))
               from published in store.Run(manifest.Commit())
               from stamped in IO.lift(Clock.GetTimestamp)
               select stamped)
           select (Rendered: rendered, Committed: committed, Named: named);

    // --- [PROGRESS]

    private static TakeProgress Resumed(RenderTake take, TakeProgress held)
        => held.Pending
            .Bind(_ => take.Shots.Find(moment => !held.Holds(moment)))
            .Map(moment => held with { Last = Some(moment.Position), Frames = held.Frames.Add(None) })
            .IfNone(held) with { Pending = None };

    private static IO<BatchProgress> Skipped(Func<BatchEvent, IO<Unit>> report, BatchProgress progress, int index, RenderMoment moment, Error reason)
        => from told in report(new BatchEvent.Skipped(index, moment, reason))
           let next = Placed(progress, index, progress.Takes[index] with { Skipped = Some(reason.Message) })
           from progressed in report(new BatchEvent.Progressed(next))
           select next;

    private static BatchProgress Placed(BatchProgress progress, int index, TakeProgress next)
        => progress with { Takes = [.. progress.Takes.Take(index), next, .. progress.Takes.Skip(index + 1)] };

    private IO<T> Staged<T>(FolderPath folder, Func<Store, IO<T>> body) => new FolderAddress(folder).Use(IO.lift(Clock.GetCurrentInstant), body);

    private NodaTime.Duration Elapsed(long start, long end) => NodaTime.Duration.FromTimeSpan(Clock.GetElapsedTime(start, end));
}
