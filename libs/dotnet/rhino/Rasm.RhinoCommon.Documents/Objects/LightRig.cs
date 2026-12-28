using System.ComponentModel;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using UnitsNet;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record RigEmitter {
    public sealed record PointLight : RigEmitter;

    public sealed record SpotLight(Angle Angle, double HotSpot) : RigEmitter;

    public sealed record DirectionalLight : RigEmitter;

    public sealed record RectangularLight(double Aspect = 1d) : RigEmitter;

    public sealed record LinearLight(Angle Width) : RigEmitter;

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

    public sealed record Frame(Guid Object) : RigBasis;

    public IO<Plane> At(RhinoDoc doc, Point3d focus)
        => this switch {
            World => IO.pure(new Plane(focus, Vector3d.XAxis, Vector3d.ZAxis)),
            View view => IO.lift(() => Conversions.Required(RhinoViewport.FromId(view.Viewport), subject: view.Viewport))
                .Bind(static viewport => Calls.Accepted(() => (viewport.GetCameraFrame(out Plane frame), frame)))
                .Map(frame => frame with { Origin = focus }),
            Frame frame => IO.lift(() => Conversions.Required(doc.Objects.FindId(frame.Object), subject: frame.Object)
                    .Bind(static found => Conversions.Required(Conversions.Present(found.ObjectFrame()))))
                .Map(axes => new Plane(focus, axes.XAxis, axes.ZAxis)),
        };
}

public sealed record LightRig(KeyName Name, RigTarget Target, RigBasis Basis, double Level, Angle Rotation, Angle Elevation, Seq<RigLight> Lights) {

    // --- [PLACEMENT]

    public Seq<(string Slot, LightSpec Spec)> Placed(RigTarget.Fixed target, Plane basis, double metersPerUnit) {
        Transform placing = Transform.Rotation(Rotation.Radians.ToDouble(), basis.YAxis, basis.Origin)
            * Transform.Rotation(-Elevation.Radians.ToDouble(), basis.XAxis, basis.Origin)
            * Transform.PlaneToPlane(Plane.WorldXY, basis);
        return Lights.Map(light => (light.Slot, Spec: Positioned(light, target, placing, metersPerUnit))).Strict();
    }

    private LightSpec Positioned(RigLight light, RigTarget.Fixed target, Transform placing, double metersPerUnit) {
        double reach = light.Distance * target.Radius;
        double meters = reach * metersPerUnit;
        double Span(Angle angle) => 2d * reach * double.Tan(angle.Radians.ToDouble() / 2d);
        double side = Span(light.Size);
        double gain = light.Falloff * new Vector3d(1d, meters, meters * meters);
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
            RigEmitter.LinearLight line => (new LightShape.LinearLight(at - across / 2d, across, Span(line.Width) * rise), gain),
            RigEmitter.AmbientLight => (new LightShape.AmbientLight(), 1d),
        };
        return new(Some(light.Name), Enabled: true, emitted.Shape, light.Color, Level * double.Exp2(light.Stops) * emitted.Scale, light.Power, light.ShadowIntensity, light.Falloff);
    }

    [Description("Lights that shine in a model, each as a rig states it around a subject. One the camera holds stays out")]
    public static IO<Seq<RigLight>> Standing(RhinoDoc doc, RigTarget target, RigBasis basis)
        => from located in Located(doc, target, basis)
           from lights in Objects.Lights.Read(doc)
           select lights.Filter(static light => light.Spec is { Enabled: true, Intensity: > 0d })
               .Choose(light => Standing(light.Spec, located.Target, located.Basis, LengthUnit.Scale(light.Unit, in LengthUnit.Meters))).Strict();

    private static Option<RigLight> Standing(LightSpec light, RigTarget.Fixed target, Plane basis, double metersPerUnit) {
        return light.Shape switch {
            LightShape.PointLight { Space: LightSpace.World } point => Seen(point.Location, 2d * point.Radius, static _ => new RigEmitter.PointLight()),
            LightShape.SpotLight { Space: LightSpace.World } spot => Seen(spot.Location, 2d * spot.Radius, _ => new RigEmitter.SpotLight(spot.Angle, spot.HotSpot)),
            LightShape.RectangularLight face => Seen(face.Location + (face.Length + face.Width) / 2d, face.Length.Length, _ => new RigEmitter.RectangularLight(face.Length.Length / face.Width.Length)),
            LightShape.LinearLight line => Seen(line.Location + line.Length / 2d, line.Length.Length, reach => new RigEmitter.LinearLight(Covered(line.Width.Length, reach))),
            LightShape.DirectionalLight { Space: LightSpace.World } sun => Placed(new RigEmitter.DirectionalLight(), -sun.Direction, (sun.Location - target.Focus).Length, 0d, 1d),
            LightShape.AmbientLight => Placed(new RigEmitter.AmbientLight(), basis.ZAxis, 0d, 0d, 1d),
            LightShape.PointLight or LightShape.SpotLight or LightShape.DirectionalLight => None,
        };

        Option<RigLight> Seen(Point3d at, double side, Func<double, RigEmitter> emitter) {
            Vector3d away = at - target.Focus;
            double meters = away.Length * metersPerUnit;
            return Placed(emitter(away.Length), away, away.Length, side, light.AttenuationVector * new Vector3d(1d, meters, meters * meters));
        }

        Option<RigLight> Placed(RigEmitter emitter, Vector3d away, double reach, double side, double gain)
            => Conversions.Present(away.Unitize() && gain > 0d, away).Map(way => new RigLight(light.Name.IfNone(""), light.Name.IfNone(""), emitter,
                Angle.FromRadians(double.Atan2(way * basis.XAxis, way * basis.ZAxis)), Angle.FromRadians(double.Asin(double.Clamp(way * basis.YAxis, -1d, 1d))),
                reach / target.Radius, Covered(side, reach), double.Log2(light.Intensity / gain), light.Color, light.AttenuationVector) { ShadowIntensity = light.ShadowIntensity, Power = light.Power });

        static Angle Covered(double side, double reach) => Angle.FromRadians(2d * double.Atan2(side / 2d, reach));
    }

    // --- [RECONCILIATION]

    public IO<RowChanges> Reconcile(RhinoDoc doc) => Located(doc, Target, Basis).Bind(located => Reconciled(doc, located));

    private static IO<(RigTarget.Fixed Target, Plane Basis)> Located(RhinoDoc doc, RigTarget subject, RigBasis facing)
        => (from target in subject.Resolved(doc)
            from basis in facing.At(doc, target.Focus)
            select (target, basis)).OnMainThread;

    private IO<RowChanges> Reconciled(RhinoDoc doc, (RigTarget.Fixed Target, Plane Basis) located)
        => Commits.Write(doc,
            from result in Objects.Lights.Reconcile(doc, Name, Placed(located.Target, located.Basis, LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters)))
            from grouped in when(result.Members.Count > 1 && (!result.Changes.Created.IsEmpty || !result.Changes.Removed.IsEmpty || !SameGroup(doc, result.Members)),
                SyncGroup(doc, result.Members)).As()
            select result.Changes);

    private static bool SameGroup(RhinoDoc doc, Seq<Guid> members) {
        Seq<HashSet<int>> groups = members.Choose(id => Conversions.Present(doc.Lights.Find(id, ignoreDeleted: true))
            .Bind(index => Optional(doc.Lights.FindIndex(index)))
            .Map(static light => toHashSet(Conversions.Rows(light.Attributes.GetGroupList())))).Strict();
        return groups.Count == members.Count
            && !groups.IsEmpty
            && groups.Tail.Fold(groups[0], static (shared, next) => shared.Intersect(next)).Count > 0;
    }

    private static IO<Unit> SyncGroup(RhinoDoc doc, Seq<Guid> members)
        => (from client in use(() => new LightManagerSupportClient(doc.RuntimeSerialNumber))
            from lights in use(static () => new LightArray())
            from resolved in IO.lift(() => Calls.Each(members, (id, index) => Conversions.Present(doc.Lights.Find(id, ignoreDeleted: true))
                .Bind(at => Optional(doc.Lights.FindIndex(at)))
                .Map(static light => light.LightGeometry)
                .ToFin(Fault.Of(RhinoReason.Missing, id, index))))
            from appended in IO.lift(() => resolved.Iter(lights.Append))
            from joined in IO.lift(() => client.GroupLights(lights))
            select unit).Bracket();

    // --- [FOLLOWING]

    public IO<Unit> Follow(RhinoDoc doc, string name, Option<Redraw> redraw = default) {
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
                from held in atomIO(initial)
                from watched in watch.PerTurn().Within(_ =>
                    from located in Located(doc, Target, Basis)
                    from prior in held.ValueIO
                    from committed in unless(prior == located, Commits.Commit(doc, name, Reconciled(doc, located), redraw)
                        .Bind(_ => held.SwapIO(_ => located)).Map(unit)).As()
                    select unit)
                select unit,
            None: static () => IO.pure(unit));
    }

    private static HostEvent<Unit> Touched(RhinoDoc doc, HashSet<Guid> ids)
        => DocumentEvents.ObjectReplacing.In(doc).Choose(args => Conversions.Present(ids.Contains(args.ObjectId), unit))
            + DocumentEvents.ObjectDeleted.In(doc).Choose(args => Conversions.Present(ids.Contains(args.ObjectId), unit))
            + DocumentEvents.ObjectUndeleted.In(doc).Choose(args => Conversions.Present(ids.Contains(args.ObjectId), unit))
            + DocumentEvents.ObjectsTransformed.In(doc).Choose(args => Conversions.Present(args.ObjectIds.Exists(ids.Contains) || args.GripOwnerIds.Exists(ids.Contains), unit));

    private static HostEvent<Unit> ViewMoved(RhinoDoc doc, Guid viewport)
        => HostEvent.Of<ViewEventArgs>(static h => RhinoView.Modified += h, static h => RhinoView.Modified -= h)
            .Choose(args => Conversions.Present(
                args.View is { } view
                && view.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber
                && (view.MainViewport.Id == viewport || (view is RhinoPageView page && Conversions.Rows(page.GetDetailViews()).Exists(detail => detail.Viewport.Id == viewport))),
                unit));
}
