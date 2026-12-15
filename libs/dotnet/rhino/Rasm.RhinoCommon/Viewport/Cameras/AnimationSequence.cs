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

[SmartEnum]
public sealed partial class AnimationQuality {
    public static readonly AnimationQuality Draft = new("preview", renderFull: false, renderPreview: false);
    public static readonly AnimationQuality RenderedPreview = new("full", renderFull: false, renderPreview: true);
    public static readonly AnimationQuality Rendered = new("full", renderFull: true, renderPreview: false);

    internal string CaptureMethod { get; }

    internal bool RenderFull { get; }

    internal bool RenderPreview { get; }
}

public closed record AnimationPath {
    public sealed record FromCurve(Guid CurveId) : AnimationPath;

    public sealed record FromPoints(Seq<Point3d> Points) : AnimationPath;

    internal (Guid Curve, Point3d[] Points) Stored
        => this switch {
            FromCurve { CurveId: var curve } => (curve, []),
            FromPoints { Points: var points } => (Guid.Empty, [.. points]),
        };

    internal static AnimationPath Of(Guid curve, Point3d[] points)
        => Conversions.Present(curve).Match<AnimationPath>(Some: static id => new FromCurve(id), None: () => new FromPoints(toSeq(points)));
}

public closed record AnimationKind {
    public sealed record Turntable(Seq<Point3d> Camera, Seq<Point3d> Target) : AnimationKind {
        public static Fin<Turntable> Orbit(RhinoViewport viewport, int frames)
            => from valid in Fault.Unless(frames > 0, RhinoReason.OutOfRange, frames)
               let target = viewport.CameraTarget
               let location = viewport.CameraLocation
               select new Turntable(
                   toSeq(Enumerable.Range(0, frames)).Map(frame => Transform.Rotation(frame * Math.Tau / frames, Vector3d.ZAxis, target) * location).Strict(),
                   toSeq(Enumerable.Repeat(target, frames)));
    }

    public sealed record CameraAndTarget(AnimationPath Camera, AnimationPath Target) : AnimationKind;

    public sealed record Flythrough(AnimationPath Path) : AnimationKind;

    public sealed record Sun(GeoCoordinate Place, Angle North, SunWindow Window) : AnimationKind;
}

public sealed record AnimationOutput(FolderPath Folder, FileExtension Extension, NamePart Name);

public sealed record AnimationSequence(AnimationKind Kind, int Frames, string ViewportName, Option<Guid> DisplayMode, Option<AnimationOutput> Output, AnimationQuality Quality) {

    // --- [DOCUMENTS]

    public static IO<Option<AnimationSequence>> Read(RhinoDoc doc)
        => use(Products.Of(() => doc.AnimationProperties)).Bind(static held => IO.lift(Decoded(held).Bind(found => found.Traverse(kind => Sequence(held, kind)).As()))).Bracket();

    public IO<Unit> Write(RhinoDoc doc)
        => use(Products.Of(() => doc.AnimationProperties)).Bind(held => IO.lift(() => {
            (held.FrameCount, held.ViewportName, held.DisplayMode) = (Frames, ViewportName, Conversions.Unset(DisplayMode));
            (held.CaptureMethod, held.RenderFull, held.RenderPreview) = (Quality.CaptureMethod, Quality.RenderFull, Quality.RenderPreview);
            Output.Iter(output => (held.FolderName, held.FileExtension, held.AnimationName) = (output.Folder.To(), output.Extension.To()[1..], output.Name.To()));
            Placed(held, Kind);
            doc.AnimationProperties = held;
        })).Bracket();

    internal static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves)
        => use(Products.Of(() => doc.AnimationProperties)).Bind(held => IO.lift(() => moves.Find(held.DisplayMode).Iter(target => {
            held.DisplayMode = target;
            doc.AnimationProperties = held;
        }))).Bracket();

    // --- [PROPERTIES]

    private static Unit Placed(AnimationProperties held, AnimationKind kind)
        => kind switch {
            AnimationKind.Turntable { Camera: var camera, Target: var target } =>
                ignore((held.CaptureType, (held.CameraPathId, held.CameraPoints), (held.TargetPathId, held.TargetPoints))
                    = (AnimationProperties.CaptureTypes.Turntable, new AnimationPath.FromPoints(camera).Stored, new AnimationPath.FromPoints(target).Stored)),
            AnimationKind.CameraAndTarget { Camera: var camera, Target: var target } =>
                ignore((held.CaptureType, (held.CameraPathId, held.CameraPoints), (held.TargetPathId, held.TargetPoints)) = (AnimationProperties.CaptureTypes.Path, camera.Stored, target.Stored)),
            AnimationKind.Flythrough { Path: var path } => ignore((held.CaptureType, (held.CameraPathId, held.CameraPoints)) = (AnimationProperties.CaptureTypes.Flythrough, path.Stored)),
            AnimationKind.Sun { Place: var place, North: var north, Window: var window } => ignore((
                (held.Latitude, held.Longitude, held.NorthAngle) = (place.Latitude.Degrees.ToDouble(), place.Longitude.Degrees.ToDouble(), north.Degrees.ToDouble()),
                fun(window.Write)(held))),
        };

    private static Fin<Option<AnimationKind>> Decoded(AnimationProperties held)
        => held.CaptureType switch {
            AnimationProperties.CaptureTypes.Turntable => Some<AnimationKind>(new AnimationKind.Turntable(toSeq(held.CameraPoints), toSeq(held.TargetPoints))),
            AnimationProperties.CaptureTypes.Path => Some<AnimationKind>(new AnimationKind.CameraAndTarget(
                AnimationPath.Of(held.CameraPathId, held.CameraPoints), AnimationPath.Of(held.TargetPathId, held.TargetPoints))),
            AnimationProperties.CaptureTypes.Flythrough => Some<AnimationKind>(new AnimationKind.Flythrough(AnimationPath.Of(held.CameraPathId, held.CameraPoints))),
            _ => SunWindow.Read(held).Bind(window => window.Traverse(sun => GeoCoordinate.From(held.Latitude, held.Longitude)
                .Map(place => (AnimationKind)new AnimationKind.Sun(place, Angle.FromDegrees(Quantities.Exact(held.NorthAngle)), sun))).As()),
        };

    private static Fin<AnimationSequence> Sequence(AnimationProperties held, AnimationKind kind)
        => (Conversions.Present(held.FolderName).Traverse(folder =>
                (FolderPath.From(folder), FileExtension.From(Path.GetExtension(Path.ChangeExtension(held.AnimationName, held.FileExtension))), NamePart.From(held.AnimationName))
                    .Apply(static (existing, dotted, stem) => new AnimationOutput(existing, dotted, stem))
                    .As()).As(),
         toSeq(AnimationQuality.Items).Find(quality => (quality.RenderFull, quality.RenderPreview) == (held.RenderFull, held.RenderPreview))
             .ToFin(Fault.Of(RhinoReason.Missing, (typeof(AnimationQuality), held.RenderFull, held.RenderPreview))))
            .Apply((output, quality) => new AnimationSequence(kind, held.FrameCount, held.ViewportName, Conversions.Present(held.DisplayMode), output, quality))
            .As();
}
