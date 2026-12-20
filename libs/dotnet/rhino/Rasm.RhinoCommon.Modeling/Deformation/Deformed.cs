using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Deformed<T>(Morph Morph) : GeometryEdit<T> where T : GeometryBase {
    public override IO<Shapes<T>> Run(Conditions conditions, Seq<T> subjects) => Morph.Copies(conditions, subjects);

    public override Step<T> Stepped(Conditions conditions)
        => Step.Then<T>(copy => Morph.Prepare(conditions).Bind(prepared => prepared.Edited(copy)).Bracket());

    internal override IO<Step<T>> Prepared(Conditions conditions) => Morph.Prepare(conditions).Map(static prepared => prepared.Stepped<T>());
}

public sealed record Transformed<T>(Transform By) : GeometryEdit<T> where T : GeometryBase {
    public override Step<T> Stepped(Conditions conditions) => Step.Transformed<T>(By);
}

public static class Transformed {
    public static IO<Shapes<T>> Copies<T>(Seq<T> subjects, params Seq<Transform> transforms) where T : GeometryBase
        => Recipe<T>.Copies(subjects, transforms.Map(static transform => Seq(Step.Transformed<T>(transform))));

    public static Fin<(Transformed<T> Edit, Conditions Conditions)> BetweenUnits<T>(Conditions conditions, LengthUnit source, LengthUnit target) where T : GeometryBase
        => from known in Fault.Unless(!LengthUnit.IsUnset(in source) && !LengthUnit.IsUnset(in target), RhinoReason.Invalid, (source, target))
           from compatible in Fault.Unless(LengthUnit.IsNone(in source) == LengthUnit.IsNone(in target), RhinoReason.Mismatched, (source, target))
           let factor = LengthUnit.Scale(in source, in target)
           let tolerance = conditions.Tolerances
           from scaled in Tolerances.Validated(tolerance.Absolute * factor, tolerance.Relative, tolerance.Angle)
           select (new Transformed<T>(new Transform(factor)), conditions with { Tolerances = scaled });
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
            from smoothed in Calls.Accepted(() => held.IsEmpty
                ? mesh.Smooth(Factor, iterations, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane)
                : mesh.Smooth(held, Factor, iterations, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane))
            select unit);

    private Fin<Unit> Validated
        => from system in Conversions.Known(CoordinateSystem)
           from factor in Fault.Unless(RhinoMath.IsValidDouble(Factor), RhinoReason.OutOfRange, Factor)
           from frame in Fault.Unless(system is not SmoothingCoordinateSystem.CPlane || Plane.IsValid, RhinoReason.Invalid, Plane)
           select unit;

    private Step<T> Smoothed<T>(Func<T, T?> smooth) where T : GeometryBase => Step.Then<T>(copy => IO.lift(Validated).Bind(_ => Calls.Of(() => smooth(copy))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DeformedObjects {
    public static IO<Guid> Apply(RhinoDoc doc, Conditions conditions, Guid id, Morph morph, bool rigid = false, bool copy = false)
        => (from subject in IO.lift(() => Editable(doc, id))
            let serial = subject.RuntimeSerialNumber
            from deformable in IO.lift(Fault.Unless(rigid || subject is not InstanceObject, RhinoReason.Unsupported, (subject.ObjectType, id)))
            from operation in rigid
                ? Moved(conditions, subject, morph).Map(transform => new Func<RhinoObject, IO<Guid>>(current =>
                    IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Transform(current, transform, !copy)), subject: id))))
                : Reshaped(conditions, subject.Geometry, morph).Map(geometry => copy
                    ? new Func<RhinoObject, IO<Guid>>(current =>
                        IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Add(geometry, current.Attributes)), subject: id)))
                    : _ => ObjectEdits.Replace(doc, id, geometry, ObjectModes.Respected))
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
            Extrusion extrusion => from brep in Scopes.Acquired(Calls.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false)))
                                   from copied in IO.lift(() => UserData.Copy(extrusion, brep))
                                   select brep,
            var geometry => IO.pure(geometry),
        }
           let kept = morph with { PreserveStructure = morph.PreserveStructure && source is not Extrusion && staged is not Brep { Faces.Count: > 1 } }
           from geometry in Scopes.Acquired(new Deformed<GeometryBase>(kept).Single(conditions, staged))
           select geometry;

    private static Fin<RhinoObject> Editable(RhinoDoc doc, Guid id, Option<uint> serial = default)
        => from found in Conversions.Required(doc.Objects.FindId(id), subject: id)
           from same in Fault.Unless(serial.ForAll(prior => prior == found.RuntimeSerialNumber), RhinoReason.Mismatched, id)
           from editable in Fault.Unless(!found.IsReference && !found.IsLocked && doc.Layers[found.Attributes.LayerIndex] is { IsLocked: false }, RhinoReason.Declined, id)
           select found;
}
