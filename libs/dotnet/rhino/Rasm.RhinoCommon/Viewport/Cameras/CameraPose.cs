using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SensorGate(double WidthMillimeters, double HeightMillimeters) {
    public static SensorGate FullFrame { get; } = new(36d, 24d);

    internal Fin<double> Radius(double aspect)
        => Fault.Unless(WidthMillimeters is > 0d and < double.PositiveInfinity
                && HeightMillimeters is > 0d and < double.PositiveInfinity
                && aspect is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, (this, aspect))
            .Map(_ => 0.5d * double.Min(WidthMillimeters / double.Max(1d, aspect), HeightMillimeters * double.Min(1d, aspect)));
}

public closed record CameraLens {
    public sealed record Parallel(double Extent, bool Reflected = false) : CameraLens;

    public sealed record Perspective(double Radians) : CameraLens;

    public sealed record TwoPoint(double Radians, Vector3d Up) : CameraLens;

    // --- [FOCUS]

    public static Fin<double> Angle(UnitsNet.Length focal, double aspect, SensorGate? gate = null)
        => from radius in (gate ?? SensorGate.FullFrame).Radius(aspect)
           let millimeters = focal.Millimeters.ToDouble()
           from valid in Fault.Unless(millimeters is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, focal)
           select double.Atan2(radius, millimeters);

    public Fin<Option<UnitsNet.Length>> Focal(double aspect, SensorGate? gate = null)
        => Valid.Bind(_ => RadiansOf.Traverse(radians =>
            from radius in (gate ?? SensorGate.FullFrame).Radius(aspect)
            select UnitsNet.Length.FromMillimeters(radius / double.Tan(radians))).As());

    private Option<double> RadiansOf
        => this switch {
            Parallel => None,
            Perspective lens => lens.Radians,
            TwoPoint lens => lens.Radians,
        };

    // --- [PROJECTION]

    internal Fin<Unit> Valid
        => this switch {
            Parallel lens => Fault.Unless(lens.Extent is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, lens),
            TwoPoint { Up.IsValid: false } lens => Fault.Of(RhinoReason.Invalid, lens.Up),
            Perspective or TwoPoint => Fault.Unless(RadiansOf.Exists(static angle => angle is > 0d and < double.Pi / 2d), RhinoReason.OutOfRange, this),
        };

    internal Fin<Unit> Project(ViewportInfo camera, double distance)
        => (this is not Parallel { Reflected: true } && camera.GetViewScale() is [var x, var y, < 0d and var z]
            ? Try.lift(() => camera.SetViewScale(x, y, -z)).Run()
            : unit).Bind(_ => this switch {
                Parallel parallel =>
                    from changed in Fault.Unless(parallel.Reflected ? camera.ChangeToParallelReflectedProjection() : camera.ChangeToParallelProjection(symmetricFrustum: true),
                        RhinoReason.Declined, parallel)
                    let aspect = camera.FrustumAspect
                    let width = parallel.Extent * double.Max(1d, aspect)
                    let height = parallel.Extent * double.Max(1d, 1d / aspect)
                    from framed in Fault.Unless(camera.SetFrustum(-width, width, -height, height, camera.FrustumNear, camera.FrustumFar), RhinoReason.Declined, (width, height))
                    select framed,
                Perspective perspective => Fault.Unless(camera.ChangeToPerspectiveProjection(distance, symmetricFrustum: true, camera.Camera35mmLensLength),
                    RhinoReason.Declined, perspective)
                    .Map(_ => ignore(camera.CameraAngle = perspective.Radians)),
                TwoPoint twoPoint => Fault.Unless(camera.ChangeToTwoPointPerspectiveProjection(distance, twoPoint.Up, camera.Camera35mmLensLength), RhinoReason.Declined, twoPoint)
                    .Map(_ => ignore(camera.CameraAngle = twoPoint.Radians)),
            });

    internal CameraLens Framing(FrustumWindow window)
        => this switch {
            Parallel parallel => parallel with { Extent = double.Min(window.Width, window.Height) / 2d },
            Perspective perspective => perspective with { Radians = double.Atan2(window.Radius, window.Near) },
            TwoPoint twoPoint => twoPoint with { Radians = double.Atan2(window.Radius, window.Near) },
        };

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
        double angle = Vector3d.VectorAngle(from, to);
        Vector3d axis = cross.IsTiny() ? new Plane(Point3d.Origin, from).XAxis : cross;
        return RhinoMath.IsValidDouble(angle)
            ? progress => Transform.Rotation(progress * angle, axis, Point3d.Origin) * from
            : static _ => Vector3d.Unset;
    }
}

public sealed record CameraPose(Plane Frame, Point3d Target, CameraLens Lens) {

    // --- [COMPARISON]

    public bool Matches(CameraPose other, Tolerances tolerances)
        => tolerances.Matches(Frame, other.Frame)
        && (Target - other.Target).SquareLength <= tolerances.Absolute * tolerances.Absolute
        && Lens.Paired(
                other.Lens,
                parallel: (near, far) => double.Abs(near.Extent - far.Extent) <= tolerances.Absolute,
                perspective: (near, far) => double.Abs(near.Radians - far.Radians) <= tolerances.Angle,
                twoPoint: (near, far) => double.Abs(near.Radians - far.Radians) <= tolerances.Angle && near.Up.IsParallelTo(far.Up, tolerances.Angle) is 1)
            .IfNone(noneValue: false);

    // --- [INTERPOLATION]

    public Func<double, Fin<CameraPose>> Toward(CameraPose to) {
        Line offsets = new(Local, to.Local);
        Line targets = new(Target, to.Target);
        Quaternion start = Quaternion.Rotation(Plane.WorldXY, Frame);
        Quaternion end = Quaternion.Rotation(Plane.WorldXY, to.Frame);
        Quaternion nearest = (start.Conjugate * end).A < 0d ? end * -1d : end;
        Func<double, CameraLens> lens = Lens.Toward(to.Lens);
        return progress =>
            from finite in Fault.Unless(double.IsFinite(progress), RhinoReason.OutOfRange, progress)
            from frame in Fault.Unless(Quaternion.Slerp(start, nearest, progress).GetRotation(out Plane turned), RhinoReason.Invalid, progress).Map(_ => turned)
            let target = targets.PointAt(progress)
            let delta = offsets.PointAt(progress)
            select new CameraPose(frame with { Origin = target + (frame.PointAt(delta.X, delta.Y, delta.Z) - frame.Origin) }, target, lens(progress));
    }

    public Fin<Seq<CameraPose>> Frames(CameraPose to, int count, Func<double, double> progress) {
        Func<double, Fin<CameraPose>> at = Toward(to);
        return Fault.Unless(count > 0 && count <= System.Array.MaxLength, RhinoReason.OutOfRange, count)
            .Bind(_ => toSeq(MathNet.Numerics.Generate.LinearSpaced(count, 0d, 1d)).Traverse(share => at(progress(share))).As());
    }

    private Point3d Local => Transform.PlaneToPlane(Frame with { Origin = Target }, Plane.WorldXY) * Frame.Origin;

    // --- [CAMERAS]

    public Fin<CameraPose> Aimed(Point3d location, Point3d target, Vector3d up) {
        Vector3d back = location - target;
        Vector3d across = Vector3d.CrossProduct(up, back);
        Plane frame = across.IsTiny()
            ? new Plane(location, back)
            : new Plane(location, across, Vector3d.CrossProduct(back, across));
        return Fault.Unless(location.IsValid && target.IsValid && back.IsValid && !back.IsTiny()
                && up.IsValid && !up.IsTiny() && frame.IsValid, RhinoReason.Invalid, (location, target, up))
            .Map(_ => this with { Frame = frame, Target = target });
    }

    internal CameraPose Rotated(Transform rotation)
        => new(new Plane(rotation * Frame.Origin, rotation * Frame.XAxis, rotation * Frame.YAxis), rotation * Target, Lens switch {
            CameraLens.TwoPoint twoPoint => twoPoint with { Up = rotation * twoPoint.Up },
            CameraLens.Parallel or CameraLens.Perspective => Lens,
        });

    public Fin<Unit> Write(RhinoViewport viewport) => Edit(viewport, Write);

    public Fin<Unit> Write(ViewportInfo camera)
        => from valid in Fault.Unless(Frame.IsValid && Target.IsValid, RhinoReason.Invalid, (Frame, Target))
           from lens in Lens.Valid
           from unlocked in Try.lift(camera.UnlockCamera).Run()
           from directed in Fault.Unless(camera.SetCameraDirection(-Frame.ZAxis), RhinoReason.Declined, Frame.ZAxis)
           from aimed in Fault.Unless(camera.SetCameraUp(Frame.YAxis), RhinoReason.Declined, Frame.YAxis)
           from projected in Lens.Project(camera, -Frame.DistanceTo(Target))
           from located in Fault.Unless(camera.SetCameraLocation(Frame.Origin), RhinoReason.Declined, Frame.Origin)
           select ignore(camera.TargetPoint = Target);

    internal static Fin<CameraPose> Of(ViewportInfo camera)
        => from frame in Fault.Unless(camera.GetCameraFrame(out Point3d location, out Vector3d x, out Vector3d y, out _), RhinoReason.Invalid, camera.CameraLocation)
               .Map(_ => new Plane(location, x, y))
           from framed in Fault.Unless(camera.IsValidFrustum, RhinoReason.Invalid, camera.FrustumAspect)
           let target = Conversions.Present(camera.TargetPoint).IfNone(() => camera.FrustumCenterPoint(camera.TargetDistance(useFrustumCenterFallback: true)))
           from aimed in Fault.Unless(target.IsValid, RhinoReason.Invalid, target)
           select new CameraPose(frame, target, (camera.IsParallelProjection, camera.IsTwoPointPerspectiveProjection) switch {
               (true, _) => new CameraLens.Parallel(camera.FrustumMinimumDiameter / 2d, camera.GetViewScale() is [_, _, < 0d]),
               (false, true) => new CameraLens.TwoPoint(camera.CameraAngle, camera.CameraUp),
               (false, false) => new CameraLens.Perspective(camera.CameraAngle),
           });

    public static IO<Seq<Guid>> Move(RhinoDoc doc, ViewportSet viewports, Func<RhinoViewport, IO<CameraPose>> pose, Redraw redraw)
        => Viewports.Edit(doc, viewports, viewport =>
            from posed in pose(viewport)
            from camera in use(() => new ViewportInfo(viewport))
            from written in IO.lift(posed.Write(camera))
            from applied in Record(viewport, camera)
            select unit, redraw);

    internal static IO<Unit> Record(RhinoViewport viewport, ViewportInfo camera)
        => from unlocked in IO.lift(Fault.Unless(!viewport.LockedProjection, RhinoReason.Declined, viewport.Name))
           from pushed in IO.lift(viewport.PushViewProjection)
           from applied in IO.lift(() => Applied(viewport, camera)) | @catch(error => Calls.Accepted(viewport.PopViewProjection)
               .MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<Unit>(error))
           select applied;

    internal static Fin<Unit> Edit(RhinoViewport viewport, Func<ViewportInfo, Fin<Unit>> edit) {
        using ViewportInfo camera = new(viewport);
        return edit(camera).Bind(_ => Applied(viewport, camera));
    }

    internal static Fin<Unit> Applied(RhinoViewport viewport, ViewportInfo camera)
        => Fault.Unless(!viewport.LockedProjection, RhinoReason.Declined, viewport.Name)
            .Bind(_ => Fault.Unless(viewport.SetViewProjection(camera, updateTargetLocation: false), RhinoReason.Declined, viewport.Name))
            .Map(_ => {
                viewport.SetCameraTarget(camera.TargetPoint, updateCameraLocation: false);
                return unit;
            });
}
