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
    public sealed record FromCurve(Guid CurveId) : AnimationPath;

    public sealed record FromPoints(Seq<Point3d> Points) : AnimationPath;

    internal (Guid Curve, Point3d[] Points) Stored
        => this switch {
            FromCurve { CurveId: var curve } => (curve, []),
            FromPoints { Points: var points } => (Guid.Empty, [.. points]),
        };

    internal static Option<AnimationPath> Read(Guid curve, Func<Point3d[]> points)
        => Conversions.Present(curve).Map<AnimationPath>(static id => new FromCurve(id))
            || (points() is { Length: > 0 } positions ? Some<AnimationPath>(new FromPoints(toSeq(positions))) : None);
}

public closed record AnimationKind {
    public sealed record Turntable(Seq<Point3d> Camera, Seq<Point3d> Target) : AnimationKind {
        public static Fin<Turntable> Orbit(RhinoViewport viewport, int frames, Option<Vector3d> axis = default)
            => from valid in Fault.Unless(frames > 0 && frames <= System.Array.MaxLength, RhinoReason.OutOfRange, frames)
               let direction = axis.IfNone(Vector3d.ZAxis)
               from oriented in Fault.Unless(direction.IsValid && !direction.IsZero, RhinoReason.Invalid, direction)
               let target = viewport.CameraTarget
               let location = viewport.CameraLocation
               select new Turntable(
                   toSeq(Enumerable.Range(0, frames)).Map(frame => Transform.Rotation(frame * Math.Tau / frames, direction, target) * location).Strict(),
                   toSeq(Enumerable.Repeat(target, frames)));
    }

    public sealed record CameraAndTarget(AnimationPath Camera, AnimationPath Target) : AnimationKind;

    public sealed record Flythrough(AnimationPath Path) : AnimationKind;

    public sealed record Sun(GeoCoordinate Place, Angle North, SunWindow Window) : AnimationKind;

    internal static Fin<Option<AnimationKind>> Read(AnimationProperties held)
        => held.CaptureType switch {
            AnimationProperties.CaptureTypes.None => Option<AnimationKind>.None,
            AnimationProperties.CaptureTypes.Turntable => (held.CameraPoints, held.TargetPoints) switch {
                ({ Length: > 0 } camera, { Length: > 0 } target) => Some<AnimationKind>(new Turntable(toSeq(camera), toSeq(target))),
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
            var unsupported => Fault.Of(RhinoReason.Unsupported, unsupported),
        };

    internal void Write(AnimationProperties held) {
        (AnimationProperties.CaptureTypes type, (Guid Id, Point3d[] Points) camera, (Guid Id, Point3d[] Points) target) = this switch {
            Turntable orbit => (AnimationProperties.CaptureTypes.Turntable, (Guid.Empty, [.. orbit.Camera]), (Guid.Empty, [.. orbit.Target])),
            CameraAndTarget paths => (AnimationProperties.CaptureTypes.Path, paths.Camera.Stored, paths.Target.Stored),
            Flythrough fly => (AnimationProperties.CaptureTypes.Flythrough, fly.Path.Stored, (Guid.Empty, [])),
            Sun sun => (sun.Window.CaptureType, (Guid.Empty, []), (Guid.Empty, [])),
        };
        (held.CaptureType, (held.CameraPathId, held.CameraPoints), (held.TargetPathId, held.TargetPoints)) = (type, camera, target);
        Optional(this as Sun).Iter(sun => {
            (held.Latitude, held.Longitude, held.NorthAngle) = (sun.Place.Latitude.Degrees.ToDouble(), sun.Place.Longitude.Degrees.ToDouble(), sun.North.Degrees.ToDouble());
            sun.Window.Write(held);
        });
    }
}

public sealed record AnimationOutput(FolderPath Folder, FileExtension Extension, NamePart Name) {
    internal static Fin<Option<AnimationOutput>> Read(AnimationProperties held)
        => Conversions.Present(held.FolderName).Traverse(folder =>
            (FolderPath.From(folder), FileExtension.Named(held.FileExtension), NamePart.From(held.AnimationName))
                .Apply(static (path, extension, name) => new AnimationOutput(path, extension, name)).As()).As();
}

public sealed record AnimationSequence(AnimationKind Kind, int Frames, string ViewportName, Option<Guid> DisplayMode, Option<AnimationOutput> Output, AnimationQuality Quality) {
    public static IO<Option<AnimationSequence>> Read(RhinoDoc doc, Option<AnimationProperties.CaptureTypes> asKind = default)
        => (from held in use(Calls.Of(() => doc.AnimationProperties))
            from capture in IO.lift(Conversions.Known(asKind.IfNone(() => held.CaptureType)))
            from selection in Conversions.Present(capture != held.CaptureType, capture)
                .Traverse(kind => use(() => new AnimationProperties(held) { CaptureType = kind })).As()
            let source = selection.IfNone(held)
            from found in IO.lift(held.CaptureType is AnimationProperties.CaptureTypes.None && string.IsNullOrWhiteSpace(held.ViewportName)
                ? Fin.Succ(Option<AnimationKind>.None)
                : AnimationKind.Read(source))
            from sequence in IO.lift(found.Traverse(kind => (AnimationOutput.Read(source), AnimationQuality.Read(source))
                .Apply((output, quality) => new AnimationSequence(kind, source.FrameCount, source.ViewportName, Conversions.Present(source.DisplayMode), output, quality))
                .As()).As())
            select sequence).Bracket().OnMainThread;

    public IO<Unit> Write(RhinoDoc doc)
        => (from valid in IO.lift(Fault.Unless(Frames > 0, RhinoReason.OutOfRange, Frames))
            from held in use(Calls.Of(() => doc.AnimationProperties))
            from written in IO.lift(() => {
                (held.FrameCount, held.ViewportName, held.DisplayMode) = (Frames, ViewportName, Conversions.Unset(DisplayMode));
                (held.CaptureMethod, held.RenderFull, held.RenderPreview) = (Quality.CaptureMethod, Quality.RenderFull, Quality.RenderPreview);
                (held.FolderName, held.FileExtension, held.AnimationName) = Output
                    .Map(static output => (output.Folder.To(), output.Extension.Name, output.Name.To())).IfNone(("", "", ""));
                Kind.Write(held);
                doc.AnimationProperties = held;
            })
            select written).Bracket().OnMainThread;

    internal static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves)
        => use(Calls.Of(() => doc.AnimationProperties)).Bind(held => IO.lift(() => moves.Find(held.DisplayMode).Iter(target => {
            held.DisplayMode = target;
            doc.AnimationProperties = held;
        }))).Bracket();
}
