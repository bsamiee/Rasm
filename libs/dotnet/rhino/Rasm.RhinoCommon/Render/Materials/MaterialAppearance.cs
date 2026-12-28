using System.ComponentModel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IAppearanceContent {
    public IO<MaterialAppearance> Appearance { get; }

    public Option<int> MappingChannel { get; }

    [Description("The content it takes its look from. Whatever reaches that content reaches this one too")]
    public Option<Guid> Follows => None;

    [Description("Whether a field holds what a person stated. What a material keeps for itself, such as its formed maps, changes with no edit")]
    public bool States(string field) => true;

    public IO<Unit> Prepare();

    public IO<RenderMaterial> Physical(RhinoDoc doc, RenderTexture.TextureGeneration textures);

    public Seq<IO<Material>> Simulated(RhinoDoc doc, MaterialAppearance stated);
}

public abstract record MaterialAppearance {
    public abstract string Title { get; }

    public abstract Option<UnitsNet.Length> Repeat { get; }

    public abstract IO<RenderMaterial> Create(RhinoDoc doc, Option<string> name = default);

    public abstract IO<Unit> Write(RenderMaterial material);

    public abstract MaterialAppearance Mapped(int channel, Option<UnitsNet.Length> width);

    public virtual Seq<IO<Material>> Simulated(RhinoDoc doc)
        => [Contents.Pending(Create(doc)).Bind(static content => Scopes.Acquired(Calls.Of(() => content.ToMaterial(RenderTexture.TextureGeneration.Allow)))).OnMainThread];

    public static implicit operator MaterialAppearance(RenderMaterial material) => new StoredMaterial(material);

    public static IO<MaterialAppearance> Read(RenderMaterial material) => material switch {
        IAppearanceContent held => held.Appearance,
        { TypeId: var type } when type == ContentUuids.PhysicallyBasedMaterialType => PhysicalMaterial.Read(material).Map<MaterialAppearance>(static surface => surface),
        _ => IO.pure<MaterialAppearance>(new StoredMaterial(material)),
    };
}

public sealed record StoredMaterial(RenderMaterial Content) : MaterialAppearance {
    public override string Title => Content.Name;

    public override Option<UnitsNet.Length> Repeat => None;

    public override IO<RenderMaterial> Create(RhinoDoc doc, Option<string> name = default)
        => (Content.DocumentOwner ?? Content.DocumentAssoc)?.RuntimeSerialNumber == doc.RuntimeSerialNumber
            ? IO.pure(Content)
            : Contents.Create(doc, new ContentSource.Xml(Content.Xml), name || Some(Content.Name))
                .Bind(copy => IO.lift(() => Conversions.Cast<RenderMaterial>(copy, Content.Id)));

    public override IO<Unit> Write(RenderMaterial material) => Contents.Replace(material, new ContentReplacement.With(Content)).Map(static _ => unit);

    public override MaterialAppearance Mapped(int channel, Option<UnitsNet.Length> width) => this;

    public bool Equals(StoredMaterial? other) => other is not null && other.Content.Id == Content.Id;

    public override int GetHashCode() => Content.Id.GetHashCode();
}
