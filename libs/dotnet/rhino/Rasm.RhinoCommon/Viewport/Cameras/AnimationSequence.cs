using Rasm.Data.Files;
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
    }

    public sealed record FromPoints(Seq<Point3d> Points) : AnimationPath;

    internal static Option<AnimationPath> Read(Guid curve, Func<Point3d[]> points)
        => Conversions.Present(curve).Map<AnimationPath>(static id => new FromCurve(id))
            || (points() is { Length: > 0 } positions ? Some<AnimationPath>(new FromPoints(toSeq(positions))) : None);
}

public closed record AnimationKind {
    public sealed record Turntable(Seq<Point3d> Camera, Seq<Point3d> Target) : AnimationKind {
        public static Fin<Turntable> Orbit(RhinoViewport viewport, int frames, Option<Vector3d> axis = default)
            => Orbit(viewport.CameraLocation, viewport.CameraTarget, frames, axis);

        public static Fin<Turntable> Orbit(CameraPose pose, int frames, Option<Vector3d> axis = default)
            => Orbit(pose.Frame.Origin, pose.Target, frames, axis);

        public static Fin<Turntable> Orbit(Point3d eye, Point3d target, int frames, Option<Vector3d> axis = default)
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
    }

    public sealed record Keyframes(Seq<Guid> Views) : AnimationKind {
        public Seq<CameraPacing> Departures { get; init; }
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
                AnimationPath.Read(held.CameraPathId, () => held.CameraPoints).Map<AnimationKind>(static path => new Flythrough(path)),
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
        => Kind is AnimationKind.Keyframes keyframes
            ? Keyframed(doc, keyframes, opening)
            : opening.Match(Some: IO.pure, None: () => new CameraSource.Port(string.IsNullOrWhiteSpace(ViewportName)
                ? new ViewportTarget.Active() : new ViewportTarget.Named(ViewportName)).Read(doc))
                .Bind(camera => IO.lift(() => Resolved(doc, camera)).OnMainThread);

    public IO<CameraTrack> Resolve(RhinoDoc doc, CameraView opening) => Resolve(doc, Some(opening));

    private IO<CameraTrack> Keyframed(RhinoDoc doc, AnimationKind.Keyframes animation, Option<CameraView> opening)
        => from enough in IO.lift(Fault.Unless(animation.Views.Count >= 2 && Frames >= animation.Views.Count,
               RhinoReason.OutOfRange, (animation.Views.Count, Frames)))
           from views in NamedViews.Read(doc, animation.Views, view => new CameraSource.Stored(view).Read(doc)).OnMainThread
           let format = opening.IfNone(() => views[0])
           from framed in IO.lift(views.Traverse(view => {
               CameraView scaled = view.Unit == format.Unit ? view : view.In(format.Unit);
               return scaled.Pixels == format.Pixels ? Fin.Succ(scaled) : scaled.Sized(format.Pixels);
           }).As())
           let keys = framed.Map((view, index) => new CameraKeyframe(view) {
               Departure = index < animation.Departures.Count ? animation.Departures[index] : CameraPacing.Linear,
           }).Strict()
           from track in IO.lift(CameraTrack.Through(keys, Frames))
           select track;

    private Fin<CameraTrack> Resolved(RhinoDoc doc, CameraView opening) {
        LengthUnit units = opening.Unit;
        double scale = LengthUnit.Scale(doc.ModelUnits, in units);
        return Kind switch {
            AnimationKind.Sun sun => new CameraTrack(sun.Window.Frames.Count, closed: false, _ => opening),
            _ => Fault.Unless(Frames > 0, RhinoReason.OutOfRange, Frames).Bind(_ => Path(doc)).Map(rails =>
                new CameraTrack(Frames, rails.Closed, share => rails.At(share)
                    .Bind(path => opening.Aimed(path.Eye * scale, path.Target * scale)))),
        };
    }

    private Fin<Rails> Path(RhinoDoc doc)
        => Kind switch {
            AnimationKind.Turntable orbit =>
                from eyes in CameraRail.Keyed(orbit.Camera, doc.ModelAbsoluteTolerance)
                from targets in CameraRail.Keyed(orbit.Target, doc.ModelAbsoluteTolerance)
                select new Rails(true, share => (eyes(share), targets(share))),
            AnimationKind.CameraAndTarget rails =>
                from eyes in CameraRail.Read(doc, rails.Camera)
                from targets in CameraRail.Read(doc, rails.Target)
                select new Rails(eyes.Cyclic && targets.Cyclic, share =>
                    from eye in eyes.Sample(share)
                    from target in targets.Sample(share)
                    select (eye, target)),
            AnimationKind.Flythrough flight =>
                from rail in CameraRail.Read(doc, flight.Path)
                from moving in Fault.Unless(rail.Length > doc.ModelAbsoluteTolerance, RhinoReason.Invalid, flight.Path)
                from sampler in rail.Flight(Frames, flight.LookAhead)
                select new Rails(rail.Closed, sampler),
            AnimationKind.Keyframes or AnimationKind.Sun => Fault.Of(RhinoReason.Unsupported, Kind),
        };

    public static IO<Option<AnimationSequence>> Read(RhinoDoc doc, Option<AnimationProperties.CaptureTypes> asKind = default)
        => (from held in use(Calls.Of(() => doc.AnimationProperties))
            from capture in IO.lift(Conversions.Known(held.CaptureType))
            from found in IO.lift(asKind.ForAll(kind => kind == capture)
                ? AnimationKind.Read(held) : Fin.Succ(Option<AnimationKind>.None))
            from sequence in IO.lift(found.Traverse(kind => (AnimationOutput.Read(held), AnimationQuality.Read(held))
                .Apply((output, quality) => new AnimationSequence(kind, held.FrameCount, held.ViewportName, Conversions.Present(held.DisplayMode), output, quality))
                .As()).As())
            select sequence).Bracket().OnMainThread;

    public IO<Unit> Write(RhinoDoc doc)
        => (from valid in IO.lift(Fault.Unless(Frames is > 0 && Frames <= System.Array.MaxLength, RhinoReason.OutOfRange, Frames))
            from supported in IO.lift(Fault.Unless(Kind is not AnimationKind.Keyframes
                && Kind is not AnimationKind.Flythrough { Path: AnimationPath.FromCurve { Reversed: true } }
                && Kind is not AnimationKind.CameraAndTarget { Camera: AnimationPath.FromCurve { Reversed: true } }
                && Kind is not AnimationKind.CameraAndTarget { Target: AnimationPath.FromCurve { Reversed: true } },
                RhinoReason.Unsupported, Kind))
            from native in IO.lift(Kind switch {
                AnimationKind.Turntable => Fin.Succ((AnimationProperties.CaptureTypes.Turntable, Guid.Empty, Guid.Empty)),
                AnimationKind.CameraAndTarget paths => (AnimationProperties.CaptureTypes.Path, CurveId(paths.Camera), CurveId(paths.Target)),
                AnimationKind.Flythrough flight => (AnimationProperties.CaptureTypes.Flythrough, CurveId(flight.Path), Guid.Empty),
                AnimationKind.Sun sun => (sun.Window.CaptureType, Guid.Empty, Guid.Empty),
                AnimationKind.Keyframes => Fault.Of(RhinoReason.Unsupported, Kind),
            })
            from frames in IO.lift(() => Kind is AnimationKind.Sun ? Fin.Succ<(Point3d Eye, Point3d Target)[]>([])
                : Path(doc).Bind(rails => toSeq(Enumerable.Range(0, Frames)).Traverse(index =>
                    from frame in rails.At(CameraTrack.Progress(Frames, rails.Closed, index))
                    from validFrame in Fault.Unless(frame.Eye.IsValid && frame.Target.IsValid
                        && frame.Eye.DistanceTo(frame.Target) > doc.ModelAbsoluteTolerance, RhinoReason.Invalid, frame, index)
                    select frame).As().Map(static samples => samples.ToArray())))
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

    private static Guid CurveId(AnimationPath path) => path is AnimationPath.FromCurve linked ? linked.CurveId : Guid.Empty;

    internal static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves)
        => use(Calls.Of(() => doc.AnimationProperties)).Bind(held => IO.lift(() => moves.Find(held.DisplayMode).Iter(target => {
            held.DisplayMode = target;
            doc.AnimationProperties = held;
        }))).Bracket();
}
