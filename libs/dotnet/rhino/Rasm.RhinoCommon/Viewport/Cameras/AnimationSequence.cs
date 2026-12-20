using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Settings;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using UnitsNet;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [MODELS] --------------------------------------------------------------------------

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

        internal Seq<Point3d> Vertices => Points.Head.ToSeq() + Points.Zip(Points.Skip(1))
            .Filter(static pair => pair.First != pair.Second).Map(static pair => pair.Second);

        public Fin<FromPoints> Moved(int index, Point3d destination, double tolerance)
            => from slot in Conversions.Within(index, Points.Count)
               let end = Points.Count - 1
               let closed = end > 1 && Points[0] == Points[end]
               let seam = closed && (index is 0 || index == end)
               let changed = Points.Map((point, at) => at == index || (seam && (at is 0 || at == end)) ? destination : point).Strict()
               from valid in Fault.Unless(destination.IsValid && tolerance is >= 0d and < double.PositiveInfinity && changed.Zip(changed.Skip(1))
                   .ForAll(pair => pair.First.DistanceTo(pair.Second) > tolerance), RhinoReason.Invalid, destination)
               select this with { Points = changed };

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
            FromPoints points => points with { Points = points.Points.Rev().Strict() },
            FromSamples samples => samples with { Positions = samples.Positions.Rev().Strict() },
        };

    internal static Option<AnimationPath> Read(Guid curve, Func<Point3d[]> points)
        => Conversions.Present(curve).Map<AnimationPath>(static id => new FromCurve(id))
            || (points() is { Length: > 0 } positions ? Some<AnimationPath>(new FromSamples(toSeq(positions))) : None);
}

public closed record AnimationKind {
    public sealed record Orbit(Point3d Pivot, Vector3d Axis, double Sweep) : AnimationKind;

    public sealed record Turntable(Seq<Point3d> Camera, Seq<Point3d> Target) : AnimationKind {
        public static Fin<Turntable> Around(RhinoViewport viewport, int frames, Option<Vector3d> axis = default)
            => Around(viewport.CameraLocation, viewport.CameraTarget, frames, axis);

        public static Fin<Turntable> Around(CameraPose pose, int frames, Option<Vector3d> axis = default)
            => Around(pose.Frame.Origin, pose.Target, frames, axis);

        public static Fin<Turntable> Around(Point3d eye, Point3d target, int frames, Option<Vector3d> axis = default)
            => from valid in Fault.Unless(frames > 0 && frames <= System.Array.MaxLength, RhinoReason.OutOfRange, frames)
               from placed in Fault.Unless(eye.IsValid && target.IsValid && eye != target, RhinoReason.Invalid, (eye, target))
               let direction = axis.IfNone(Vector3d.ZAxis)
               from oriented in Fault.Unless(direction.IsValid && !direction.IsZero
                   && !Vector3d.CrossProduct(eye - target, direction).IsTiny(), RhinoReason.Invalid, direction)
               select new Turntable(
                   toSeq(Enumerable.Range(0, frames)).Map(frame => Transform.Rotation(frame * Math.Tau / frames, direction, target) * eye).Strict(),
                   toSeq(Enumerable.Repeat(target, frames)));
    }

    public sealed record CameraAndTarget(AnimationPath Camera, AnimationPath Target) : AnimationKind;

    public sealed record Flythrough(AnimationPath Path) : AnimationKind {
        public Option<double> LookAhead { get; init; }

        public Option<AnimationPath> RecordedTargets { get; init; }
    }

    public sealed record Keyframes(Seq<Guid> Views) : AnimationKind {
        public CameraInterpolation Interpolation { get; init; }

        public Seq<CameraPacing> Departures { get; init; }

        public Seq<Option<double>> Stations { get; init; }

        public Seq<(Guid View, CameraPacing Departure, Option<double> Station)> Cues()
            => Views.Map((id, index) => (View: id,
                Departure: Departures.At(index).IfNone(CameraPacing.Linear),
                Station: Stations.At(index).Bind(static station => station))).Strict();

        public Keyframes WithCues(Seq<(Guid View, CameraPacing Departure, Option<double> Station)> cues)
            => this with {
                Views = cues.Map(static cue => cue.View).Strict(),
                Departures = cues.Map(static cue => cue.Departure).Strict(),
                Stations = cues.Map(static cue => cue.Station).Strict(),
            };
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

public sealed record AnimationSequence(AnimationKind Kind, int Frames, string ViewportName, Option<Guid> DisplayMode, Option<AnimationOutput> Output, AnimationQuality Quality) {
    private sealed record Rails(bool Closed, Func<double, Fin<(Point3d Eye, Point3d Target)>> At);

    public IO<CameraTrack> Resolve(RhinoDoc doc, Option<CameraView> opening = default)
        => Kind switch {
            AnimationKind.Keyframes keyframes =>
                from enough in IO.lift(Fault.Unless(keyframes.Views.Count >= 2 && Frames >= keyframes.Views.Count,
                    RhinoReason.OutOfRange, (keyframes.Views.Count, Frames)))
                from views in NamedViews.Read(doc, keyframes.Views, view => new CameraSource.Stored(view).Read(doc)).OnMainThread
                let format = opening.IfNone(() => views[0])
                from framed in IO.lift(views.Traverse(view => view.Conformed(format)).As())
                let keys = framed.Zip(keyframes.Cues(), static (view, cue) => new CameraKeyframe(view) {
                    Departure = cue.Departure,
                    Station = cue.Station,
                }).Strict()
                from track in IO.lift(CameraTrack.Through(keys, Frames, keyframes.Interpolation))
                select track,
            AnimationKind.Orbit or AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough or AnimationKind.Sun =>
                opening.Match(Some: IO.pure, None: () => new CameraSource.Port(string.IsNullOrWhiteSpace(ViewportName)
                    ? new ViewportTarget.Active() : new ViewportTarget.Named(ViewportName)).Read(doc))
                    .Bind(camera => IO.lift(() => Resolved(doc, camera)).OnMainThread),
        };

    public IO<CameraTrack> Resolve(RhinoDoc doc, CameraView opening) => Resolve(doc, Some(opening));

    private Fin<CameraTrack> Resolved(RhinoDoc doc, CameraView opening) {
        LengthUnit units = opening.Unit;
        double scale = LengthUnit.Scale(doc.ModelUnits, in units);
        return Kind switch {
            AnimationKind.Sun sun => new CameraTrack(sun.Window.Frames.Count, closed: false, _ => opening),
            AnimationKind.Orbit orbit => opening.Aimed(opening.Pose.Frame.Origin, orbit.Pivot * scale)
                .Bind(camera => CameraTrack.Orbit(camera, orbit.Pivot * scale, orbit.Axis, orbit.Sweep, Frames)),
            AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough =>
                Fault.Unless(Frames > 0, RhinoReason.OutOfRange, Frames).Bind(_ => Path(doc)).Map(rails =>
                    new CameraTrack(Frames, rails.Closed, share => rails.At(share)
                        .Bind(path => opening.Aimed(path.Eye * scale, path.Target * scale)))),
            AnimationKind.Keyframes => Fault.Of(RhinoReason.Unsupported, Kind),
        };
    }

    private Fin<Rails> Path(RhinoDoc doc)
        => Kind switch {
            AnimationKind.Turntable orbit =>
                from eyes in CameraRail.Keyed(orbit.Camera, doc.ModelAbsoluteTolerance)
                from targets in CameraRail.Keyed(orbit.Target, doc.ModelAbsoluteTolerance)
                select new Rails(Closed: true, share => (eyes(share), targets(share))),
            AnimationKind.CameraAndTarget rails => Pair(doc, rails.Camera, rails.Target),
            AnimationKind.Flythrough { Path: var eye, RecordedTargets.IsSome: true } flight
                => flight.RecordedTargets.Match(Some: target => Pair(doc, eye, target), None: () => Fault.Of(RhinoReason.Missing, eye)),
            AnimationKind.Flythrough flight =>
                from rail in CameraRail.Read(doc, flight.Path)
                from moving in Fault.Unless(rail.Length > doc.ModelAbsoluteTolerance, RhinoReason.Invalid, flight.Path)
                from sampler in rail.Flight(Frames, flight.LookAhead)
                select new Rails(rail.Closed, sampler),
            AnimationKind.Keyframes or AnimationKind.Orbit or AnimationKind.Sun => Fault.Of(RhinoReason.Unsupported, Kind),
        };

    private static Fin<Rails> Pair(RhinoDoc doc, AnimationPath camera, AnimationPath aim)
        => from eyes in CameraRail.Read(doc, camera)
           from targets in CameraRail.Read(doc, aim)
           select new Rails(eyes.Cyclic && targets.Cyclic, share =>
               from eye in eyes.Sample(share)
               from target in targets.Sample(share)
               select (eye, target));

    public static IO<Option<AnimationSequence>> Read(RhinoDoc doc, Option<AnimationProperties.CaptureTypes> asKind = default)
        => (from held in use(Calls.Of(() => doc.AnimationProperties))
            from capture in IO.lift(Conversions.Known(held.CaptureType))
            from found in IO.lift(asKind.ForAll(kind => kind == capture) ? AnimationKind.Read(held) : Option<AnimationKind>.None)
            from sequence in IO.lift(found.Traverse(kind => (AnimationOutput.Read(held), AnimationQuality.Read(held))
                .Apply((output, quality) => new AnimationSequence(kind, held.FrameCount, held.ViewportName, Conversions.Present(held.DisplayMode), output, quality))
                .As()).As())
            select sequence).Bracket().OnMainThread;

    public IO<Unit> Write(RhinoDoc doc)
        => (from valid in IO.lift(Fault.Unless(Frames is > 0 && Frames <= System.Array.MaxLength, RhinoReason.OutOfRange, Frames))
            from native in IO.lift(NativeKind())
            from frames in NativeFrames(doc)
            from held in use(Calls.Of(() => doc.AnimationProperties))
            from written in IO.lift(() => {
                (held.FrameCount, held.ViewportName, held.DisplayMode) = (Frames, ViewportName, Conversions.Unset(DisplayMode));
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

    private Fin<(Point3d Eye, Point3d Target)> Sampled(RhinoDoc doc, Rails rails, int index)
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
