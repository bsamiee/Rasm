using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Types.Assistant;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.Render;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PlacedShape(GeometryBase Shape, Transform Motion) {
    private static readonly Func<Extrusion, Brep> s_faced = memo(static (Extrusion extrusion) => extrusion.ToBrep(splitKinkyFaces: false));

    private Option<PartMaterial> Material { get; init; }
    private Seq<(ComponentIndex Face, PartMaterial Material)> Faces { get; init; }
    internal Option<MaterialPlacement> Placement { get; private init; }
    internal Option<PartBlock> Block { get; private init; }

    internal bool HasMaterial => Material.IsSome && Shape is Brep or Surface or SubD or Mesh;

    private Seq<PartMaterial> Materials => Material.ToSeq() + Faces.Map(static face => face.Material);

    internal Option<string> Worn => Materials.Head.Map(static material => material.Name);

    internal Option<UnitsNet.Length> Repeat => Materials.Choose(static material => material.Appearance.Repeat).Head;

    // --- [PARTS]

    internal static Seq<PlacedShape> Of(Seq<ModelPart> parts) => parts.Bind(static part => Of(part, Transform.Identity, None, None)).Strict();

    private static Seq<PlacedShape> Of(ModelPart part, Transform motion, Option<PartMaterial> around, Option<PartBlock> within) {
        Option<PartMaterial> material = part.Material || around;
        return part.Shape switch {
            BlockPlacement { Block: var block, Motion: var placed } => block.Members.Bind(member => Of(member, motion * placed, material, Some(block))),
            Extrusion extrusion when !part.Faces.IsEmpty => [Placed(s_faced(extrusion), part.Faces.Map(face => (extrusion.GetBrepFormComponentIndex(face.Face), face.Material)).Strict())],
            GeometryBase shape => [Placed(shape, part.Faces)],
        };

        PlacedShape Placed(GeometryBase shape, Seq<(ComponentIndex Face, PartMaterial Material)> faces)
            => new(shape, motion) { Material = material, Faces = faces, Block = within, Placement = part.Placement.Filter(static at => at.Shape is not TextureMappingType.None) };
    }

    internal GeometryBase Moved() => !Motion.IsIdentity && Shape.Duplicate() is { } copy && copy.Transform(Motion) ? copy : Shape;

    // --- [SURFACES]

    internal Seq<(Seq<ComponentIndex> Faces, PartMaterial Material)> Surfaces()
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
