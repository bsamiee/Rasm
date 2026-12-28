using System.ComponentModel;
using System.Globalization;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Which object wears a design with maps of its own, or which faces of it, and where those maps lie")]
public sealed record FormedSurface(Guid Design, Guid Owner, Seq<ComponentIndex> Faces) {
    [Description("Mapping channel that holds the place of each face in the maps")]
    public int Channel { get; init; }

    [Description("Width of one texel on the object")]
    public UnitsNet.Length Texel { get; init; }

    [Description("Changes when the faces take other places in the maps")]
    public UInt128 Sheet { get; init; }

    internal bool Covers(ReachedSurface surface) => surface.Placed.Path == Seq(Owner) && surface.Faces == Faces;
}

[Description("Material of one object, whose maps hold what the building does to it. The design stays in the DesignMaterial it names, so an edit there reaches every object formed from it")]
[Guid("c1d6a0f4-3b52-4e0c-9a57-7e1f28b4d963")]
public sealed class FormedMaterial : BakedMaterial<FormedMaterial, FormedSurface>, IDefined<ContentDefinition<FormedSurface>>, IAppearanceContent {
    public static ContentDefinition<FormedSurface> Definition { get; } = new(
        "Procedural on One Object", "A procedural material with the shelter, rain and edges of the object that wears it",
        new IconResource.Embedded(typeof(FormedMaterial).Assembly, "material.svg"), new FormedSurface(Guid.Empty, Guid.Empty, [])) {
        Fields = [
            ContentField.Of<FormedSurface, Guid>("source", static surface => surface.Design, static (surface, id) => surface with { Design = id }),
            ContentField.Of<FormedSurface, Guid>("owner", static surface => surface.Owner, static (surface, id) => surface with { Owner = id }),
            ContentField.Of<FormedSurface, string>("faces", static surface => string.Join(' ', surface.Faces.Map(static face => string.Create(CultureInfo.InvariantCulture, $"{(int)face.ComponentIndexType}:{face.Index}"))),
                static (surface, text) => toSeq(text.Split(' ', StringSplitOptions.RemoveEmptyEntries)).Traverse(static face => toSeq(face.Split(':')).Traverse(static part => parseInt(part)).As()
                    .Bind(static parts => Conversions.Present(parts.Count is 2, parts)).Map(static parts => new ComponentIndex((ComponentIndexType)parts[0], parts[1]))).As()
                    .ToFin(Fault.Of(RhinoReason.Unreadable, text)).Map(faces => surface with { Faces = faces.Strict() })),
            ContentField.Of<FormedSurface, int>("channel", static surface => surface.Channel, static (surface, channel) => surface with { Channel = channel }),
            ContentField.Of<FormedSurface, double>("texel", static surface => surface.Texel.Meters.ToDouble(), static (surface, meters) => surface with { Texel = UnitsNet.Length.FromMeters(Quantities.Exact(meters)) }),
            ContentField.Of<FormedSurface, string>("sheet", static surface => surface.Sheet.ToString("x32", CultureInfo.InvariantCulture), static (surface, text) =>
                UInt128.TryParse(text, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out UInt128 sheet) ? surface with { Sheet = sheet } : Fault.Of(RhinoReason.Unreadable, text)),
        ],
        Embedded = Pictures,
    };

    [Description("Every material of a model formed from this design")]
    public static Seq<FormedMaterial> Of(RhinoDoc doc, Guid design)
        => Contents.Listed<FormedMaterial>(doc).Filter(held => held.Binding.Read().ToOption().Exists(surface => surface.Design == design)).Strict();

    // --- [DESIGN]

    [Description("What forms a design on an object on this machine, else the refusal to show. What stands around an object is measured by a library a Mac alone has, so a machine that forms designs may still show objects as they were saved")]
    public static Fin<IDesignForming> Forming => OperatingSystem.IsMacOS() ? DesignMaterial.Forming : Fault.Of(RhinoReason.Unavailable, nameof(SurfaceMeasurement));

    [Description("The design it takes its look from, or none where the model no longer holds it")]
    public Option<DesignMaterial> Source => Optional(DocumentOwner ?? DocumentAssoc).Bind(doc => Binding.Read().ToOption().Bind(surface => Contents.Live<DesignMaterial>(doc, surface.Design)));

    [Description("The design as any object can wear it, without what was formed for this one. The copy it keeps answers where the design was purged or left behind in another model")]
    public override Fin<MaterialFinish> Finish
        => Source.Match(
            Some: static design => design.Binding.Read(),
            None: () => DesignMaterial.Source(this).Bind(held => held.ToFin(Fault.Of(RhinoReason.Missing, nameof(DesignMaterial)))));

    [Description("The design to edit. Where the model lost it, the copy kept here takes its place again, for every object that was formed from it")]
    public IO<DesignMaterial> Restored(RhinoDoc doc)
        => Source.Match(Some: IO.pure, None: () => (
            from finish in IO.lift(() => Finish)
            from surface in IO.lift(Binding.Read)
            from material in Contents.Pending(finish.Create(doc, Some(Name)))
            from design in IO.lift(() => Conversions.Cast<DesignMaterial>(material, surface.Design))
            from named in IO.lift(() => design.Id = surface.Design)
            from attached in Commits.Commit(doc, Name, Contents.Attach(doc, design))
            select design).Bracket().OnMainThread);

    public Option<Guid> Follows => Binding.Read().Map(static surface => surface.Design).ToOption();

    // --- [APPEARANCE]

    private protected override Fin<MaterialFinish> Worn(FormedSurface state)
        => Finish.Map(finish => finish with { MappingChannel = state.Channel, MappedScale = 1d, Across = 0d, Up = 0d, Rotation = 0d });

    public override IO<Unit> Prepare()
        => from document in IO.lift(() => Optional(DocumentAssoc)).OnMainThread
           from gamma in MaterialBake.Decoding(document)
           from unpacked in Unpacked(document, gamma)
           select unit;

    public override Seq<IO<Material>> Simulated(RhinoDoc doc, MaterialAppearance stated)
        => Source.Match(Some: design => design.Simulated(doc, stated), None: () => stated.Simulated(doc));

    protected override IO<Unit> Simulated(FormedSurface state, Material simulation, RenderTexture.TextureGeneration generation)
        => IO.lift(() => Written(Shown, state, simulation, generation));
}

[Description("A design with the maps formed for one object, ready to assign")]
internal sealed record FormedAppearance(FormedSurface Surface, MaterialFinish Finish, MaterialBake Bake) : MaterialAppearance {
    public override string Title => Finish.Title;

    public override Option<UnitsNet.Length> Repeat => None;

    public override MaterialAppearance Mapped(int channel, Option<UnitsNet.Length> width) => this with { Surface = Surface with { Channel = channel } };

    public override IO<RenderMaterial> Create(RhinoDoc doc, Option<string> name = default)
        => Scopes.Transfer(Contents.Create(doc, new ContentSource.Type(typeof(FormedMaterial).GUID), name || Some(Title)), content =>
            from material in IO.lift(() => Conversions.Cast<FormedMaterial>(content, this))
            from written in Write(material)
            select (RenderMaterial)material).OnMainThread;

    public override IO<Unit> Write(RenderMaterial material)
        => (from held in IO.lift(() => Conversions.Cast<FormedMaterial>(material, material.Id))
            from stated in held.Binding.Change(_ => Surface)
            from remembered in Contents.Edit(held, DesignMaterial.Remember(Finish))
            from kept in held.Kept(Bake)
            select kept).OnMainThread;
}
