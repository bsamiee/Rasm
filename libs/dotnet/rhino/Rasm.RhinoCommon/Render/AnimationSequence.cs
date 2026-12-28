using System.ComponentModel;
using System.Text.Json.Serialization;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rhino;
using Rhino.DocObjects;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class AnimationQuality {
    public static readonly AnimationQuality Draft = new(nameof(Draft), "preview", renderFull: false, renderPreview: false);
    public static readonly AnimationQuality RenderedPreview = new(nameof(RenderedPreview), "full", renderFull: false, renderPreview: true);
    public static readonly AnimationQuality Rendered = new(nameof(Rendered), "full", renderFull: true, renderPreview: false);

    internal string CaptureMethod { get; }

    internal bool RenderFull { get; }

    internal bool RenderPreview { get; }

    internal static Fin<AnimationQuality> Read(AnimationProperties properties) {
        (bool full, bool preview) = (properties.RenderFull, properties.RenderPreview);
        return toSeq(Items).Find(quality => (quality.RenderFull, quality.RenderPreview) == (full, preview))
            .ToFin(Fault.Of(RhinoReason.Missing, (typeof(AnimationQuality), full, preview)));
    }
}

[method: JsonConstructor]
public sealed record CameraCue(Guid Occurrence, Guid View) {
    public CameraCue(Guid view) : this(Guid.NewGuid(), view) { }

    public Option<Easing> Departure { get; init; } = Some(Easing.Linear);

    public Option<double> Station { get; init; }

    internal CameraCue Indexed(int index)
        => this with { Occurrence = ContentKeys.Of(nameof(CameraCue), key => ContentKeys.Id(key, View).Integer(index)).Id };
}

public sealed record ScheduledCue(CameraCue Cue, int Frame) {
    [Description("First and last frame the cue can take between the cues beside it")]
    public required (int First, int Last) Between { get; init; }
}

[Description("A path a motion follows, and the motion with another one in its place")]
public sealed record MotionPath(CameraPath Path, bool Target, Func<CameraPath, AnimationKind> Replaced) {
    [Description("The path as it is drawn, without the ground it is walked on")]
    public CameraPath Drawn() => Under(Path);

    [Description("The motion along another drawn path, still walked on its ground")]
    public AnimationKind Redrawn(CameraPath drawn) => Replaced(Over(Path, drawn));

    private static CameraPath Under(CameraPath path) => path is CameraPath.AboveGround walk ? Under(walk.Plan) : path;

    private static CameraPath Over(CameraPath path, CameraPath drawn) => path is CameraPath.AboveGround walk ? walk with { Plan = Over(walk.Plan, drawn) } : drawn;
}

public closed record AnimationKind {
    public sealed record Orbit(Point3d Pivot, Vector3d Axis, [property: Unit(AngleUnit.Radian)] double Sweep) : AnimationKind;

    public sealed record Turntable(Seq<Point3d> Camera, Seq<Point3d> Target) : AnimationKind {
        public static Fin<Turntable> Around(Point3d eye, Point3d target, int frames, Option<Vector3d> axis = default)
            => from valid in Fault.Unless(frames > 0 && frames <= System.Array.MaxLength, RhinoReason.OutOfRange, frames)
               from rail in CameraRail.Around(eye, target, axis.IfNone(Vector3d.ZAxis), double.Tau)
               from eyes in toSeq(Range(0, frames)).Traverse(frame => rail.At((double)frame / frames)).As()
               select new Turntable(eyes.Strict(), toSeq(Enumerable.Repeat(target, frames)));
    }

    public sealed record CameraAndTarget(CameraPath Camera, CameraPath Target) : AnimationKind;

    public sealed record Flythrough(CameraPath Path) : AnimationKind {
        public Option<double> LookAhead { get; init; }

        public Option<CameraPath> RecordedTargets { get; init; }
    }

    public sealed record Keyframes(Seq<CameraCue> Cues) : AnimationKind {
        public Seq<CameraCue> Cues { get; init; } = Cues.Map(static (cue, index) =>
            Conversions.Present(cue.Occurrence).IsSome ? cue : cue.Indexed(index)).Strict();

        public CameraInterpolation Interpolation { get; init; }

        public Fin<Seq<ScheduledCue>> Schedule(int frames)
            => CameraTrack.Schedule(Cues.Map(static cue => cue.Station), frames).Map(placed => Cues.Map((cue, index) => new ScheduledCue(cue, placed[index]) {
                Between = (index > 0 ? placed[index - 1] + 1 : 0, index < placed.Count - 1 ? placed[index + 1] - 1 : frames - 1),
            }).Strict());

        [Description("Holds cues at the frames given, each kept between the cues beside it. The rest keep their timing")]
        public Fin<Keyframes> Placed(HashMap<Guid, int> at, int frames)
            => Schedule(frames).Map(schedule => this with {
                Cues = schedule.Map(held => at.Find(held.Cue.Occurrence).Filter(frame => frame != held.Frame).Map(frame => held.Cue with {
                    Station = Some(AnimationSequence.Share(int.Clamp(frame, held.Between.First, held.Between.Last), frames)),
                }).IfNone(held.Cue)).Strict(),
            });
    }

    public sealed record Sun(GeoCoordinate Place, Angle North, SunWindow Window) : AnimationKind;

    internal int LeastFrames
        => this switch {
            Keyframes keys => keys.Cues.Count,
            Orbit or Turntable or CameraAndTarget or Flythrough => 2,
            Sun => 1,
        };

    [Description("Paths the camera and what it looks at follow, the camera's first. None for a motion without drawn paths")]
    public Seq<MotionPath> Paths()
        => this switch {
            Flythrough flight => [new(flight.Path, Target: false, path => flight with { Path = path, RecordedTargets = None })],
            CameraAndTarget pair => [
                new(pair.Camera, Target: false, path => pair with { Camera = path }), new(pair.Target, Target: true, path => pair with { Target = path }),
            ],
            Orbit or Turntable or Keyframes or Sun => [],
        };

    internal static Fin<Option<AnimationKind>> Read(AnimationProperties held) {
        return held.CaptureType switch {
            AnimationProperties.CaptureTypes.None => Option<AnimationKind>.None,
            AnimationProperties.CaptureTypes.Turntable => (held.CameraPoints, held.TargetPoints) switch {
                ( { Length: > 0 } camera, { Length: > 0 } target) => Some<AnimationKind>(new Turntable(toSeq(camera), toSeq(target))),
                _ => Option<AnimationKind>.None,
            },
            AnimationProperties.CaptureTypes.Path =>
                from camera in Path(held.CameraPathId, held.CameraPoints)
                from target in Path(held.TargetPathId, held.TargetPoints)
                select (AnimationKind)new CameraAndTarget(camera, target),
            AnimationProperties.CaptureTypes.Flythrough =>
                Path(held.CameraPathId, held.CameraPoints).Map<AnimationKind>(path => new Flythrough(path) {
                    RecordedTargets = path is CameraPath.FromPoints { Timed: true } ? Path(Guid.Empty, held.TargetPoints) : None,
                }),
            AnimationProperties.CaptureTypes.DaySunStudy or AnimationProperties.CaptureTypes.SeasonalSunStudy =>
                SunWindow.Read(held).Bind(window => window.Traverse(sun => GeoCoordinate.From(held.Latitude, held.Longitude)
                    .Map(place => (AnimationKind)new Sun(place, Angle.FromDegrees(Quantities.Exact(held.NorthAngle)), sun))).As()),
        };

        static Option<CameraPath> Path(Guid curve, Point3d[] points)
            => Conversions.Present(curve).Map<CameraPath>(static id => new CameraPath.FromCurve(id))
                || (points is { Length: > 0 } ? Some<CameraPath>(new CameraPath.FromPoints(toSeq(points)) { Timed = true }) : None);
    }
}

public sealed record AnimationOutput(FolderPath Folder, FileExtension Extension, NamePart Name) {
    internal static Fin<Option<AnimationOutput>> Read(AnimationProperties held)
        => Conversions.Present(held.FolderName).Traverse(folder =>
            (FolderPath.From(folder), FileExtension.Named(held.FileExtension), NamePart.From(held.AnimationName))
                .Apply(static (path, extension, name) => new AnimationOutput(path, extension, name)).As()).As();
}

public sealed record AnimationSequence(AnimationKind Kind, int Frames, Option<string> ViewportName, Option<Guid> DisplayMode, Option<AnimationOutput> Output, AnimationQuality Quality)
    : IDomains<AnimationSequence> {
    public static Seq<DomainRule<AnimationSequence>> Domains { get; } = [
        DomainRule.Of(static (AnimationSequence state) => state.Frames, static state => Scale.Count.Above(state.Kind.LeastFrames)),
    ];

    private static readonly NodaTime.Duration s_whole = NodaTime.Duration.FromSeconds(1);

    public int Count => Kind is AnimationKind.Sun sun ? sun.Window.Frames.Count : Frames;

    [Description("The sequence with another motion, longer where that one needs more frames")]
    public AnimationSequence With(AnimationKind kind) => this with { Kind = kind, Frames = int.Max(kind.LeastFrames, Frames) };

    public AnimationSequence Canonical()
        => Kind is AnimationKind.Keyframes keys
            ? this with { Kind = keys with { Cues = Canonical(keys, Frames) } }
            : this;

    private static Seq<CameraCue> Canonical(AnimationKind.Keyframes keys, int frames)
        => keys.Schedule(frames).Match(
            Succ: schedule => schedule.Map((row, index) => row.Cue.Indexed(index) with {
                Station = Some(Share(row.Frame, frames)),
                Departure = index == schedule.Count - 1 ? None : row.Cue.Departure,
            }).Strict(),
            Fail: _ => keys.Cues.Map(static (cue, index) => cue.Indexed(index)).Strict());

    internal static double Share(int frame, int frames) => (double)frame / int.Max(1, frames - 1);

    // --- [RESOLUTION]

    public IO<CameraSequence> Resolve(RhinoDoc doc, double frameRate, Option<CameraView> opening = default) {
        return from valid in IO.lift(Fault.Unless(Count > 0 && frameRate is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, (Count, frameRate)))
               from track in Kind is AnimationKind.Keyframes keyframes ? Keyed(keyframes) : Moved()
               from sequence in IO.lift(track.Lasting(NodaTime.Duration.FromSeconds((track.IsClosed ? Count : Count - 1) / frameRate)).Bind(timed => timed.Sequence(frameRate)))
               select sequence;

        IO<CameraTrack> Moved()
            => from camera in opening.Match(Some: IO.pure, None: () => CameraView.Read(doc, ViewportName.Match<ViewportTarget>(
                   Some: static name => name, None: static () => ViewportTarget.Active)))
               from track in IO.lift(() => Moving(doc, camera.In(doc.ModelUnits)).Map(moving => moving.Map(view => view.In(camera.Unit)))).OnMainThread
               select track;

        IO<CameraTrack> Keyed(AnimationKind.Keyframes keyframes)
            => from schedule in IO.lift(keyframes.Schedule(Frames))
               from views in NamedViewState.Read(doc, keyframes.Cues.Map(static cue => cue.View), view => IO.lift(() => CameraView.Of(view, doc))).OnMainThread
               let keys = views.Zip(schedule, (view, row) => new CameraKeyframe(view) { Departure = row.Cue.Departure, Station = Some(Share(row.Frame, Frames)) }).Strict()
               from track in IO.lift(CameraTrack.Through(keys, s_whole, keyframes.Interpolation, opening))
               select track;
    }

    private Fin<CameraTrack> Moving(RhinoDoc doc, CameraView opening)
        => Kind switch {
            AnimationKind.Sun or AnimationKind.Keyframes => CameraTrack.Still(opening, s_whole),
            AnimationKind.Orbit orbit => opening.Aimed(opening.Frame.Origin, orbit.Pivot)
                .Bind(camera => CameraTrack.Orbit(camera, orbit.Pivot, orbit.Axis, orbit.Sweep, s_whole)),
            AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough =>
                Rails(doc).Bind(rails => CameraTrack.Along(opening, rails.Eye, rails.Aim, s_whole)),
        };

    private Fin<(CameraRail Eye, CameraRail Aim)> Rails(RhinoDoc doc) {
        return Kind switch {
            AnimationKind.Turntable orbit => Pair(new CameraPath.FromPoints(orbit.Camera) { Timed = true, Closed = true }, new CameraPath.FromPoints(orbit.Target) { Timed = true, Closed = true }),
            AnimationKind.CameraAndTarget rails => Pair(rails.Camera, rails.Target),
            AnimationKind.Flythrough { RecordedTargets.IsSome: true } flight => flight.RecordedTargets.ToFin(Fault.Of(RhinoReason.Missing, Kind)).Bind(target => Pair(flight.Path, target)),
            AnimationKind.Flythrough flight =>
                from rail in flight.Path.Rail(doc)
                let ahead = flight.LookAhead.IfNone(1d / Frames)
                from moving in Fault.Unless(rail.Length > doc.ModelAbsoluteTolerance && Frames >= 2 && ahead is > 0d and < 1d, RhinoReason.Invalid, (flight.Path, ahead, Frames))
                from eye in rail.IsClosed ? rail : rail.Part(0d, 1d - ahead)
                from aim in rail.IsClosed ? rail.Ahead(ahead * rail.Length) : rail.Part(ahead, 1d)
                select (eye, aim),
            AnimationKind.Keyframes or AnimationKind.Orbit or AnimationKind.Sun => Fault.Of(RhinoReason.Unsupported, Kind),
        };

        Fin<(CameraRail Eye, CameraRail Aim)> Pair(CameraPath eye, CameraPath aim)
            => from eyes in eye.Rail(doc)
               from aims in aim.Rail(doc)
               select (eyes, aims);
    }

    // --- [PERSISTENCE]

    public static IO<Option<AnimationSequence>> Read(RhinoDoc doc, Option<AnimationProperties.CaptureTypes> asKind = default)
        => (from held in use(Calls.Of(() => doc.AnimationProperties))
            from capture in IO.lift(Conversions.Known(held.CaptureType))
            from found in IO.lift(asKind.ForAll(kind => kind == capture) ? AnimationKind.Read(held) : Option<AnimationKind>.None)
            from sequence in IO.lift(found.Traverse(kind => (AnimationOutput.Read(held), AnimationQuality.Read(held))
                .Apply((output, quality) => new AnimationSequence(kind, held.FrameCount, Conversions.Present(held.ViewportName), Conversions.Present(held.DisplayMode), output, quality))
                .As()).As())
            select sequence).Bracket().OnMainThread;

    public IO<Unit> Write(RhinoDoc doc)
        => (from valid in IO.lift(Fault.Unless(Frames is > 0 && Frames <= System.Array.MaxLength, RhinoReason.OutOfRange, Frames))
            from native in IO.lift(NativeKind())
            from frames in NativeFrames(doc)
            from held in use(Calls.Of(() => doc.AnimationProperties))
            from written in IO.lift(() => {
                (held.FrameCount, held.ViewportName, held.DisplayMode) = (Frames, Conversions.Unset(ViewportName), Conversions.Unset(DisplayMode));
                (held.CaptureMethod, held.RenderFull, held.RenderPreview) = (Quality.CaptureMethod, Quality.RenderFull, Quality.RenderPreview);
                (held.FolderName, held.FileExtension, held.AnimationName) = Output
                    .Map(static output => (output.Folder.To(), output.Extension.Name, output.Name.To())).IfNone(("", "", ""));
                (held.CaptureType, held.CameraPathId, held.TargetPathId) = native;
                (held.CameraPoints, held.TargetPoints) = (System.Array.ConvertAll(frames, static frame => frame.Eye), System.Array.ConvertAll(frames, static frame => frame.Target));
                Optional(Kind as AnimationKind.Sun).Iter(sun => {
                    (held.Latitude, held.Longitude, held.NorthAngle) = (sun.Place.Latitude.Degrees.ToDouble(), sun.Place.Longitude.Degrees.ToDouble(), sun.North.Degrees.ToDouble());
                    sun.Window.Write(held);
                });
                doc.AnimationProperties = held;
            })
            select written).Bracket().OnMainThread;

    private Fin<(AnimationProperties.CaptureTypes Kind, Guid Eye, Guid Target)> NativeKind()
        => Kind switch {
            AnimationKind.Turntable or AnimationKind.Orbit { Sweep: double.Tau or -double.Tau }
                => (AnimationProperties.CaptureTypes.Turntable, Guid.Empty, Guid.Empty),
            AnimationKind.Orbit => (AnimationProperties.CaptureTypes.Path, Guid.Empty, Guid.Empty),
            AnimationKind.CameraAndTarget paths => (AnimationProperties.CaptureTypes.Path, CurveId(paths.Camera), CurveId(paths.Target)),
            AnimationKind.Flythrough flight => (AnimationProperties.CaptureTypes.Flythrough,
                flight.LookAhead.IsNone ? CurveId(flight.Path) : Guid.Empty, Guid.Empty),
            AnimationKind.Sun sun => (sun.Window.CaptureType, Guid.Empty, Guid.Empty),
            AnimationKind.Keyframes => Fault.Of(RhinoReason.Unsupported, Kind),
        };

    private IO<(Point3d Eye, Point3d Target)[]> NativeFrames(RhinoDoc doc)
        => Kind switch {
            AnimationKind.Sun => IO.pure(System.Array.Empty<(Point3d Eye, Point3d Target)>()),
            AnimationKind.Orbit => Resolve(doc, frameRate: 1d).Bind(sequence => IO.lift(sequence.Frames().Map(frames =>
                frames.Map(view => view.In(doc.ModelUnits)).Map(static view => (view.Frame.Origin, view.Target)).ToArray()))),
            AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough => IO.lift(() => Rails(doc).Bind(rails =>
                toSeq(Enumerable.Range(0, Frames)).Traverse(index => Sampled(doc, rails, index)).As().Map(static samples => samples.ToArray()))),
            AnimationKind.Keyframes => IO.fail<(Point3d Eye, Point3d Target)[]>(Fault.Of(RhinoReason.Unsupported, Kind)),
        };

    private Fin<(Point3d Eye, Point3d Target)> Sampled(RhinoDoc doc, (CameraRail Eye, CameraRail Aim) rails, int index) {
        double share = rails.Eye.IsCyclic && rails.Aim.IsCyclic ? (double)index / Frames : Share(index, Frames);
        return from eye in rails.Eye.At(share)
               from target in rails.Aim.At(share)
               from valid in Fault.Unless(eye.DistanceTo(target) > doc.ModelAbsoluteTolerance, RhinoReason.Invalid, (eye, target), index)
               select (eye, target);
    }

    private static Guid CurveId(CameraPath path) => path is CameraPath.FromCurve { Reversed: false } linked ? linked.CurveId : Guid.Empty;
}
