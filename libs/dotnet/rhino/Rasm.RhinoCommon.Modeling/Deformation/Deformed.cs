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
                 from face in Products.Of<GeometryBase>(moved.Faces[0].DuplicateSurface)
                 from typed in IO.lift(Conversions.Cast<T>(face, face.ObjectType))
                 select typed).Bracket(),
            Curve curve and not NurbsCurve when !Morph.PreserveStructure =>
                Products.Transfer(Products.Of(curve.ToNurbsCurve), nurbs => Moved(conditions, nurbs).Bind(moved => IO.lift(Conversions.Cast<T>(moved, moved.ObjectType)))),
            _ => EditStage.InPlace<T>().Apply(copy, [Step.Deformable<T>()]).Bind(staged => Moved(conditions, staged)),
        });

    private IO<TStaged> Moved<TStaged>(Conditions conditions, TStaged staged) where TStaged : GeometryBase
        => from morphable in IO.lift(() => Fault.Unless(SpaceMorph.IsMorphable(staged), RhinoReason.Mismatched, staged.ObjectType))
           from applied in Products.OnGeometry(Morph.Guides, Morph.Applied(conditions, [staged]))
           from valid in IO.lift(() => staged.IsValidWithLog(out string log) ? Fin.Succ(staged) : Fault.Of(RhinoReason.Invalid, staged.ObjectType, inner: Error.New(log)))
           select valid;
}

public sealed record Transformed<T>(Transform By) : GeometryEdit<T> where T : GeometryBase {
    public override Step<T> Stepped(Conditions conditions) => Step.Transformed<T>(By);
}

public sealed record Smoothing(double Factor) {
    public bool X { get; init; } = true;

    public bool Y { get; init; } = true;

    public bool Z { get; init; } = true;

    public bool FixBoundaries { get; init; } = true;

    public SmoothingCoordinateSystem CoordinateSystem { get; init; }

    public Plane Plane { get; init; } = Plane.WorldXY;

    public Step<Curve> Curves => Step.Then<Curve>(curve => Products.Retained(curve, Products.Of(() => curve.Smooth(Factor, X, Y, Z, FixBoundaries, CoordinateSystem, Plane))));

    public Step<Surface> Surfaces
        => Step.Then<Surface>(surface => Products.Retained(surface, Products.Of(() => surface.Smooth(Factor, X, Y, Z, FixBoundaries, CoordinateSystem, Plane))));

    public Step<Mesh> Meshes(int iterations, Seq<int> vertices)
        => vertices.IsEmpty
            ? Step.Of<Mesh>(mesh => mesh.Smooth(Factor, iterations, X, Y, Z, FixBoundaries, CoordinateSystem, Plane))
            : Step.At<Mesh>(ComponentIndexType.MeshVertex, vertices, (mesh, held) => mesh.Smooth(held, Factor, iterations, X, Y, Z, FixBoundaries, CoordinateSystem, Plane));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DeformedObjects {
    public static IO<Guid> Apply(RhinoDoc doc, Conditions conditions, Guid id, Morph morph, ObjectMorphMode mode, MorphPlacement placement)
        => (from subject in IO.lift(() => Editable(doc, id))
            from deformable in IO.lift(() => Fault.Unless(mode == ObjectMorphMode.Rigid || subject is not InstanceObject, RhinoReason.Unsupported, (subject.ObjectType, id)))
            from written in mode.Switch(
                (Doc: doc, Conditions: conditions, Subject: subject, Morph: morph, Placement: placement),
                deform: static run => Reshaped(run.Doc, run.Conditions, run.Subject, run.Morph, run.Placement),
                rigid: static run => Moved(run.Doc, run.Conditions, run.Subject, run.Morph, run.Placement))
            select written).Bracket().OnMainThread;

    private static IO<Guid> Moved(RhinoDoc doc, Conditions conditions, RhinoObject subject, Morph morph, MorphPlacement placement)
        => from frame in IO.lift(() => subject.ObjectFrame(RhinoObject.ObjectFrameFlags.ReturnUnset) switch {
               { IsValid: true } held => held,
            _ => new Plane(subject.Geometry.GetBoundingBox(accurate: false).Center, Vector3d.ZAxis),
        })
           from moved in morph.Planes(conditions, [frame])
           from target in IO.lift(moved.Head.Filter(static plane => plane.IsValid).ToFin(Fault.Of(RhinoReason.Invalid, subject.Id)))
           from written in Written(doc, subject, current =>
               IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Transform(current, Transform.PlaneToPlane(frame, target), placement.Replaces)), subject: subject.Id)))
           select written;

    private static IO<Guid> Reshaped(RhinoDoc doc, Conditions conditions, RhinoObject subject, Morph morph, MorphPlacement placement)
        => from staged in subject.Geometry switch {
            Extrusion extrusion => from brep in Products.Acquired(Products.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false)))
                                   from copied in IO.lift(() => UserData.Copy(extrusion, brep))
                                   select brep,
            var geometry => IO.pure(geometry),
        }
           let kept = morph with { PreserveStructure = morph.PreserveStructure && subject.Geometry is not Extrusion && staged is not Brep { Faces.Count: > 1 } }
           from shapes in new Deformed<GeometryBase>(kept).Run(conditions, staged)
           from geometry in Products.Acquired(shapes.Only)
           from written in Written(doc, subject, current => placement.Replaces
               ? ObjectEdits.Replace(doc, current.Id, geometry, ObjectModes.Respected)
               : IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Add(geometry, current.Attributes)), subject: subject.Id)))
           select written;

    private static IO<Guid> Written(RhinoDoc doc, RhinoObject subject, Func<RhinoObject, IO<Guid>> write)
        => IO.env.Bind(environment => IO.lift(environment.Token.IsCancellationRequested
            ? Errors.Cancelled
            : Editable(doc, subject.Id, subject.RuntimeSerialNumber))).Bind(write);

    private static Fin<RhinoObject> Editable(RhinoDoc doc, Guid id, Option<uint> serial = default)
        => from found in Conversions.Required(doc.Objects.FindId(id), subject: id)
           from same in Fault.Unless(serial.ForAll(prior => prior == found.RuntimeSerialNumber), RhinoReason.Mismatched, id)
           from editable in Fault.Unless(!found.IsReference && !found.IsLocked && doc.Layers[found.Attributes.LayerIndex] is { IsLocked: false }, RhinoReason.Declined, id)
           select found;
}
