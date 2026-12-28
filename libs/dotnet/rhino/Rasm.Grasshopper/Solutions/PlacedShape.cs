using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Types.Assistant;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.Render;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SurfaceMaterial(PartMaterial Material, Option<(MaterialPlacement At, Transform Motion)> Placement) {
    internal SurfaceMaterial Within(Transform motion) => this with { Placement = Placement.Map(held => (held.At, held.Motion * motion)) };
}

internal sealed record PlacedShape(GeometryBase Shape, Transform Motion) {
    private Option<SurfaceMaterial> Material { get; init; }
    private Seq<(ComponentIndex Face, SurfaceMaterial Material)> Faces { get; init; }

    internal bool HasMaterial => Material.IsSome && Shape is Brep or Surface or SubD or Mesh;

    // --- [PARTS]

    internal static Seq<PlacedShape> Of(Seq<ModelPart> parts) => parts.Bind(static part => Of(part, Transform.Identity, None)).Strict();

    private static Seq<PlacedShape> Of(ModelPart part, Transform motion, Option<SurfaceMaterial> inherited) {
        Option<(MaterialPlacement At, Transform Motion)> placement = part.Placement.Filter(static at => at.Shape is not TextureMappingType.None).Map(static at => (at, Transform.Identity));
        Option<SurfaceMaterial> material = part.Material.Map(own => new SurfaceMaterial(own, placement)) || inherited;
        Seq<(ComponentIndex Face, SurfaceMaterial Material)> faces = part.Faces.Map(face => (face.Face, new SurfaceMaterial(face.Material, placement))).Strict();
        return part.Shape switch {
            BlockPlacement { Block.Members: var members, Motion: var placed } => members.Bind(member => Of(member, motion * placed, material.Map(held => held.Within(placed)))),
            Extrusion extrusion when !faces.IsEmpty => [new(extrusion.ToBrep(splitKinkyFaces: false), motion) {
                Material = material, Faces = faces.Map(face => (extrusion.GetBrepFormComponentIndex(face.Face), face.Material)).Strict(),
            }],
            GeometryBase shape => [new(shape, motion) { Material = material, Faces = faces }],
        };
    }

    internal GeometryBase Moved() => !Motion.IsIdentity && Shape.Duplicate() is { } copy && copy.Transform(Motion) ? copy : Shape;

    // --- [SURFACES]

    internal Seq<(Seq<ComponentIndex> Faces, SurfaceMaterial Material)> Surfaces()
        => (Material.Filter(_ => HasMaterial).ToSeq().Map(whole => (Faces: Faces.IsEmpty ? [] : Others(), Material: whole)).Filter(rest => Faces.IsEmpty || !rest.Faces.IsEmpty)
            + toSeq(Faces.GroupBy(static face => face.Material)).Map(static faces => (Faces: toSeq(faces).Map(static face => face.Face).Strict(), Material: faces.Key))).Strict();

    private Seq<ComponentIndex> Others()
        => toSeq((Shape switch {
            Brep brep => toSeq(brep.Faces).Map(static face => face.ComponentIndex()),
            SubD subD => toSeq(subD.Faces).Map(static face => face.ComponentIndex()),
            Mesh mesh => toSeq(Enumerable.Range(0, mesh.Faces.Count)).Map(static face => new ComponentIndex(ComponentIndexType.MeshFace, face)),
            _ => [],
        }).Except(Faces.Map(static face => face.Face))).Strict();

    // --- [DRAWING]

    internal Unit Drawn(MetaData meta, DisplayBag bag, bool shaded) {
        GeometryBase shape = Moved();
        return shaded && HasMaterial
            ? fun(() => bag.AddCurves(Edges(shape).Map(edge => Garden.Pear(edge, meta))))()
            : Optional(TypeAssistantServer.FindByValue(shape)).Filter(static assistant => assistant is { ZupportsDraw: true } and not IModelParts)
                .Iter(assistant => assistant.Draw(Garden.IPear(shape, meta), bag));
    }

    private static Seq<Curve> Edges(GeometryBase shape)
        => shape switch {
            Brep brep => toSeq(brep.DuplicateEdgeCurves()),
            SubD subD => toSeq(subD.DuplicateEdgeCurves()),
            Mesh mesh => toSeq(Enumerable.Range(0, mesh.TopologyEdges.Count)).Map(Curve (edge) => new LineCurve(mesh.TopologyEdges.EdgeLine(edge))).Strict(),
            Surface surface => Optional(surface.ToBrep()).Map(static converted => {
                using Brep brep = converted;
                return toSeq(brep.DuplicateEdgeCurves()).Strict();
            }).IfNone([]),
            _ => [],
        };
}
