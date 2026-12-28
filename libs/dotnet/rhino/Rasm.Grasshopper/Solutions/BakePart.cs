using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record BakeMaterial(string Name, MaterialAppearance Appearance) {
    internal BakeMaterial Under(MaterialPlacement placement)
        => placement.Shape is TextureMappingType.None ? this : this with { Appearance = Appearance.Mapped(BakePart.Channel(placement), placement.Width || Appearance.Repeat) };
}

public sealed record BakeBlock(DefinitionMetadata Metadata, Seq<BakePart> Members) {
    public BakePart At(Transform motion) => new(new BlockPlacement(this, motion));

    internal static Seq<BakeBlock> Within(Seq<BakePart> parts) {
        Seq<BakeBlock> placed = Unrepeated(parts.Choose(static part => part.Shape switch {
            BlockPlacement { Block: var block } => Some(block),
            GeometryBase => None,
        }));
        return Unrepeated(placed.Bind(static block => Within(block.Members)) + placed);

        static Seq<BakeBlock> Unrepeated(Seq<BakeBlock> blocks) => toSeq(blocks.AsEnumerable().Distinct<BakeBlock>(ReferenceEqualityComparer.Instance)).Strict();
    }
}

public sealed record BlockPlacement(BakeBlock Block, Transform Motion);

public readonly union BakeShape(GeometryBase, BlockPlacement);

public sealed record BakePart(BakeShape Shape) {
    public Option<Guid> Id { get; init => field = value.Filter(static id => id != Guid.Empty); }
    public Option<string> Layer { get; init; }
    public Option<BakeMaterial> Material { get; init; }
    public Seq<(ComponentIndex Face, BakeMaterial Material)> Faces { get; init; }
    public Option<MaterialPlacement> Placement { get; init; }
    public Seq<Step<ObjectAttributes>> Attributes { get; init; }

    internal Seq<BakeMaterial> Materials
        => (Material.ToSeq() + Faces.Map(static face => face.Material)).Map(material => Placement.Map(material.Under).IfNone(material)).Strict();

    internal Seq<(string Material, Option<MaterialPlacement> Placement, SurfaceTarget Surface)> Surfaces(Guid owner) {
        Option<MaterialPlacement> placed = Placement.Map(static placement => placement with { Channel = Some(Channel(placement)) });
        return (Material.Filter(_ => placed.IsSome).ToSeq().Map(whole => (whole.Name, placed, SurfaceTarget.Whole(owner)))
            + Faces.Map(face => (face.Material.Name, placed, new SurfaceTarget(owner, face.Face)))).Strict();
    }

    internal static int Channel(MaterialPlacement placement)
        => placement.Shape is TextureMappingType.OcsMapping ? 0 : placement.Channel.IfNone(static () => TexturePlacement.AvailableChannel());
}
