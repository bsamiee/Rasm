using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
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
