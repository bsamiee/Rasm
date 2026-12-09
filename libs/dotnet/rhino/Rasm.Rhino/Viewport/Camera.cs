using System.Runtime.Versioning;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Units;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using UnitsNet;

namespace Rasm.Rhino.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
public abstract partial record CameraLens {
    public sealed record Parallel(double Extent) : CameraLens;

    public sealed record Perspective(Angle Angle) : CameraLens;

    public sealed record TwoPoint(Angle Angle, Vector3d Up) : CameraLens;

    internal Option<T> Paired<T>(CameraLens other, Func<Parallel, Parallel, T> parallel, Func<Perspective, Perspective, T> perspective, Func<TwoPoint, TwoPoint, T> twoPoint) =>
        Switch(
            (Other: other, Parallel: parallel, Perspective: perspective, TwoPoint: twoPoint),
            parallel: static (pair, near) => Optional(pair.Other as Parallel).Map(far => pair.Parallel(near, far)),
            perspective: static (pair, near) => Optional(pair.Other as Perspective).Map(far => pair.Perspective(near, far)),
            twoPoint: static (pair, near) => Optional(pair.Other as TwoPoint).Map(far => pair.TwoPoint(near, far)));

    public CameraLens Toward(CameraLens to, double progress) =>
        Paired<CameraLens>(
                to,
                parallel: (near, far) => new Parallel(double.Lerp(near.Extent, far.Extent, progress)),
                perspective: (near, far) => new Perspective(Turned(near.Angle, far.Angle, progress)),
                twoPoint: (near, far) => new TwoPoint(
                    Turned(near.Angle, far.Angle, progress),
                    Transform.Rotation(progress * Vector3d.VectorAngle(near.Up, far.Up), Vector3d.CrossProduct(near.Up, far.Up) switch {
                        var axis => axis.IsTiny() ? new Plane(Point3d.Origin, near.Up).XAxis : axis,
                    }, Point3d.Origin) * near.Up))
            .IfNone(progress > 0d ? to : this);

    private static Angle Turned(Angle from, Angle to, double progress) =>
        Angle.FromRadians(Quantities.Exact(double.Lerp(from.Radians.ToDouble(), to.Radians.ToDouble(), progress)));
}

public sealed record CameraPose(Plane Frame, Point3d Target, CameraLens Lens) {

    // --- [COMPARISON]

    public bool Matches(CameraPose other, Tolerances tolerances) =>
        tolerances.Matches(Frame, other.Frame)
        && Target.DistanceTo(other.Target) <= tolerances.Absolute
        && Lens.Paired(
                other.Lens,
                parallel: (near, far) => Math.Abs(near.Extent - far.Extent) <= tolerances.Absolute,
                perspective: (near, far) => Math.Abs((near.Angle - far.Angle).Radians.ToDouble()) <= tolerances.Angle,
                twoPoint: (near, far) => Math.Abs((near.Angle - far.Angle).Radians.ToDouble()) <= tolerances.Angle && Vector3d.VectorAngle(near.Up, far.Up) <= tolerances.Angle)
            .IfNone(noneValue: false);

    // --- [INTERPOLATION]

    public Fin<CameraPose> Toward(CameraPose to, double progress) =>
        (Fault.Unless(Quaternion.Slerp(Quaternion.Rotation(Plane.WorldXY, Frame), Quaternion.Rotation(Plane.WorldXY, to.Frame), progress).GetRotation(out Plane turned),
                    RhinoReason.Invalid, progress)
                .Map(_ => turned),
            Local,
            to.Local)
        .Apply((rotated, near, far) => new Plane(new Line(Target, to.Target).PointAt(progress), rotated.XAxis, rotated.YAxis) switch {
            var aimed => new CameraPose(
                new Plane(new Line(near, far).PointAt(progress) switch { var at => aimed.PointAt(at.X, at.Y, at.Z) }, rotated.XAxis, rotated.YAxis),
                aimed.Origin,
                Lens.Toward(to.Lens, progress)),
        })
        .As();

    public Fin<Seq<CameraPose>> Frames(CameraPose to, int count, Func<double, double> progress) =>
        toSeq(Enumerable.Range(0, int.Max(count, 1))).Traverse(frame => Toward(to, progress(count > 1 ? frame / (double)(count - 1) : 1d))).As();

    private Fin<Point3d> Local =>
        Fault.Unless(new Plane(Target, Frame.XAxis, Frame.YAxis).RemapToPlaneSpace(Frame.Origin, out Point3d local), RhinoReason.Invalid, Frame.Origin).Map(_ => local);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Cameras {

    // --- [POSES]

    public static Fin<CameraPose> Read(ViewportInfo camera) =>
        from frame in Fault.Unless(camera.GetCameraFrame(out Point3d location, out Vector3d x, out Vector3d y, out _), RhinoReason.Invalid, camera.CameraLocation)
            .Map(_ => new Plane(location, x, y))
        from lens in camera.IsParallelProjection
            ? Fault.Unless(camera.GetFrustum(out double left, out double right, out double bottom, out double top, out _, out _), RhinoReason.Invalid, camera.FrustumAspect)
                .Map(_ => (CameraLens)new CameraLens.Parallel(Math.Min(Math.Max(right, -left), Math.Max(top, -bottom))))
            : Angle.FromRadians(Quantities.Exact(camera.CameraAngle)) switch {
                var angle => camera.IsTwoPointPerspectiveProjection ? (CameraLens)new CameraLens.TwoPoint(angle, camera.CameraUp) : new CameraLens.Perspective(angle),
            }
        select new CameraPose(frame, camera.TargetPoint, lens);

    public static IO<CameraPose> Read(RhinoViewport viewport) =>
        use(() => new ViewportInfo(viewport)).Bind(static info => IO.lift(Read(info))).Bracket();

    public static Fin<Unit> Write(RhinoViewport viewport, CameraPose pose) =>
        Edit(viewport, camera => Pose(camera, pose));

    public static Fin<Unit> Pose(ViewportInfo camera, CameraPose pose) {
        camera.UnlockCamera();
        return from directed in Fault.Unless(camera.SetCameraDirection(-pose.Frame.ZAxis), RhinoReason.Declined, pose.Frame.ZAxis)
               from aimed in Fault.Unless(camera.SetCameraUp(pose.Frame.YAxis), RhinoReason.Declined, pose.Frame.YAxis)
               from projected in pose.Lens.Switch(
                   (Camera: camera, Distance: pose.Frame.Origin.DistanceTo(pose.Target)),
                   parallel: static (state, parallel) =>
                       from changed in Fault.Unless(state.Camera.ChangeToParallelProjection(symmetricFrustum: true), RhinoReason.Declined, parallel)
                       let width = parallel.Extent * Math.Max(1d, state.Camera.FrustumAspect)
                       let height = parallel.Extent * Math.Max(1d, 1d / state.Camera.FrustumAspect)
                       from framed in Fault.Unless(state.Camera.SetFrustum(-width, width, -height, height, state.Camera.FrustumNear, state.Camera.FrustumFar), RhinoReason.Declined, (width, height))
                       select framed,
                   perspective: static (state, perspective) =>
                       Fault.Unless(state.Camera.ChangeToPerspectiveProjection(state.Distance, symmetricFrustum: true, state.Camera.Camera35mmLensLength), RhinoReason.Declined, perspective)
                           .Map(_ => state.Camera.CameraAngle = perspective.Angle.Radians.ToDouble()).Map(static _ => unit),
                   twoPoint: static (state, twoPoint) =>
                       Fault.Unless(state.Camera.ChangeToTwoPointPerspectiveProjection(state.Distance, twoPoint.Up, state.Camera.Camera35mmLensLength), RhinoReason.Declined, twoPoint)
                           .Map(_ => state.Camera.CameraAngle = twoPoint.Angle.Radians.ToDouble()).Map(static _ => unit))
               from located in Fault.Unless(camera.SetCameraLocation(pose.Frame.Origin), RhinoReason.Declined, pose.Frame.Origin)
                   .Map(_ => camera.TargetPoint = pose.Target)
               select unit;
    }

    // --- [FRAMING]

    public static IO<CameraPose> Framed(RhinoViewport viewport, Seq<GeometryBase> geometry, double border) =>
        Fitted(viewport, camera => Fault.Unless(camera.DollyExtents(geometry, border), RhinoReason.Declined, geometry.Count));

    public static IO<CameraPose> Framed(RhinoViewport viewport, BoundingBox box) =>
        Fitted(viewport, camera => Fault.Unless(camera.Extents(camera.CameraAngle, box), RhinoReason.Declined, box));

    private static IO<CameraPose> Fitted(RhinoViewport viewport, Func<ViewportInfo, Fin<Unit>> fit) =>
        use(() => new ViewportInfo(viewport)).Bind(camera => IO.lift(fit(camera).Bind(_ => Read(camera)))).Bracket();

    // --- [MATCHING]

    [SupportedOSPlatform("macos27.0")]
    public static unsafe IO<CameraPose> Matched(RhinoView view, Seq<(Point3d World, System.Drawing.Point Screen)> pairs) =>
        use(static () => new ViewportInfo()).Bind(matched =>
            from written in Native.Call<Unit>(view.ActiveViewportID, (_, _) => {
                Point3d[] world = [.. pairs.Map(static pair => pair.World)];
                System.Drawing.Point[] screen = [.. pairs.Map(static pair => pair.Screen)];
                fixed (Point3d* points = world)
                fixed (System.Drawing.Point* pixels = screen)
                    return NativeMethods.rasm_rhino_display_perspective_match(view.RuntimeSerialNumber, points, pixels, (nuint)world.Length, (void*)Interop.NativeNonConstPointer(matched));
            })
            from pose in IO.lift(Read(matched))
            select pose).Bracket();

    // --- [MOVES]

    public static IO<Seq<Guid>> Move(RhinoDoc doc, ViewportSet viewports, Func<RhinoViewport, IO<CameraPose>> pose, RedrawPolicy redraw) =>
        Viewports.Edit(doc, viewports, viewport =>
            from posed in pose(viewport)
            from pushed in IO.lift(viewport.PushViewProjection)
            from written in IO.lift(Write(viewport, posed))
            select unit, redraw);

    // --- [EDITS]

    internal static Fin<Unit> Edit(RhinoViewport viewport, Func<ViewportInfo, Fin<Unit>> edit) {
        using ViewportInfo camera = new(viewport);
        return edit(camera).Bind(_ => Applied(viewport, camera));
    }

    public static IO<T> Within<T>(RhinoViewport viewport, Func<ViewportInfo, IO<Unit>> edit, IO<T> body) =>
        from held in use(() => new ViewportInfo(viewport))
        from edited in (from camera in use(() => new ViewportInfo(viewport))
                        from staged in edit(camera)
                        from applied in IO.lift(Applied(viewport, camera))
                        select applied).Bracket()
        from value in body.Finally(IO.lift(() => Applied(viewport, held)))
        select value;

    private static Fin<Unit> Applied(RhinoViewport viewport, ViewportInfo camera) =>
        Fault.Unless(!viewport.LockedProjection, RhinoReason.Unavailable, viewport.Name)
            .Bind(_ => Fault.Unless(viewport.SetViewProjection(camera, updateTargetLocation: false), RhinoReason.Declined, viewport.Name))
            .Map(_ => {
                viewport.SetCameraTarget(camera.TargetPoint, updateCameraLocation: false);
                return unit;
            });
}
