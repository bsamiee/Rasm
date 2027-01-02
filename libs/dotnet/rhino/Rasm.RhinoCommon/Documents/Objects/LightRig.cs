using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using UnitsNet;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record RigEmitter {
    public sealed record PointLight : RigEmitter;
    public sealed record SpotLight(Angle Angle, double HotSpot) : RigEmitter;
    public sealed record DirectionalLight : RigEmitter;
    public sealed record RectangularLight(double Aspect = 1d) : RigEmitter;
    public sealed record LinearLight(Angle Width, Option<Vector3d> Direction = default) : RigEmitter;
    public sealed record AmbientLight : RigEmitter;
}

public sealed record RigLight(string Slot, string Name, RigEmitter Emitter, Angle Azimuth, Angle Elevation, double Distance, Angle Size, double Stops, LightColor Color, Vector3d Falloff) {
    public double ShadowIntensity { get; init; } = 1d;
    public Option<LightPower> Power { get; init; }
}

public closed record RigTarget {
    public sealed record Subjects(IterableNE<Guid> Ids) : RigTarget;
    public sealed record Fixed(Point3d Focus, double Radius) : RigTarget;

    public IO<Fixed> Resolved(RhinoDoc doc)
        => this switch {
            Subjects subjects =>
                from found in new ObjectTarget.Ids(toSeq(subjects.Ids)).In(doc)
                from box in Calls.Accepted(() => (RhinoObject.GetTightBoundingBox(found, out BoundingBox bounds), bounds))
                select new Fixed(box.Center, box.Diagonal.Length / 2d),
            Fixed held => IO.pure(held),
        };
}

public closed record RigBasis {
    public sealed record World : RigBasis;
    public sealed record View(Guid Viewport) : RigBasis;
    public sealed record Frame(Guid Object, bool YUp = false) : RigBasis;

    public IO<Plane> At(RhinoDoc doc, Point3d focus)
        => this switch {
            World => IO.pure(new Plane(focus, Vector3d.XAxis, Vector3d.ZAxis)),
            View view => IO.lift(() => Viewports.Read(doc, view.Viewport, static row => Some((row.Viewport.GetCameraFrame(out Plane frame), frame)))
                    .ToFin(Fault.Of(RhinoReason.Missing, view.Viewport)))
                .Bind(static result => Calls.Accepted(() => result, nameof(RhinoViewport.GetCameraFrame)))
                .Map(frame => frame with { Origin = focus }).OnMainThread,
            Frame frame => IO.lift(() => Conversions.Required(doc.Objects.FindId(frame.Object), subject: frame.Object)
                    .Bind(static found => Conversions.Required(Conversions.Present(found.ObjectFrame()))))
                .Map(axes => new Plane(focus, axes.XAxis, frame.YUp ? axes.YAxis : axes.ZAxis)).OnMainThread,
        };
}

public sealed record LightRig(KeyName Name, RigTarget Target, RigBasis Basis, double Level, Angle Rotation, Angle Elevation, Seq<RigLight> Lights) {
    private static IO<(RigTarget.Fixed Target, Plane Basis)> Located(RhinoDoc doc, RigTarget subject, RigBasis facing)
        => (from target in subject.Resolved(doc)
            from basis in facing.At(doc, target.Focus)
            select (target, basis)).OnMainThread;

    // --- [PLACEMENT]

    public Seq<(string Slot, LightSpec Spec)> Placed(RigTarget.Fixed target, Plane basis, double metersPerUnit) {
        Transform placing = Transform.Rotation(Rotation.Radians.ToDouble(), basis.YAxis, basis.Origin)
            * Transform.Rotation(-Elevation.Radians.ToDouble(), basis.XAxis, basis.Origin)
            * Transform.PlaneToPlane(Plane.WorldXY, basis);
        return Lights.Map(light => (light.Slot, Spec: Positioned(light, target, placing, metersPerUnit))).Strict();
    }

    private LightSpec Positioned(RigLight light, RigTarget.Fixed target, Transform placing, double metersPerUnit) {
        double reach = light.Distance * target.Radius;
        double Span(Angle angle) => 2d * reach * double.Tan(angle.Radians.ToDouble() / 2d);
        double side = Span(light.Size);
        double gain = Faded(light.Falloff, reach * metersPerUnit);
        Transform facing = placing
            * Transform.Rotation(light.Azimuth.Radians.ToDouble(), Vector3d.YAxis, Point3d.Origin)
            * Transform.Rotation(-light.Elevation.Radians.ToDouble(), Vector3d.XAxis, Point3d.Origin);
        Point3d at = facing * new Point3d(0d, 0d, reach);
        Vector3d across = side * (facing * Vector3d.XAxis);
        Vector3d rise = facing * Vector3d.YAxis;
        (LightShape Shape, double Scale) emitted = light.Emitter switch {
            RigEmitter.PointLight => (new LightShape.PointLight(at, side / 2d), gain),
            RigEmitter.SpotLight spot => (new LightShape.SpotLight(at, target.Focus - at, spot.Angle, spot.HotSpot, side / 2d), gain),
            RigEmitter.DirectionalLight => (new LightShape.DirectionalLight(at, target.Focus - at), 1d),
            RigEmitter.RectangularLight face => (new LightShape.RectangularLight(at - (across + side / face.Aspect * rise) / 2d, across, side / face.Aspect * rise, target.Focus - at), gain),
            RigEmitter.LinearLight line => (new LightShape.LinearLight(at - across / 2d, across, Span(line.Width) * rise,
                line.Direction.Map(direction => placing * direction * target.Radius).IfNone(target.Focus - at)), gain),
            RigEmitter.AmbientLight => (new LightShape.AmbientLight(), 1d),
        };
        return new(Some(light.Name), Enabled: true, emitted.Shape, light.Color, Level * double.Exp2(light.Stops) * emitted.Scale, light.Power, light.ShadowIntensity, light.Falloff);
    }

    private static double Faded(Vector3d falloff, double meters) => falloff * new Vector3d(1d, meters, meters * meters);

    public static IO<Seq<RigLight>> Standing(RhinoDoc doc, RigTarget target, RigBasis basis)
        => from located in Located(doc, target, basis)
           from camera in IO.lift(() => basis is RigBasis.View view
               ? Viewports.Read(doc, view.Viewport, static row => Some(row.Viewport.GetTransform(CoordinateSystem.Camera, CoordinateSystem.World))).Filter(static world => world.IsValid)
               : Option<Transform>.None).OnMainThread
           from lights in Objects.Lights.Read(doc)
           select lights.Filter(static light => light.Spec is { Enabled: true, Intensity: > 0d })
               .Choose(light => Standing(light.Spec, located.Target, located.Basis, camera, LengthUnit.Scale(light.Unit, in LengthUnit.Meters))).Strict();

    private static Option<RigLight> Standing(LightSpec light, RigTarget.Fixed target, Plane basis, Option<Transform> camera, double metersPerUnit) {
        return light.Shape switch {
            LightShape.PointLight point => Seen(2d * point.Radius, static _ => new RigEmitter.PointLight(), camera.Map(world => world * point.Location)),
            LightShape.SpotLight spot => Seen(2d * spot.Radius, _ => new RigEmitter.SpotLight(spot.Angle, spot.HotSpot), camera.Map(world => world * spot.Location)),
            LightShape.RectangularLight face => Seen(face.Length.Length, _ => new RigEmitter.RectangularLight(face.Length.Length / face.Width.Length)),
            LightShape.LinearLight line => Seen(line.Length.Length,
                reach => new RigEmitter.LinearLight(Covered(line.Width.Length, reach), Transform.PlaneToPlane(basis, Plane.WorldXY) * line.Direction / target.Radius)),
            LightShape.DirectionalLight sun => (sun.Space is LightSpace.Camera ? camera : Some(Transform.Identity)).Bind(world =>
                Placed(new RigEmitter.DirectionalLight(), -(world * sun.Direction), (world * sun.Location - target.Focus).Length, 0d, 1d)),
            LightShape.AmbientLight => Placed(new RigEmitter.AmbientLight(), basis.ZAxis, 0d, 0d, 1d),
        };

        Option<RigLight> Seen(double side, Func<double, RigEmitter> emitter, Option<Point3d> projected = default)
            => (light.Shape.Center || projected).Map(at => at - target.Focus).Bind(away =>
                Placed(emitter(away.Length), away, away.Length, side, Faded(light.AttenuationVector, away.Length * metersPerUnit)));

        Option<RigLight> Placed(RigEmitter emitter, Vector3d away, double reach, double side, double gain)
            => Conversions.Present(away.Unitize() && gain > 0d, away).Map(way => new RigLight(Conversions.Unset(light.Name), Conversions.Unset(light.Name), emitter,
                Angle.FromRadians(double.Atan2(way * basis.XAxis, way * basis.ZAxis)), Angle.FromRadians(double.Asin(double.Clamp(way * basis.YAxis, -1d, 1d))),
                reach / target.Radius, Covered(side, reach), double.Log2(light.Intensity / gain), light.Color, light.AttenuationVector) { ShadowIntensity = light.ShadowIntensity, Power = light.Power });

        static Angle Covered(double side, double reach) => Angle.FromRadians(2d * double.Atan2(side / 2d, reach));
    }

    // --- [RECONCILIATION]

    public IO<RowChanges> Reconcile(RhinoDoc doc, Option<ObjectAttributes> attributes = default)
        => Located(doc, Target, Basis).Bind(located => Reconciled(doc, located, attributes));

    private IO<RowChanges> Reconciled(RhinoDoc doc, (RigTarget.Fixed Target, Plane Basis) located, Option<ObjectAttributes> attributes)
        => Commits.Write(doc,
            from result in Objects.Lights.Reconcile(doc, Name, Placed(located.Target, located.Basis, LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters)), attributes)
            from grouped in when(result.Members.Count > 1 && (!result.Changes.Created.IsEmpty || !result.Changes.Removed.IsEmpty || !SameGroup(doc, result.Members)),
                Groups.Created(doc, result.Members).Map(unit)).As()
            select result.Changes);

    private static bool SameGroup(RhinoDoc doc, Seq<Guid> members) {
        Seq<HashSet<int>> groups = members.Map(id => toHashSet(Objects.Lights.Found(doc, id).ToSeq().Bind(static light => Conversions.Rows(light.Attributes.GetGroupList())))).Strict();
        return groups.Tail.Fold(groups[0], static (shared, next) => shared.Intersect(next)).Count > 0;
    }

    // --- [FOLLOWING]

    public IO<Unit> Follow(RhinoDoc doc, string name, Option<Redraw> redraw = default, Option<ObjectAttributes> attributes = default) {
        HashSet<Guid> followed = toHashSet(Target switch {
            RigTarget.Subjects subjects => toSeq(subjects.Ids),
            RigTarget.Fixed => Seq<Guid>(),
        } + Basis switch {
            RigBasis.Frame frame => Seq(frame.Object),
            RigBasis.World or RigBasis.View => Seq<Guid>(),
        });
        Option<HostEvent<Unit>> trigger = (followed.IsEmpty, Basis) switch {
            (true, RigBasis.World or RigBasis.Frame) => None,
            (true, RigBasis.View view) => Some(ViewMoved(doc, view.Viewport)),
            (false, RigBasis.View view) => Some(Touched(doc, followed) + ViewMoved(doc, view.Viewport)),
            (false, RigBasis.World or RigBasis.Frame) => Some(Touched(doc, followed)),
        };
        return trigger.Match(
            Some: watch =>
                from initial in Located(doc, Target, Basis)
                from retained in Scopes.Acquired(IO.lift(() => attributes.Map(static source => source.Duplicate())))
                from held in atomIO(initial)
                from watched in watch.Signal(perTurn: true).Within(_ =>
                    from located in Located(doc, Target, Basis)
                    from prior in held.ValueIO
                    from committed in unless(prior == located, Commits.Commit(doc, name, Reconciled(doc, located, retained), redraw)
                        .Bind(_ => held.SwapIO(_ => located)).Map(unit)).As()
                    select unit)
                select unit,
            None: static () => IO.pure(unit));
    }

    private static HostEvent<Unit> Touched(RhinoDoc doc, HashSet<Guid> ids)
        => DocumentEvents.ObjectReplacing.In(doc).Choose(args => Conversions.Present(ids.Contains(args.ObjectId), unit))
            + DocumentEvents.AttributesChanged.In(doc).Choose(args => Conversions.Present(ids.Contains(args.RhinoObject.Id), unit))
            + (DocumentEvents.ObjectDeleted.In(doc) + DocumentEvents.ObjectUndeleted.In(doc)).Choose(args => Conversions.Present(ids.Contains(args.ObjectId), unit))
            + DocumentEvents.ObjectsTransformed.In(doc).Choose(args => Conversions.Present((args.Objects + args.GripOwners).Exists(row => ids.Contains(row.Id)), unit));

    private static HostEvent<Unit> ViewMoved(RhinoDoc doc, Guid viewport)
        => Viewports.Modified.In(doc).Choose(args => Conversions.Present(args.View is { } view &&
            (view.MainViewport.Id == viewport || (view is RhinoPageView && doc.Objects.FindId(viewport) is DetailViewObject detail &&
                detail.ParentPageView?.RuntimeSerialNumber == view.RuntimeSerialNumber)), unit));
}
