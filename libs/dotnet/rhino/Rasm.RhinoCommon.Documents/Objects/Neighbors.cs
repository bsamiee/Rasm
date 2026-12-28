using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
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

public sealed record PlacedPart(Option<ComponentIndex> Component, Mesh Mesh);

public sealed record PlacedObject(RhinoObject Source, Seq<Guid> Blocks, Transform Placement, BoundingBox Bounds, Seq<PlacedPart> Parts);

public sealed record PlacedScene(Seq<PlacedObject> Subject, Seq<(PlacedObject Object, NeighborRoles Roles)> Neighbors);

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

    // --- [SCENES]

    public IO<T> Read<T>(Conditions conditions, RhinoDoc doc, ObjectTarget subject, Func<PlacedScene, IO<T>> use)
        => (from valid in IO.lift((
                Fault.Unless(Reach is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, Reach),
                Fault.Unless(Rain is { IsValid: true, IsZero: false }, RhinoReason.Invalid, Rain),
                Fault.Unless(Gap.ForAll(static gap => gap is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, Gap))
                .Apply(static (_, _, _) => unit).As())
            from chosen in subject.In(doc)
            from measured in chosen.MapM(item => Placed(item, [], Transform.Identity, static _ => true))
            let pieces = measured.Flatten().Strict()
            from present in IO.lift(Fault.Unless(!pieces.IsEmpty, RhinoReason.Missing, subject))
            let bounds = pieces.Fold(BoundingBox.Empty, static (box, piece) => BoundingBox.Union(box, piece.Bounds))
            let serials = chosen.Map(static item => item.RuntimeSerialNumber).ToFrozenSet()
            let gap = Gap.IfNone(conditions.Tolerances.Absolute)
            from others in Among.In(doc)
            from found in others.Filter(item => !serials.Contains(item.RuntimeSerialNumber))
                .MapM(item => Placed(item, [], Transform.Identity, box => Roles(bounds, box, gap) is not NeighborRoles.None))
            from result in use(new PlacedScene(pieces, found.Flatten().Map(piece => (Object: piece, Roles: Roles(bounds, piece.Bounds, gap))).Strict()))
            select result).Bracket().OnMainThread;

    private NeighborRoles Roles(BoundingBox subject, BoundingBox other, double gap) {
        BoundingBox Within(double distance) {
            BoundingBox grown = subject;
            grown.Inflate(distance);
            return grown;
        }

        BoundingBox swept = new(new Point3d(other.Min - subject.Max), new Point3d(other.Max - subject.Min));
        return (BoundingBox.Intersection(Within(Reach), other).IsValid ? NeighborRoles.Near : NeighborRoles.None)
            | (Intersection.LineBox(new Line(Point3d.Origin, -Rain), swept, RhinoMath.ZeroTolerance, out Interval span) && span.Max > RhinoMath.SqrtEpsilon
                ? NeighborRoles.Upwind : NeighborRoles.None)
            | (BoundingBox.Intersection(Within(gap), other).IsValid ? NeighborRoles.Touching : NeighborRoles.None);
    }

    // --- [OBJECTS]

    private IO<Seq<PlacedObject>> Placed(RhinoObject item, Seq<Guid> blocks, Transform placement, Func<BoundingBox, bool> relevant)
        => Bounds(item, placement).Filter(relevant).Match(
            None: static () => IO.pure(Seq<PlacedObject>()),
            Some: bounds => item switch {
                InstanceObject instance => Exploded(instance, blocks, placement, relevant),
                _ when item.IsMeshable(MeshType.Render) => Parts(item).Map(parts =>
                    parts.IsEmpty ? Seq<PlacedObject>() : [new PlacedObject(item, blocks, placement, bounds, parts)]),
                _ => IO.pure(Seq<PlacedObject>()),
            });

    private IO<Seq<PlacedObject>> Exploded(InstanceObject instance, Seq<Guid> blocks, Transform placement, Func<BoundingBox, bool> relevant)
        => (from parts in Scopes.Acquired(IO.lift(() => {
            instance.Explode(skipHiddenPieces: true, Conversions.Unset(Viewport), explodeNestedInstances: false,
                out RhinoObject?[] objects, out ObjectAttributes[] attributes, out Transform[] transforms);
            return (Objects: objects, Attributes: attributes, Transforms: transforms);
        }), static parts => IO.lift(() => Calls.Disposed(Conversions.Rows(parts.Attributes))))
            from aligned in IO.lift(Fault.Unless(parts.Objects.Length == parts.Transforms.Length, RhinoReason.Mismatched,
                (instance.Id, parts.Objects.Length, parts.Transforms.Length)))
            from placed in toSeq(parts.Objects).Map((piece, index) => (Piece: Optional(piece), Placement: placement * parts.Transforms[index]))
                .MapM(row => row.Piece.Match(
                    Some: piece => Placed(piece, blocks.Add(instance.Id), row.Placement, relevant),
                    None: static () => IO.pure(Seq<PlacedObject>())))
            select placed.Flatten().Strict()).Bracket();

    private static Option<BoundingBox> Bounds(RhinoObject item, Transform placement) {
        BoundingBox box = item is InstanceObject
            ? RhinoObject.GetTightBoundingBox([item], out BoundingBox tight) ? tight : BoundingBox.Unset
            : item.Geometry?.GetBoundingBox(accurate: false) ?? BoundingBox.Unset;
        bool placed = box.IsValid && (placement.IsIdentity || box.Transform(placement));
        return Conversions.Present(placed, box);
    }

    // --- [MESHES]

    private static IO<Seq<PlacedPart>> Parts(RhinoObject item)
        => from ready in IO.lift(() => item.GetMeshes(MeshType.Render) is { Length: > 0 })
           from made in unless(ready, use(() => item.GetRenderMeshParameters())
               .Bind(parameters => IO.lift(() => ignore(item.CreateMeshes(MeshType.Render, parameters, ignoreCustomParameters: false)))).Bracket()).As()
           from parts in IO.lift(() => item.Geometry is Brep brep
               ? toSeq(brep.Faces).Choose(static face => Optional(face.GetMesh(MeshType.Render)).Map(mesh => new PlacedPart(Some(face.ComponentIndex()), mesh))).Strict()
               : Conversions.Rows(item.GetMeshes(MeshType.Render)).Map(static mesh => new PlacedPart(None, mesh)).Strict())
           select parts;
}
