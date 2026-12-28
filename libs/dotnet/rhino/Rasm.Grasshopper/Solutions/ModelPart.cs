using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PartMaterial(string Name, MaterialAppearance Appearance) {
    internal PartMaterial Under(MaterialPlacement placement)
        => placement.Shape is TextureMappingType.None ? this : this with { Appearance = Appearance.Mapped(ModelPart.Channel(placement), placement.Width || Appearance.Repeat) };
}

public sealed record PartBlock(DefinitionMetadata Metadata, Seq<ModelPart> Members) {
    public ModelPart At(Transform motion) => new(new BlockPlacement(this, motion));

    internal static Seq<PartBlock> Within(Seq<ModelPart> parts) {
        Seq<PartBlock> placed = Unrepeated(parts.Choose(static part => part.Shape switch {
            BlockPlacement { Block: var block } => Some(block),
            GeometryBase => None,
        }));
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

    internal Seq<PartMaterial> Materials
        => (Material.ToSeq() + Faces.Map(static face => face.Material)).Map(material => Placement.Map(material.Under).IfNone(material)).Strict();

    internal Seq<(string Material, Option<MaterialPlacement> Placement, SurfaceTarget Surface)> Surfaces(Guid owner) {
        Option<MaterialPlacement> placed = Placement.Map(static placement => placement with { Channel = Some(Channel(placement)) });
        return (Material.Filter(_ => placed.IsSome).ToSeq().Map(whole => (whole.Name, placed, SurfaceTarget.Whole(owner)))
            + Faces.Map(face => (face.Material.Name, placed, new SurfaceTarget(owner, face.Face)))).Strict();
    }

    internal static int Channel(MaterialPlacement placement)
        => placement.Shape is TextureMappingType.OcsMapping ? 0 : placement.Channel.IfNone(static () => TexturePlacement.AvailableChannel());
}
