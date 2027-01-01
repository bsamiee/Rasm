using System.Collections.Generic;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Types.Assistant;
using QuikGraph;
using QuikGraph.Algorithms.VertexColoring;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.DocObjects;
using Rhino.Render;
using SuperLinq;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PartMaterial(string Name, MaterialAppearance Appearance);
internal readonly record struct MaterialUse(string Material, Option<int> Channel = default, Option<UnitsNet.Length> Width = default);

public sealed record PartBlock(DefinitionMetadata Metadata, Seq<ModelPart> Members) {
    internal bool Follows => Members.Exists(static member => member.Follows);
    internal bool Inherits => Members.Exists(static member => member.Material.IsNone && !member.Follows && member.Shape is not BlockPlacement { Block.Inherits: false });

    public ModelPart At(Transform motion) => new(new BlockPlacement(this, motion));

    internal string Named(Option<PartMaterial> around) => around.Filter(_ => Follows).Map(worn => $"{Metadata.Name} {worn.Name}").IfNone(Metadata.Name);

    internal static Seq<PartBlock> Within(Seq<ModelPart> parts) {
        Seq<PartBlock> placed = toSeq(parts.Choose(static part => part.Shape switch {
            BlockPlacement { Block: var block } => Some((Block: block, part.Material)),
            GeometryBase => None,
        }).GroupBy<(PartBlock Block, Option<PartMaterial> Material), PartBlock>(static row => row.Block, ReferenceEqualityComparer.Instance))
            .Bind(static rows => rows.Key.Follows
                ? toSeq(rows.Select(static row => row.Material).Distinct()).Map(around => around.IsNone ? rows.Key :
                    new PartBlock(rows.Key.Metadata with { Name = rows.Key.Named(around) },
                        rows.Key.Members.Map(member => member.Follows ? member with { Material = around } : member).Strict()))
                : Seq(rows.Key)).Strict();
        return toSeq((placed.Bind(static block => Within(block.Members)) + placed).DistinctBy(static block => block, ReferenceEqualityComparer.Instance)).Strict();
    }
}

public sealed record BlockPlacement(PartBlock Block, Transform Motion);
public readonly union PartShape(GeometryBase, BlockPlacement);

public sealed record ModelPart(PartShape Shape) {
    public Option<Guid> Id { get; init => field = value.Filter(static id => id != Guid.Empty); }
    public Option<string> Layer { get; init; }
    public Option<PartMaterial> Material { get; init; }
    public Seq<(ComponentIndex Face, PartMaterial Material)> Faces { get; init; }
    public Option<MaterialPlacement> Placement { get; init; }
    public Seq<Step<ObjectAttributes>> Attributes { get; init; }

    internal Seq<PartMaterial> Materials => Material.ToSeq() + Faces.Map(static face => face.Material);
    internal bool Follows => Material.IsNone && (!Faces.IsEmpty || Sheet.IsSome || Shape is BlockPlacement { Block.Follows: true });

    internal Option<(Option<string> Body, MaterialPlacement At)> Sheet
        => Placement.Filter(static at => at.Shape is not TextureMappingType.None)
            .Map(at => ((Material || Faces.Head.Map(static face => face.Material)).Map(static material => material.Name), at));

    internal Option<UnitsNet.Length> Width(PartMaterial material)
        => Sheet.Bind(sheet => sheet.At.Width || material.Appearance.Repeat || Materials.Choose(static other => other.Appearance.Repeat).Head);

    internal MaterialUse Use(PartMaterial material) => new(material.Name, Sheet.Map(static sheet => sheet.At.ChannelOn()), Width(material));

    internal static HashMap<MaterialUse, int> Channels(Seq<ModelPart> parts) {
        Seq<Seq<MaterialUse>> mixed = parts.Filter(static part => !part.Faces.IsEmpty && part.Placement.Exists(static at => at.IsMeasured && at.Shape is not TextureMappingType.OcsMapping))
            .Map(static part => part.Materials.Map(part.Use).Distinct().Strict()).Filter(static uses => uses.Exists(use => use.Width != uses[0].Width)).Strict();
        if (mixed.IsEmpty) return [];
        UndirectedGraph<MaterialUse, SEquatableEdge<MaterialUse>> conflicts = new();
        _ = conflicts.AddVertexRange(mixed.Flatten());
        _ = conflicts.AddEdgeRange(mixed.SelectMany(static uses => uses.Subsets(2)).Where(static pair => pair[0].Width != pair[1].Width)
            .Select(static pair => new SEquatableEdge<MaterialUse>(pair[0], pair[1])).Distinct());
        VertexColoringAlgorithm<MaterialUse, SEquatableEdge<MaterialUse>> channels = new(conflicts);
        channels.Compute();
        return toHashMap(channels.Colors.Select(static row => (row.Key, row.Value.GetValueOrDefault())));
    }
}

internal sealed record PlacedShape(ModelPart Part, GeometryBase Shape, Transform Motion, Option<PartBlock> Block) {
    private static readonly Func<Extrusion, Brep> s_faced = memo(static (Extrusion extrusion) => extrusion.ToBrep(splitKinkyFaces: false));

    internal bool HasMaterial => Part.Material.IsSome && Shape is Brep or Surface or SubD or Mesh;

    // --- [PARTS]

    internal static Seq<PlacedShape> Of(Seq<ModelPart> parts) => parts.Bind(static part => Of(part, Transform.Identity, None, None)).Strict();

    private static Seq<PlacedShape> Of(ModelPart part, Transform motion, Option<PartMaterial> around, Option<PartBlock> within) {
        ModelPart worn = part with { Material = part.Material || around };
        return worn.Shape switch {
            BlockPlacement { Block: var block, Motion: var placed } => block.Members.Bind(member => Of(member, motion * placed, worn.Material, Some(block))),
            Extrusion extrusion when !worn.Faces.IsEmpty => [new(worn with {
                Faces = worn.Faces.Map(face => (extrusion.GetBrepFormComponentIndex(face.Face), face.Material)).Strict(),
            }, s_faced(extrusion), motion, within)],
            GeometryBase shape => [new(worn, shape, motion, within)],
        };
    }

    internal GeometryBase Moved()
        => Motion.IsIdentity ? Shape : EditStage.Geometry<GeometryBase>().Apply(Shape, [Step.Transformed<GeometryBase>(Motion)]).RunSafe().IfFail(Shape);

    // --- [SURFACES]

    internal Seq<(Seq<ComponentIndex> Faces, PartMaterial Material)> Surfaces()
        => (Part.Material.Filter(_ => HasMaterial).ToSeq().Map(whole => (Faces: Part.Faces.IsEmpty ? [] : Others(), Material: whole))
                .Filter(rest => Part.Faces.IsEmpty || !rest.Faces.IsEmpty)
            + toSeq(Part.Faces.GroupBy(static face => face.Material)).Map(static faces => (Faces: toSeq(faces).Map(static face => face.Face).Strict(), Material: faces.Key))).Strict();

    private Seq<ComponentIndex> Others()
        => toSeq((Shape switch {
            Brep brep => toSeq(brep.Faces).Map(static face => face.ComponentIndex()),
            SubD subD => toSeq(subD.Faces).Map(static face => face.ComponentIndex()),
            Mesh mesh => toSeq(Enumerable.Range(0, mesh.Faces.Count)).Map(static face => new ComponentIndex(ComponentIndexType.MeshFace, face)),
            _ => [],
        }).Except(Part.Faces.Map(static face => face.Face))).Strict();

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
