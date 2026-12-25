using System.Text.Json.Serialization;
using Rasm.Storage.Files;
using Rasm.Storage.Digests;
using Rasm.Skia.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Settings;
using Rhino;
using Rhino.DocObjects;
using UnitsNet;

namespace Rasm.RhinoCommon.Viewport.Cameras;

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

public closed record AnimationPath {
    public sealed record FromCurve(Guid CurveId) : AnimationPath {
        public bool Reversed { get; init; }

        public Fin<CurveObject> Find(RhinoDoc doc)
            => Optional(doc.Objects.FindId(CurveId) as CurveObject)
                .Filter(static curve => curve.Attributes.Space is ActiveSpace.ModelSpace)
                .ToFin(Fault.Of(RhinoReason.Missing, CurveId));
    }

    public sealed record FromPoints(Seq<Point3d> Points) : AnimationPath {
        public bool Smooth { get; init; }
        public bool Closed { get; init; }

        public bool IsClosed => Closed || (Points.Count > 2 && Points[0] == Points[^1]);

        public Seq<Point3d> Vertices => Points.Count > 2 && Points[0] == Points[^1] ? Points.Take(Points.Count - 1).Strict() : Points;

        internal Seq<Point3d> Path => IsClosed ? Vertices + Vertices.Head.ToSeq() : Vertices;

        public Fin<FromPoints> Moved(int index, Point3d destination, double tolerance)
            => from present in Conversions.Within(index, Vertices.Count)
               let changed = this with { Points = Vertices.Map((point, at) => at == index ? destination : point).Strict(), Closed = IsClosed }
               from valid in Fault.Unless(destination.IsValid && tolerance is >= 0d and < double.PositiveInfinity && changed.Path.Zip(changed.Path.Skip(1))
                   .ForAll(pair => pair.First.DistanceTo(pair.Second) > tolerance), RhinoReason.Invalid, destination)
               select changed;

        internal static Fin<Curve> Interpolated(Seq<Point3d> vertices)
            => Fault.Unless(vertices.ForAll(static point => point.IsValid), RhinoReason.Invalid, vertices).Bind(_ =>
                Optional(Curve.CreateInterpolatedCurve(vertices, 3,
                    vertices[0] == vertices[^1] ? CurveKnotStyle.ChordPeriodic : CurveKnotStyle.Chord))
                    .ToFin(Fault.Of(RhinoReason.Invalid, vertices)));
    }

    public sealed record FromSamples(Seq<Point3d> Positions) : AnimationPath;

    public AnimationPath ReversedPath()
        => this switch {
            FromCurve curve => curve with { Reversed = !curve.Reversed },
            FromPoints points => points with { Points = points.Vertices.Rev().Strict(), Closed = points.IsClosed },
            FromSamples samples => samples with { Positions = samples.Positions.Rev().Strict() },
        };

    internal static Option<AnimationPath> Read(Guid curve, Func<Point3d[]> points)
        => Conversions.Present(curve).Map<AnimationPath>(static id => new FromCurve(id))
            || (points() is { Length: > 0 } positions ? Some<AnimationPath>(new FromSamples(toSeq(positions))) : None);
}

[method: JsonConstructor]
public sealed record CameraCue(Guid Occurrence, Guid View) {
    public CameraCue(Guid view) : this(Guid.NewGuid(), view) { }

    public Option<Easing> Departure { get; init; } = Some(Easing.Linear);

    public Option<double> Station { get; init; }

    internal CameraCue Indexed(int index)
        => this with { Occurrence = ContentKeys.Of(nameof(CameraCue), key => ContentKeys.Id(key, View).Integer(index)).Id };
}

public closed record AnimationKind {
    public sealed record Orbit(Point3d Pivot, Vector3d Axis, double Sweep) : AnimationKind;

    public sealed record Turntable(Seq<Point3d> Camera, Seq<Point3d> Target) : AnimationKind {
        public static Fin<Turntable> Around(Point3d eye, Point3d target, int frames, Option<Vector3d> axis = default)
            => from valid in Fault.Unless(frames > 0 && frames <= System.Array.MaxLength, RhinoReason.OutOfRange, frames)
               from turn in CameraTrack.Rotation(eye, target, axis.IfNone(Vector3d.ZAxis))
               select new Turntable(toSeq(Range(0, frames)).Map(frame => turn(frame * double.Tau / frames) * eye).Strict(), toSeq(Enumerable.Repeat(target, frames)));
    }

    public sealed record CameraAndTarget(AnimationPath Camera, AnimationPath Target) : AnimationKind;

    public sealed record Flythrough(AnimationPath Path) : AnimationKind {
        public Option<double> LookAhead { get; init; }

        public Option<AnimationPath> RecordedTargets { get; init; }
    }

    public sealed record Keyframes(Seq<CameraCue> Cues) : AnimationKind {
        public Seq<CameraCue> Cues { get; init; } = Cues.Map(static (cue, index) =>
            Conversions.Present(cue.Occurrence).IsSome ? cue : cue.Indexed(index)).Strict();

        public CameraInterpolation Interpolation { get; init; }

        public Fin<Seq<(CameraCue Cue, int Frame)>> Schedule(int frames)
            => CameraTrack.Schedule(Cues.Map(static cue => cue.Station), frames)
                .Map(schedule => Cues.Zip(schedule, static (cue, frame) => (cue, frame)).Strict());
    }

    public sealed record Sun(GeoCoordinate Place, Angle North, SunWindow Window) : AnimationKind;

    internal static Fin<Option<AnimationKind>> Read(AnimationProperties held)
        => held.CaptureType switch {
            AnimationProperties.CaptureTypes.None => Option<AnimationKind>.None,
            AnimationProperties.CaptureTypes.Turntable => (held.CameraPoints, held.TargetPoints) switch {
                ( { Length: > 0 } camera, { Length: > 0 } target) => Some<AnimationKind>(new Turntable(toSeq(camera), toSeq(target))),
                _ => Option<AnimationKind>.None,
            },
            AnimationProperties.CaptureTypes.Path =>
                from camera in AnimationPath.Read(held.CameraPathId, () => held.CameraPoints)
                from target in AnimationPath.Read(held.TargetPathId, () => held.TargetPoints)
                select (AnimationKind)new CameraAndTarget(camera, target),
            AnimationProperties.CaptureTypes.Flythrough =>
                AnimationPath.Read(held.CameraPathId, () => held.CameraPoints).Map<AnimationKind>(path => new Flythrough(path) {
                    RecordedTargets = path is AnimationPath.FromSamples ? AnimationPath.Read(Guid.Empty, () => held.TargetPoints) : None,
                }),
            AnimationProperties.CaptureTypes.DaySunStudy or AnimationProperties.CaptureTypes.SeasonalSunStudy =>
                SunWindow.Read(held).Bind(window => window.Traverse(sun => GeoCoordinate.From(held.Latitude, held.Longitude)
                    .Map(place => (AnimationKind)new Sun(place, Angle.FromDegrees(Quantities.Exact(held.NorthAngle)), sun))).As()),
        };
}

public sealed record AnimationOutput(FolderPath Folder, FileExtension Extension, NamePart Name) {
    internal static Fin<Option<AnimationOutput>> Read(AnimationProperties held)
        => Conversions.Present(held.FolderName).Traverse(folder =>
            (FolderPath.From(folder), FileExtension.Named(held.FileExtension), NamePart.From(held.AnimationName))
                .Apply(static (path, extension, name) => new AnimationOutput(path, extension, name)).As()).As();
}

public sealed record AnimationSequence(AnimationKind Kind, int Frames, Option<string> ViewportName, Option<Guid> DisplayMode, Option<AnimationOutput> Output, AnimationQuality Quality) {
    public AnimationSequence Canonical()
        => Kind is AnimationKind.Keyframes keys
            ? this with { Kind = keys with { Cues = Canonical(keys, Frames) } }
            : this;

    private static Seq<CameraCue> Canonical(AnimationKind.Keyframes keys, int frames)
        => keys.Schedule(frames).Match(
            Succ: schedule => schedule.Map((row, index) => row.Cue.Indexed(index) with {
                Station = Some(CameraTrack.Progress(frames, closed: false, row.Frame)),
                Departure = index == schedule.Count - 1 ? None : row.Cue.Departure,
            }).Strict(),
            Fail: _ => keys.Cues.Map(static (cue, index) => cue.Indexed(index)).Strict());

    // --- [RESOLUTION]

    public IO<CameraTrack> Resolve(RhinoDoc doc, Option<CameraView> opening = default)
        => Kind switch {
            AnimationKind.Keyframes keyframes =>
                from schedule in IO.lift(keyframes.Schedule(Frames))
                from views in NamedViews.Read(doc, keyframes.Cues.Map(static cue => cue.View),
                    view => new CameraSource.Stored(view).Read(doc)).OnMainThread
                let keys = views.Zip(keyframes.Cues, static (view, cue) => new CameraKeyframe(view) { Departure = cue.Departure }).Strict()
                from track in IO.lift(CameraTrack.Through(keys, Frames, keyframes.Interpolation, opening,
                    schedule.Map(static cue => cue.Frame), schedule))
                select track,
            AnimationKind.Orbit or AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough or AnimationKind.Sun =>
                opening.Match(Some: IO.pure, None: () => new CameraSource.Port(ViewportName.Match<ViewportTarget>(
                    Some: static name => new ViewportTarget.Named(name), None: static () => new ViewportTarget.Active())).Read(doc))
                    .Bind(camera => IO.lift(() => Resolved(doc, camera)).OnMainThread),
        };

    private Fin<CameraTrack> Resolved(RhinoDoc doc, CameraView opening) {
        LengthUnit units = opening.Unit;
        double scale = LengthUnit.Scale(doc.ModelUnits, in units);
        return Kind switch {
            AnimationKind.Sun sun => new CameraTrack(sun.Window.Frames.Count, closed: false, _ => opening),
            AnimationKind.Orbit orbit => opening.Aimed(opening.Pose.Frame.Origin, orbit.Pivot * scale)
                .Bind(camera => CameraTrack.Orbit(camera, orbit.Pivot * scale, orbit.Axis, orbit.Sweep, Frames)),
            AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough =>
                Fault.Unless(Frames > 0, RhinoReason.OutOfRange, Frames).Bind(_ => Path(doc)).Map(rails => rails.Track(opening, Frames, scale)),
            AnimationKind.Keyframes => Fault.Of(RhinoReason.Unsupported, Kind),
        };
    }

    private Fin<CameraPath> Path(RhinoDoc doc) {
        Fin<CameraPath> Pair(AnimationPath camera, AnimationPath target) => CameraPath.Pair(CameraRail.Read(doc, camera), CameraRail.Read(doc, target));
        return Kind switch {
            AnimationKind.Turntable orbit =>
                from eyes in CameraRail.Keyed(orbit.Camera, doc.ModelAbsoluteTolerance)
                from targets in CameraRail.Keyed(orbit.Target, doc.ModelAbsoluteTolerance)
                select new CameraPath(Closed: true, share => (eyes(share), targets(share))),
            AnimationKind.CameraAndTarget rails => Pair(rails.Camera, rails.Target),
            AnimationKind.Flythrough flight => flight.RecordedTargets.Match(
                Some: target => Pair(flight.Path, target),
                None: () => from rail in CameraRail.Read(doc, flight.Path)
                            from moving in Fault.Unless(rail.Length > doc.ModelAbsoluteTolerance, RhinoReason.Invalid, flight.Path)
                            from sampler in rail.Flight(Frames, flight.LookAhead)
                            select sampler),
            AnimationKind.Keyframes or AnimationKind.Orbit or AnimationKind.Sun => Fault.Of(RhinoReason.Unsupported, Kind),
        };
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
            AnimationKind.Orbit => Resolve(doc).Bind(track => IO.lift(track.Sample().Map(frames =>
                frames.Map(view => view.In(doc.ModelUnits).Pose).Map(static pose => (pose.Frame.Origin, pose.Target)).ToArray()))),
            AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough => IO.lift(() => Path(doc).Bind(rails =>
                toSeq(Enumerable.Range(0, Frames)).Traverse(index => Sampled(doc, rails, index)).As().Map(static samples => samples.ToArray()))),
            AnimationKind.Keyframes => IO.fail<(Point3d Eye, Point3d Target)[]>(Fault.Of(RhinoReason.Unsupported, Kind)),
        };

    private Fin<(Point3d Eye, Point3d Target)> Sampled(RhinoDoc doc, CameraPath rails, int index)
        => from frame in rails.At(CameraTrack.Progress(Frames, rails.Closed, index))
           from valid in Fault.Unless(frame.Eye.IsValid && frame.Target.IsValid
               && frame.Eye.DistanceTo(frame.Target) > doc.ModelAbsoluteTolerance, RhinoReason.Invalid, frame, index)
           select frame;

    private static Guid CurveId(AnimationPath path) => path is AnimationPath.FromCurve { Reversed: false } linked ? linked.CurveId : Guid.Empty;

    internal static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves)
        => use(Calls.Of(() => doc.AnimationProperties)).Bind(held => IO.lift(() => moves.Find(held.DisplayMode).Iter(target => {
            held.DisplayMode = target;
            doc.AnimationProperties = held;
        }))).Bracket();
}
