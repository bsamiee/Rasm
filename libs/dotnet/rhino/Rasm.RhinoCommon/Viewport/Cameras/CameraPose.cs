using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [MODELS] --------------------------------------------------------------------------

public closed record CameraLens {
    public sealed record Parallel(double Extent, bool Reflected = false) : CameraLens;

    public sealed record Perspective(double Radians) : CameraLens;

    public sealed record TwoPoint(double Radians, Vector3d Up) : CameraLens;

    // --- [FOCUS]

    public static Fin<double> Radians(UnitsNet.Length focal, double aspect)
        => Lensed(aspect, camera => camera.Camera35mmLensLength = focal.Millimeters.ToDouble(), static camera => camera.CameraAngle);

    public Fin<Option<UnitsNet.Length>> Focal(double aspect)
        => (this switch {
            Parallel => None,
            Perspective { Radians: var radians } => Some(radians),
            TwoPoint { Radians: var radians } => Some(radians),
        })
            .Traverse(radians => Lensed(aspect, camera => camera.CameraAngle = radians, static camera => UnitsNet.Length.FromMillimeters(camera.Camera35mmLensLength)))
            .As();

    private static Fin<T> Lensed<T>(double aspect, Action<ViewportInfo> set, Func<ViewportInfo, T> read) {
        using ViewportInfo camera = new() { FrustumAspect = aspect };
        return Fault.Unless(
                camera.ChangeToPerspectiveProjection(camera.TargetDistance(useFrustumCenterFallback: true), symmetricFrustum: true, camera.Camera35mmLensLength), RhinoReason.Declined, aspect)
            .Map(_ => fun(set)(camera))
            .Map(_ => read(camera));
    }

    // --- [INTERPOLATION]

    internal Option<T> Paired<T>(CameraLens other, Func<Parallel, Parallel, T> parallel, Func<Perspective, Perspective, T> perspective, Func<TwoPoint, TwoPoint, T> twoPoint)
        => this switch {
            Parallel near => Optional(other as Parallel).Filter(far => far.Reflected == near.Reflected).Map(far => parallel(near, far)),
            Perspective near => Optional(other as Perspective).Map(far => perspective(near, far)),
            TwoPoint near => Optional(other as TwoPoint).Map(far => twoPoint(near, far)),
        };

    public Func<double, CameraLens> Toward(CameraLens to)
        => Paired<Func<double, CameraLens>>(
                to,
                parallel: static (near, far) => progress => near with { Extent = double.Lerp(near.Extent, far.Extent, progress) },
                perspective: static (near, far) => progress => new Perspective(double.Lerp(near.Radians, far.Radians, progress)),
                twoPoint: static (near, far) => {
                    Func<double, Vector3d> turned = Turned(near.Up, far.Up);
                    return progress => new TwoPoint(double.Lerp(near.Radians, far.Radians, progress), turned(progress));
                })
            .IfNone(() => progress => progress switch {
                > 0d => to,
                _ => this,
            });

    private static Func<double, Vector3d> Turned(Vector3d from, Vector3d to) {
        Vector3d cross = Vector3d.CrossProduct(from, to);
        double angle = double.Atan2(cross.Length, from * to);
        Vector3d axis = cross.IsTiny() ? new Plane(Point3d.Origin, from).XAxis : cross;
        return progress => Transform.Rotation(progress * angle, axis, Point3d.Origin) * from;
    }
}

public sealed record CameraPose(Plane Frame, Point3d Target, CameraLens Lens) {

    // --- [COMPARISON]

    public bool Matches(CameraPose other, Tolerances tolerances)
        => tolerances.Matches(Frame, other.Frame)
        && (Target - other.Target).SquareLength <= tolerances.Absolute * tolerances.Absolute
        && Lens.Paired(
                other.Lens,
                parallel: (near, far) => Math.Abs(near.Extent - far.Extent) <= tolerances.Absolute,
                perspective: (near, far) => Math.Abs(near.Radians - far.Radians) <= tolerances.Angle,
                twoPoint: (near, far) => Math.Abs(near.Radians - far.Radians) <= tolerances.Angle && near.Up.IsParallelTo(far.Up, tolerances.Angle) is 1)
            .IfNone(noneValue: false);

    // --- [INTERPOLATION]

    public Func<double, Fin<CameraPose>> Toward(CameraPose to) {
        (Point3d near, Point3d far) = (Local, to.Local);
        Func<double, Quaternion> turn = Shortest(Quaternion.Rotation(Plane.WorldXY, Frame), Quaternion.Rotation(Plane.WorldXY, to.Frame));
        Func<double, CameraLens> lens = Lens.Toward(to.Lens);
        return progress => Fault.Unless(turn(progress).GetRotation(out Plane turned), RhinoReason.Invalid, progress)
            .Map(_ => turned with { Origin = Target + progress * (to.Target - Target) })
            .Map(aimed => new CameraPose(
                aimed with { Origin = aimed.PointAt(double.Lerp(near.X, far.X, progress), double.Lerp(near.Y, far.Y, progress), double.Lerp(near.Z, far.Z, progress)) },
                aimed.Origin,
                lens(progress)));
    }

    public Fin<Seq<CameraPose>> Frames(CameraPose to, int count, Func<double, double> progress) {
        Func<double, Fin<CameraPose>> at = Toward(to);
        return toSeq(Enumerable.Range(0, int.Max(count, 1))).Traverse(frame => at(progress(count switch {
            > 1 => frame / (double)(count - 1),
            _ => 1d,
        }))).As();
    }

    private Point3d Local => Transform.PlaneToPlane(Frame with { Origin = Target }, Plane.WorldXY) * Frame.Origin;

    private static Func<double, Quaternion> Shortest(Quaternion from, Quaternion to) {
        Quaternion near = (from.Conjugate * to).A < 0d ? to * -1d : to;
        return progress => Quaternion.Slerp(from, near, progress);
    }

    // --- [CAMERAS]

    public Fin<Unit> Write(ViewportInfo camera)
        => from unlocked in Try.lift(fun(camera.UnlockCamera)).Run()
           from directed in Fault.Unless(camera.SetCameraDirection(-Frame.ZAxis), RhinoReason.Declined, Frame.ZAxis)
           from aimed in Fault.Unless(camera.SetCameraUp(Frame.YAxis), RhinoReason.Declined, Frame.YAxis)
           let distance = Frame.Origin.DistanceTo(Target)
           from projected in Lens switch {
               CameraLens.Parallel parallel =>
                   from changed in Fault.Unless(
                       parallel.Reflected ? camera.ChangeToParallelReflectedProjection() : camera.ChangeToParallelProjection(symmetricFrustum: true), RhinoReason.Declined, parallel)
                   let width = parallel.Extent * Math.Max(1d, camera.FrustumAspect)
                   let height = parallel.Extent * Math.Max(1d, 1d / camera.FrustumAspect)
                   from framed in Fault.Unless(camera.SetFrustum(-width, width, -height, height, camera.FrustumNear, camera.FrustumFar), RhinoReason.Declined, (width, height))
                   select framed,
               CameraLens.Perspective perspective =>
                   Fault.Unless(camera.ChangeToPerspectiveProjection(distance, symmetricFrustum: true, camera.Camera35mmLensLength), RhinoReason.Declined, perspective)
                       .Map(_ => ignore(camera.CameraAngle = perspective.Radians)),
               CameraLens.TwoPoint twoPoint =>
                   Fault.Unless(camera.ChangeToTwoPointPerspectiveProjection(distance, twoPoint.Up, camera.Camera35mmLensLength), RhinoReason.Declined, twoPoint)
                       .Map(_ => ignore(camera.CameraAngle = twoPoint.Radians)),
           }
           from located in Fault.Unless(camera.SetCameraLocation(Frame.Origin), RhinoReason.Declined, Frame.Origin)
           select ignore(camera.TargetPoint = Target);

    internal static Fin<CameraPose> Of(ViewportInfo camera)
        => from frame in Fault.Unless(camera.GetCameraFrame(out Point3d location, out Vector3d x, out Vector3d y, out _), RhinoReason.Invalid, camera.CameraLocation)
               .Map(_ => new Plane(location, x, y))
           from lens in (camera.IsParallelProjection, camera.IsTwoPointPerspectiveProjection) switch {
               (true, _) => Fault.Unless(camera.GetFrustum(out double left, out double right, out double bottom, out double top, out _, out _), RhinoReason.Invalid, camera.FrustumAspect)
                   .Map(_ => (CameraLens)new CameraLens.Parallel(Math.Min(Math.Max(right, -left), Math.Max(top, -bottom)), camera.GetViewScale() is [_, _, < 0d])),
               (false, true) => Fin.Succ<CameraLens>(new CameraLens.TwoPoint(camera.CameraAngle, camera.CameraUp)),
               (false, false) => Fin.Succ<CameraLens>(new CameraLens.Perspective(camera.CameraAngle)),
           }
           select new CameraPose(frame, camera.TargetPoint, lens);

    public static IO<Seq<Guid>> Move(RhinoDoc doc, ViewportSet viewports, Func<RhinoViewport, IO<CameraPose>> pose, Redraw redraw)
        => Viewports.Edit(doc, viewports, viewport =>
            from posed in pose(viewport)
            from pushed in IO.lift(viewport.PushViewProjection)
            from written in IO.lift(Edit(viewport, posed.Write))
            select unit, redraw);

    internal static Fin<Unit> Edit(RhinoViewport viewport, Func<ViewportInfo, Fin<Unit>> edit) {
        using ViewportInfo camera = new(viewport);
        return edit(camera).Bind(_ => Applied(viewport, camera));
    }

    internal static Fin<Unit> Applied(RhinoViewport viewport, ViewportInfo camera)
        => Fault.Unless(!viewport.LockedProjection, RhinoReason.Declined, viewport.Name)
            .Bind(_ => Fault.Unless(viewport.SetViewProjection(camera, updateTargetLocation: false), RhinoReason.Declined, viewport.Name))
            .Map(_ => fun(() => viewport.SetCameraTarget(camera.TargetPoint, updateCameraLocation: false))());
}
