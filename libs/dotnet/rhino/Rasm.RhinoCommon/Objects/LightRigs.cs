using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using UnitsNet;

namespace Rasm.RhinoCommon.Objects;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record RigEmitter {
    public sealed record PointLight : RigEmitter;

    public sealed record SpotLight(Angle Angle, double HotSpot) : RigEmitter;

    public sealed record DirectionalLight : RigEmitter;

    public sealed record RectangularLight : RigEmitter;
}

public sealed record RigLight(string Slot, string Name, RigEmitter Emitter, Angle Azimuth, Angle Elevation, double Distance, Angle Size, double Stops, LightColor Color, Vector3d Falloff) {
    public double ShadowIntensity { get; init; } = 1d;

    public Option<LightPower> Power { get; init; }
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record RigTarget {
    public sealed record Subjects(IterableNE<Guid> Ids) : RigTarget;

    public sealed record Fixed(Point3d Focus, double Radius) : RigTarget;

    public IO<Fixed> Resolved(RhinoDoc doc)
        => Switch(
            doc,
            subjects: static (document, subjects) =>
                from found in new ObjectTarget.Ids(toSeq(subjects.Ids)).Objects(document)
                from box in Products.Accepted(() => (RhinoObject.GetTightBoundingBox(found, out BoundingBox bounds), bounds))
                select new Fixed(box.Center, box.Diagonal.Length / 2d),
            @fixed: static (_, held) => IO.pure(held));
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record RigBasis {
    public sealed record World : RigBasis;

    public sealed record View(ViewportTarget Target) : RigBasis;

    public sealed record Frame(Guid Object) : RigBasis;

    public IO<Plane> At(RhinoDoc doc, Point3d focus)
        => Switch(
            (Document: doc, Focus: focus),
            world: static (state, _) => IO.pure(new Plane(state.Focus, Vector3d.XAxis, Vector3d.ZAxis)),
            view: static (state, view) => Viewports.With(state.Document, view.Target, static row => Products.Accepted(() => (row.Viewport.GetCameraFrame(out Plane frame), frame)))
                .Map(frame => frame with { Origin = state.Focus }),
            frame: static (state, frame) => IO.lift(() => Conversions.Required(state.Document.Objects.FindId(frame.Object)).Bind(static found => Conversions.Required(Conversions.Present(found.ObjectFrame()))))
                .Map(axes => new Plane(state.Focus, axes.XAxis, axes.ZAxis)));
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
        double side = 2d * reach * Math.Tan(light.Size.Radians.ToDouble() / 2d);
        Transform facing = placing
            * Transform.Rotation(light.Azimuth.Radians.ToDouble(), Vector3d.YAxis, Point3d.Origin)
            * Transform.Rotation(-light.Elevation.Radians.ToDouble(), Vector3d.XAxis, Point3d.Origin);
        Point3d at = facing * new Point3d(0d, 0d, reach);
        (LightShape shape, double gain) = light.Emitter.Switch<(Point3d At, Vector3d Aim, double Side, Angle Size, double Gain, Vector3d Across, Vector3d Rise), (LightShape, double)>(
            (at, target.Focus - at, side, light.Size, light.Falloff * new Vector3d(1d, meters, meters * meters), side * (facing * Vector3d.XAxis), side * (facing * Vector3d.YAxis)),
            pointLight: static (state, _) => (new LightShape.PointLight(state.At, state.Side / 2d, CameraRelative: false), state.Gain),
            spotLight: static (state, spot) => (new LightShape.SpotLight(state.At, state.Aim, spot.Angle, spot.HotSpot, state.Side / 2d, CameraRelative: false), state.Gain),
            directionalLight: static (state, _) => (new LightShape.DirectionalLight(state.At, state.Aim, state.Size, CameraRelative: false), 1d),
            rectangularLight: static (state, _) => (new LightShape.RectangularLight(state.At - state.Across / 2d - state.Rise / 2d, state.Across, state.Rise, state.Aim), state.Gain));
        return new(Some(light.Name), Enabled: true, shape, light.Color, Level * double.Exp2(light.Stops) * gain, light.Power, light.ShadowIntensity, light.Falloff);
    }

    // --- [RECONCILIATION]

    public IO<Committed<RowChanges>> Reconcile(RhinoDoc doc, string undo, RedrawPolicy redraw)
        => Located(doc).Bind(located => Reconcile(doc, located, undo, redraw));

    private IO<(RigTarget.Fixed Target, Plane Basis)> Located(RhinoDoc doc)
        => from target in Target.Resolved(doc)
           from basis in Basis.At(doc, target.Focus)
           select (target, basis);

    private IO<Committed<RowChanges>> Reconcile(RhinoDoc doc, (RigTarget.Fixed Target, Plane Basis) located, string undo, RedrawPolicy redraw)
        => Commits.Commit(doc, undo, redraw,
            from changes in Objects.Lights.Reconcile(doc, Name, Placed(located.Target, located.Basis, LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters)))
            from grouped in unless(changes.Created.IsEmpty, Grouped(doc)).As()
            select changes);

    private IO<Unit> Grouped(RhinoDoc doc)
        => (from client in use(() => new LightManagerSupportClient(doc.RuntimeSerialNumber))
            from lights in use(static () => new LightArray())
            from found in Objects.Lights.Slotted(doc, Name)
            from appended in IO.lift(() => found.Iter(row => lights.Append(row.Light.LightGeometry)))
            from joined in IO.lift(() => client.GroupLights(lights))
            select unit).Bracket();

    // --- [FOLLOWING]

    public IO<Unit> Follow(RhinoDoc doc, string undo, RedrawPolicy redraw)
        => toHashSet(
                Target.Switch(subjects: static subjects => toSeq(subjects.Ids), @fixed: static _ => [])
                + Basis.Switch(world: static _ => Seq<Guid>(), view: static _ => [], frame: static frame => [frame.Object])) is { IsEmpty: false } followed
            ? Following(doc, followed, undo, redraw)
            : IO.pure(unit);

    private IO<Unit> Following(RhinoDoc doc, HashSet<Guid> followed, string undo, RedrawPolicy redraw)
        => from initial in Located(doc)
           from previous in IO.lift(() => Ref(initial))
           from watched in Touched(doc.RuntimeSerialNumber, followed).Coalesced(static _ => unit, static _ => unit).Attach(_ =>
               from located in Located(doc)
               from prior in previous.Exchange(_ => located)
               from reconciled in when(prior != located, Reconcile(doc, located, undo, redraw).Map(unit)).As()
               select unit)
           select unit;

    private static HostEvent<Unit> Touched(uint serial, HashSet<Guid> ids)
        => Subscriptions.Merged(
            Subscriptions.Watched<RhinoReplaceObjectEventArgs>(static (watcher, h) => watcher.ReplaceRhinoObject += h).Documents(static args => args.DocumentSerialNumber).In(serial)
                .Choose(args => Conversions.Present(ids.Contains(args.ObjectId), unit)),
            Subscriptions.Watched<RhinoObjectEventArgs>(static (watcher, h) => {
                watcher.DeleteRhinoObject += h;
                watcher.UndeleteRhinoObject += h;
            })
                .Documents(static args => args.TheObject?.Document).In(serial).Choose(args => Conversions.Present(ids.Contains(args.ObjectId), unit)),
            RhinoObjects.Transformed.In(serial).Choose(args => Conversions.Present(args.ObjectIds.Exists(ids.Contains) || args.GripOwnerIds.Exists(ids.Contains), unit)));
}
