using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ObjectMorphMode {
    public static readonly ObjectMorphMode Deform = new();
    public static readonly ObjectMorphMode Rigid = new();
}

[SmartEnum]
public sealed partial class MorphPlacement {
    public static readonly MorphPlacement InPlace = new(replaces: true);
    public static readonly MorphPlacement Copy = new(replaces: false);

    internal bool Replaces { get; }
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Deformed<T>(Morph Morph) : GeometryEdit<T> where T : GeometryBase {
    public override Step<T> Stepped(Conditions conditions)
        => Step.Then<T>(copy => copy switch {
            Surface surface and not Extrusion when !Morph.PreserveStructure =>
                (from brep in Products.Acquired(Products.Of(surface.ToBrep))
                 from moved in Moved(conditions, brep)
                 from face in Products.Transfer(Products.Of(moved.Faces[0].DuplicateSurface), static surface => IO.lift(Conversions.Cast<T>(surface, surface.ObjectType)))
                 select face).Bracket(),
            Curve curve and not NurbsCurve when !Morph.PreserveStructure =>
                Products.Transfer(Products.Of(curve.ToNurbsCurve), nurbs => Moved(conditions, nurbs).Bind(moved => IO.lift(Conversions.Cast<T>(moved, moved.ObjectType)))),
            _ => Step.Deformable<T>().Run(copy).Bind(staged => ReferenceEquals(copy, staged)
                ? Moved(conditions, staged)
                : Products.Transfer(IO.pure(staged), held => Moved(conditions, held))),
        });

    private IO<TStaged> Moved<TStaged>(Conditions conditions, TStaged staged) where TStaged : GeometryBase
        => from morphable in IO.lift(() => Fault.Unless(SpaceMorph.IsMorphable(staged), RhinoReason.Mismatched, staged.ObjectType))
           from applied in Morph.Applied(conditions, [staged])
           from valid in IO.lift(() => staged.IsValidWithLog(out string log) ? Fin.Succ(staged) : Fault.Of(RhinoReason.Invalid, staged.ObjectType, inner: Error.New(log)))
           select valid;
}

public sealed record Transformed<T>(Transform By) : GeometryEdit<T> where T : GeometryBase {
    public override Step<T> Stepped(Conditions conditions) => Step.Transformed<T>(By);
}

public sealed record Smoothing(double Factor) {
    public (bool X, bool Y, bool Z) Axes { get; init; } = (true, true, true);

    public bool FixBoundaries { get; init; } = true;

    public SmoothingCoordinateSystem CoordinateSystem { get; init; }

    public Plane Plane { get; init; } = Plane.WorldXY;

    public Step<Curve> Curves => Smoothed<Curve>(curve => curve.Smooth(Factor, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane));

    public Step<Surface> Surfaces => Smoothed<Surface>(surface => surface.Smooth(Factor, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane));

    public Step<Mesh> Meshes(int iterations, Seq<int> vertices)
        => Step.Write<Mesh>(mesh =>
            from valid in IO.lift(Validated)
            from count in IO.lift(Fault.Unless(iterations > 0, RhinoReason.OutOfRange, iterations))
            from held in IO.lift(() => mesh.Within(ComponentIndexType.MeshVertex, vertices))
            from smoothed in Products.Accepted(() => held.IsEmpty
                ? mesh.Smooth(Factor, iterations, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane)
                : mesh.Smooth(held, Factor, iterations, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane))
            select unit);

    private Fin<Unit> Validated
        => Conversions.Known(CoordinateSystem).Bind(system => Fault.Unless(double.IsFinite(Factor), RhinoReason.OutOfRange, Factor)
            .Bind(_ => Fault.Unless(system is not SmoothingCoordinateSystem.CPlane || Plane.IsValid, RhinoReason.Invalid, Plane)));

    private Step<T> Smoothed<T>(Func<T, T?> smooth) where T : GeometryBase
        => Step.Then<T>(copy => IO.lift(Validated).Bind(_ => Products.Of(() => smooth(copy))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DeformedObjects {
    public static IO<Guid> Apply(RhinoDoc doc, Conditions conditions, Guid id, Morph morph, ObjectMorphMode mode, MorphPlacement placement)
        => (from subject in IO.lift(() => Editable(doc, id))
            let serial = subject.RuntimeSerialNumber
            from deformable in IO.lift(Fault.Unless(mode == ObjectMorphMode.Rigid || subject is not InstanceObject, RhinoReason.Unsupported, (subject.ObjectType, id)))
            from operation in mode.Switch(
                deform: () => Reshaped(conditions, subject.Geometry, morph).Map(geometry => new Func<RhinoObject, IO<Guid>>(current => placement.Replaces
                    ? ObjectEdits.Replace(doc, id, geometry, ObjectModes.Respected)
                    : IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Add(geometry, current.Attributes)), subject: id)))),
                rigid: () => Moved(conditions, subject, morph).Map(transform => new Func<RhinoObject, IO<Guid>>(current =>
                    IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Transform(current, transform, placement.Replaces)), subject: id)))))
            from token in cancelToken
            from current in IO.lift(() => token.IsCancellationRequested ? Errors.Cancelled : Editable(doc, id, serial))
            from written in operation(current)
            select written).Bracket().OnMainThread;

    private static IO<Transform> Moved(Conditions conditions, RhinoObject subject, Morph morph)
        => from frame in IO.lift(() => subject.ObjectFrame(RhinoObject.ObjectFrameFlags.ReturnUnset) switch {
               { IsValid: true } held => held,
               _ => new Plane(subject.Geometry.GetBoundingBox(accurate: false).Center, Vector3d.ZAxis),
           })
           from moved in morph.Planes(conditions, [frame])
           from target in IO.lift(moved.Head.Filter(static plane => plane.IsValid).ToFin(Fault.Of(RhinoReason.Invalid, subject.Id)))
           select Transform.PlaneToPlane(frame, target);

    private static IO<GeometryBase> Reshaped(Conditions conditions, GeometryBase source, Morph morph)
        => from staged in source switch {
            Extrusion extrusion => from brep in Products.Acquired(Products.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false)))
                                   from copied in IO.lift(() => UserData.Copy(extrusion, brep))
                                   select brep,
            var geometry => IO.pure(geometry),
        }
           let kept = morph with { PreserveStructure = morph.PreserveStructure && source is not Extrusion && staged is not Brep { Faces.Count: > 1 } }
           from shapes in new Deformed<GeometryBase>(kept).Run(conditions, staged)
           from geometry in Products.Acquired(shapes.Only)
           select geometry;

    private static Fin<RhinoObject> Editable(RhinoDoc doc, Guid id, Option<uint> serial = default)
        => from found in Conversions.Required(doc.Objects.FindId(id), subject: id)
           from same in Fault.Unless(serial.ForAll(prior => prior == found.RuntimeSerialNumber), RhinoReason.Mismatched, id)
           from editable in Fault.Unless(!found.IsReference && !found.IsLocked && doc.Layers[found.Attributes.LayerIndex] is { IsLocked: false }, RhinoReason.Declined, id)
           select found;
}
