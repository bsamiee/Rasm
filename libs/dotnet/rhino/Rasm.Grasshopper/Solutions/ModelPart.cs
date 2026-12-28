using System.Collections.Generic;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Types.Assistant;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PartMaterial(string Name, MaterialAppearance Appearance);

internal readonly record struct MaterialUse(string Material, Option<int> Channel = default, Option<UnitsNet.Length> Width = default);

public sealed record PartBlock(DefinitionMetadata Metadata, Seq<ModelPart> Members) {
    internal bool Follows => Members.Exists(static member => member.Follows);

    internal bool Inherits => Members.Exists(static member => member.Material.IsNone && !member.Follows && member.Shape is not BlockPlacement { Block.Inherits: false });

    public ModelPart At(Transform motion) => new(new BlockPlacement(this, motion));

    internal string Named(Option<PartMaterial> around) => around.Filter(_ => Follows).Map(worn => $"{Metadata.Name} {worn.Name}").IfNone(Metadata.Name);

    private PartBlock In(Option<PartMaterial> around)
        => around.IsSome && Follows
            ? new(Metadata with { Name = Named(around) }, Members.Map(member => member.Follows ? member with { Material = around } : member).Strict())
            : this;

    internal static Seq<PartBlock> Within(Seq<ModelPart> parts) {
        Seq<PartBlock> placed = Unrepeated(toSeq(parts.Choose(static part => part.Shape switch {
            BlockPlacement { Block: var block } => Some((Block: block, part.Material)),
            GeometryBase => None,
        }).GroupBy<(PartBlock Block, Option<PartMaterial> Material), PartBlock>(static row => row.Block, ReferenceEqualityComparer.Instance))
            .Bind(static rows => toSeq(rows.Select(static row => row.Material).Distinct()).Map(rows.Key.In)));
        return Unrepeated(placed.Bind(static block => Within(block.Members)) + placed);

        static Seq<PartBlock> Unrepeated(Seq<PartBlock> blocks) => toSeq(blocks.AsEnumerable().Distinct<PartBlock>(ReferenceEqualityComparer.Instance)).Strict();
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

    internal Seq<PartMaterial> Materials => (Material.ToSeq() + Faces.Map(static face => face.Material)).Strict();

    internal bool Follows => Material.IsNone && (!Faces.IsEmpty || Sheet.IsSome || Shape is BlockPlacement { Block.Follows: true });

    // --- [LAYOUT]

    internal Option<(Option<string> Body, MaterialPlacement At)> Sheet
        => Placement.Filter(static at => at.Shape is not TextureMappingType.None).Map(at => (Materials.Head.Map(static material => material.Name), at));

    internal MaterialUse Use(PartMaterial material)
        => Sheet.Map(sheet => new MaterialUse(material.Name, Some(Channel(sheet.At)),
            sheet.At.Width || material.Appearance.Repeat || Materials.Choose(static other => other.Appearance.Repeat).Head)).IfNone(new MaterialUse(material.Name));

    internal static int Channel(MaterialPlacement placement)
        => placement.Shape is TextureMappingType.OcsMapping ? 0 : placement.Channel.IfNone(static () => TexturePlacement.AvailableChannel());

    internal static HashMap<MaterialUse, int> Channels(Seq<ModelPart> parts) {
        Seq<Seq<MaterialUse>> mixed = parts.Filter(static part => part.Placement.Exists(static at => at.IsMeasured && at.Shape is not TextureMappingType.OcsMapping))
            .Map(static part => part.Materials.Map(part.Use).Distinct().Strict()).Filter(static uses => uses.Map(static use => use.Width).Distinct().Count > 1).Strict();
        ILookup<MaterialUse, MaterialUse> beside = mixed.Bind(static uses => uses.Bind(use => uses.Filter(other => other.Width != use.Width).Map(other => (Use: use, Other: other))))
            .ToLookup(static pair => pair.Use, static pair => pair.Other);
        return mixed.Flatten().Distinct().Fold(HashMap<MaterialUse, int>(), (held, use) =>
            held.Add(use, Enumerable.Range(0, int.MaxValue).Except(toSeq(beside[use]).Choose(held.Find)).First()));
    }
}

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

    internal GeometryBase Moved() => Motion.IsIdentity ? Shape : Calls.Copied(Shape, copy => copy.Transform(Motion)).RunSafe().IfFail(Shape);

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
