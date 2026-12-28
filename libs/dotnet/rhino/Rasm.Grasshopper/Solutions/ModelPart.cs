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
    internal bool Follows => Members.Exists(static member => member.Follows);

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

    internal Seq<PartMaterial> Materials
        => (Material.ToSeq() + Faces.Map(static face => face.Material)).Map(material => Placement.Map(material.Under).IfNone(material)).Strict();

    internal bool Follows => Material.IsNone && (!Faces.IsEmpty || Shape is BlockPlacement { Block.Follows: true });

    internal Option<(Option<string> Material, MaterialPlacement Placement)> Layout {
        get {
            Option<PartMaterial> worn = Material || Faces.Head.Map(static face => face.Material);
            return Placement.Filter(static placement => placement.Shape is not TextureMappingType.None).Map(placement => (worn.Map(static material => material.Name), placement with {
                Width = placement.Width || worn.Bind(static material => material.Appearance.Repeat),
                Channel = Some(Channel(placement)),
            }));
        }
    }

    internal static int Channel(MaterialPlacement placement)
        => placement.Shape is TextureMappingType.OcsMapping ? 0 : placement.Channel.IfNone(static () => TexturePlacement.AvailableChannel());
}
