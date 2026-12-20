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
    public sealed record Parallel(double Extent, bool Reflected = false) : CameraLens {
        public Vector3d Scale { get; init; } = new(1d, 1d, 1d);
    }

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
            Parallel lens => Fault.Unless(lens.Extent is > 0d and < double.PositiveInfinity && lens.Scale.IsValid
                && double.Abs(lens.Scale.X) > RhinoMath.ZeroTolerance && double.Abs(lens.Scale.Y) > RhinoMath.ZeroTolerance
                && lens.Scale.Z > RhinoMath.ZeroTolerance, RhinoReason.OutOfRange, lens),
            TwoPoint { Up.IsValid: false } lens => Fault.Of(RhinoReason.Invalid, lens.Up),
            Perspective or TwoPoint => Fault.Unless(RadiansOf.Exists(static angle => angle is > 0d and < double.Pi / 2d), RhinoReason.OutOfRange, this),
        };

    internal Fin<Unit> Project(ViewportInfo camera, double distance)
        => this switch {
            Parallel lens =>
                from changed in Fault.Unless(camera.ChangeToParallelProjection(symmetricFrustum: true), RhinoReason.Declined, lens)
                let aspect = camera.FrustumAspect
                let width = lens.Extent * double.Max(1d, aspect)
                let height = lens.Extent * double.Max(1d, 1d / aspect)
                from framed in Fault.Unless(camera.SetFrustum(-width, width, -height, height, camera.FrustumNear, camera.FrustumFar), RhinoReason.Declined, (width, height))
                from scaled in Try.lift(() => camera.SetViewScale(lens.Scale.X, lens.Scale.Y, lens.Reflected ? -lens.Scale.Z : lens.Scale.Z)).Run()
                select scaled,
            Perspective lens => Fault.Unless(camera.ChangeToPerspectiveProjection(distance, symmetricFrustum: true, camera.Camera35mmLensLength), RhinoReason.Declined, lens)
                .Map(_ => ignore(camera.CameraAngle = lens.Radians)),
            TwoPoint lens => Fault.Unless(camera.ChangeToTwoPointPerspectiveProjection(distance, lens.Up, camera.Camera35mmLensLength), RhinoReason.Declined, lens)
                .Map(_ => ignore(camera.CameraAngle = lens.Radians)),
        };

    internal static CameraLens Of(ViewportInfo camera, Plane frame)
        => camera.IsParallelProjection && camera.GetViewScale() is [var x, var y, var z]
            ? new Parallel(camera.FrustumMinimumDiameter / 2d, z < 0d) { Scale = new Vector3d(x, y, double.Abs(z)) }
            : camera.IsTwoPointPerspectiveProjection || (camera.IsCameraUpLocked && !camera.IsFrustumTopBottomSymmetric)
                ? new TwoPoint(camera.CameraAngle, frame.YAxis)
                : new Perspective(camera.CameraAngle);

    internal CameraLens Framing(FrustumWindow window)
        => this switch {
            Parallel parallel => parallel with { Extent = double.Min(window.Width, window.Height) / 2d },
            Perspective perspective => perspective with { Radians = double.Atan2(window.Radius, window.Near) },
            TwoPoint twoPoint => twoPoint with { Radians = double.Atan2(window.Radius, window.Near) },
        };

    // --- [INTERPOLATION]

    internal Option<T> Paired<T>(CameraLens other, Func<Parallel, Parallel, T> parallel, Func<Perspective, Perspective, T> perspective, Func<TwoPoint, TwoPoint, T> twoPoint)
        => this switch {
            Parallel near => Optional(other as Parallel).Filter(far => far.Reflected == near.Reflected && near.Scale == far.Scale).Map(far => parallel(near, far)),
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
            .IfNone(() => progress => progress > 0d ? to : this);

    private static Func<double, Vector3d> Turned(Vector3d from, Vector3d to) {
        return from.Unitize() && to.Unitize() ? Turn() : static _ => Vector3d.Unset;

        Func<double, Vector3d> Turn() {
            Vector3d cross = Vector3d.CrossProduct(from, to);
            double angle = double.Atan2(cross.Length, from * to);
            Vector3d axis = cross.Unitize() ? cross : new Plane(Point3d.Origin, from).XAxis;
            return progress => Transform.Rotation(progress * angle, axis, Point3d.Origin) * from;
        }
    }
}

public sealed record CameraPose(Plane Frame, Point3d Target, CameraLens Lens) {

    // --- [COMPARISON]

    public bool Matches(CameraPose other, Tolerances tolerances)
        => tolerances.Matches(Frame, other.Frame)
        && Target.DistanceTo(other.Target) <= tolerances.Absolute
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
            let basis = frame with { Origin = target }
            select new CameraPose(frame with { Origin = basis.PointAt(delta.X, delta.Y, delta.Z) }, target, lens(progress));
    }

    public Fin<Seq<CameraPose>> Frames(CameraPose to, int count, Func<double, double> progress) {
        Func<double, Fin<CameraPose>> at = Toward(to);
        return Fault.Unless(count > 0 && count <= System.Array.MaxLength, RhinoReason.OutOfRange, count)
            .Bind(_ => toSeq(MathNet.Numerics.Generate.LinearSpaced(count, 0d, 1d)).Traverse(share => at(progress(share))).As());
    }

    private Point3d Local => (Frame with { Origin = Target }).RemapToPlaneSpace(Frame.Origin, out Point3d local) ? local : Point3d.Unset;

    // --- [CAMERAS]

    public Fin<CameraPose> Aimed(Point3d location, Point3d target, Vector3d up) {
        Vector3d back = location - target;
        return from valid in Fault.Unless(location.IsValid && target.IsValid && back.Unitize() && up.Unitize(), RhinoReason.Invalid, (location, target, up))
               let across = Vector3d.CrossProduct(up, back)
               let plane = Lens is CameraLens.TwoPoint ? new Plane(location, across, up)
                   : across.IsTiny() ? new Plane(location, back) : new Plane(location, across, Vector3d.CrossProduct(back, across))
               from frame in Conversions.Present(plane).ToFin(Fault.Of(RhinoReason.Invalid, (location, target, up)))
               select this with { Frame = frame, Target = target, Lens = Lens is CameraLens.TwoPoint two ? two with { Up = frame.YAxis } : Lens };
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
           let turn = Transform.Rotation(camera.CameraX, camera.CameraY, camera.CameraZ, Frame.XAxis, Frame.YAxis, Frame.ZAxis)
           from aimed in Fault.Unless(camera.SetCameraLocation(Point3d.Origin) && camera.TransformCamera(turn), RhinoReason.Declined, Frame)
           from projected in Lens.Project(camera, -Frame.DistanceTo(Target))
           from located in Fault.Unless(camera.SetCameraLocation(Frame.Origin), RhinoReason.Declined, Frame.Origin)
           select ignore(camera.TargetPoint = Target);

    internal static Fin<CameraPose> Of(ViewportInfo camera)
        => from frame in Fault.Unless(camera.GetCameraFrame(out Point3d location, out Vector3d x, out Vector3d y, out _), RhinoReason.Invalid, camera.CameraLocation)
               .Map(_ => new Plane(location, x, y))
           from framed in Fault.Unless(camera.IsValidFrustum, RhinoReason.Invalid, camera.FrustumAspect)
           let target = Conversions.Present(camera.TargetPoint).IfNone(() => camera.FrustumCenterPoint(camera.TargetDistance(useFrustumCenterFallback: true)))
           from aimed in Fault.Unless(target.IsValid, RhinoReason.Invalid, target)
           select new CameraPose(frame, target, CameraLens.Of(camera, frame));

    public static IO<Seq<Guid>> Move(RhinoDoc doc, ViewportSet viewports, Func<RhinoViewport, IO<CameraPose>> pose, Redraw redraw)
        => Viewports.Edit(doc, viewports, viewport => pose(viewport).Bind(next => IO.lift(() => Edit(viewport, next.Write, record: true))), redraw);

    internal static Fin<Unit> Edit(RhinoViewport viewport, Func<ViewportInfo, Fin<Unit>> edit, bool record = false) {
        using ViewportInfo camera = new(viewport);
        return edit(camera).Bind(_ => Applied(viewport, camera, record));
    }

    internal static Fin<Unit> Applied(RhinoViewport viewport, ViewportInfo camera, bool record = false)
        => from unlocked in Fault.Unless(!viewport.LockedProjection, RhinoReason.Declined, viewport.Name)
           from pushed in record ? Try.lift(viewport.PushViewProjection).Run() : Fin.Succ(unit)
           from applied in Try.lift(() => Fault.Unless(viewport.SetViewProjection(camera, updateTargetLocation: false), RhinoReason.Declined, viewport.Name).Map(_ => {
               viewport.SetCameraTarget(camera.TargetPoint, updateCameraLocation: false);
               return unit;
           })).Run().MapFail(error => !record || viewport.PopViewProjection() ? error : Error.Many(error, Fault.Of(RhinoReason.Declined, viewport.Name)))
           select applied;
}
