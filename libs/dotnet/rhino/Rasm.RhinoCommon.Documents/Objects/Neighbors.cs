using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum NeighborRoles {
    None = 0,
    Near = 1 << 0,
    Upwind = 1 << 1,
    Touching = 1 << 2,
}

public sealed record BoundedObject(PlacedObject Object, BoundingBox Bounds);

public sealed record PlacedScene(Seq<BoundedObject> Subject, Seq<BoundedObject> Around);

public sealed record Neighbors([property: Range(0d, double.MaxValue)] double Reach) {
    public Vector3d Rain { get; init; } = -Vector3d.ZAxis;

    public Option<double> Gap { get; init; }

    public Option<Guid> Viewport { get; init; }

    public ObjectTarget Among { get; init; } = new ObjectTarget.All(new ObjectEnumeratorSettings {
        NormalObjects = true,
        LockedObjects = true,
        ReferenceObjects = true,
        ObjectTypeFilter = ObjectType.Brep | ObjectType.Surface | ObjectType.Extrusion | ObjectType.Mesh | ObjectType.SubD | ObjectType.InstanceReference,
    });

    public IO<PlacedScene> Find(Conditions conditions, RhinoDoc doc, ObjectTarget subject)
        => (from valid in IO.lift((
                Fault.Unless(Reach is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, Reach),
                Fault.Unless(Rain is { IsValid: true, IsZero: false }, RhinoReason.Invalid, Rain),
                Fault.Unless(Gap.ForAll(static gap => gap is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, Gap))
                .Apply(static (_, _, _) => unit).As())
            from chosen in subject.In(doc)
            from bodies in Bodies(chosen, placed => placed.Within.IsEmpty || placed.Shows(Viewport), static _ => true)
            from present in IO.lift(Fault.Unless(!bodies.IsEmpty, RhinoReason.Missing, subject))
            let bounds = bodies.Fold(BoundingBox.Empty, static (box, body) => BoundingBox.Union(box, body.Bounds))
            let serials = chosen.Map(static item => item.RuntimeSerialNumber).ToFrozenSet()
            from others in Among.In(doc)
            from around in Bodies(others.Filter(item => !serials.Contains(item.RuntimeSerialNumber)).Strict(), placed => placed.Shows(Viewport),
                box => Roles(conditions.Tolerances, bounds, box) is not NeighborRoles.None)
            select new PlacedScene(bodies, around)).OnMainThread;

    public NeighborRoles Roles(Tolerances tolerances, BoundingBox subject, BoundingBox other) {
        double gap = Gap.IfNone(tolerances.Absolute);
        BoundingBox near = subject;
        near.Inflate(Reach);
        BoundingBox touched = subject;
        touched.Inflate(gap);
        BoundingBox swept = new(new Point3d(other.Min - near.Max), new Point3d(other.Max - near.Min));
        double Upstream(Point3d corner) => -((Vector3d)corner * Rain) / Rain.Length;
        return (BoundingBox.Intersection(near, other).IsValid ? NeighborRoles.Near : NeighborRoles.None)
            | (BoundingBox.Intersection(touched, other).IsValid ? NeighborRoles.Touching : NeighborRoles.None)
            | (Intersection.LineBox(new Line(Point3d.Origin, -Rain), swept, RhinoMath.ZeroTolerance, out _) && other.GetCorners().Max(Upstream) > subject.GetCorners().Min(Upstream) + gap
                ? NeighborRoles.Upwind : NeighborRoles.None);
    }

    private static IO<Seq<BoundedObject>> Bodies(Seq<RhinoObject> objects, Func<PlacedObject, bool> shown, Func<BoundingBox, bool> reached)
        => Instances.Placed(objects, placed => shown(placed) && Bounds(placed).Exists(reached) ? BlockEntry.Open : BlockEntry.Skip)
            .Map(static placed => placed.Choose(static piece => Bounds(piece).Map(box => new BoundedObject(piece, box))).Strict());

    private static Option<BoundingBox> Bounds(PlacedObject placed) {
        BoundingBox box = placed.Object switch {
            InstanceObject instance => RhinoObject.GetTightBoundingBox([instance], out BoundingBox tight) ? tight : BoundingBox.Unset,
            var item when item.IsMeshable(MeshType.Render) => item.Geometry?.GetBoundingBox(accurate: false) ?? BoundingBox.Unset,
            _ => BoundingBox.Unset,
        };
        bool valid = box.IsValid && (placed.Placement.IsIdentity || box.Transform(placed.Placement));
        return Conversions.Present(valid, box);
    }
}
