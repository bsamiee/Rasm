using System.Globalization;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FormedSurface(Guid Design, Seq<SurfaceTarget> Wearers) {
    public int Channel { get; init; }

    public UnitsNet.Length Texel { get; init; }

    public UInt128 Sheet { get; init; }

    internal bool Covers(Seq<SurfaceTarget> targets) => Wearers.Head.Exists(first => targets.Exists(target => target == first));
}

[Guid("c1d6a0f4-3b52-4e0c-9a57-7e1f28b4d963")]
internal sealed class FormedMaterial : BakedMaterial<FormedMaterial, FormedSurface>, IDefined<ContentDefinition<FormedSurface>>, IAppearanceContent {
    public static ContentDefinition<FormedSurface> Definition { get; } = new(
        "Procedural on One Object", "A procedural material with the shelter, rain and edges of the object that wears it",
        new IconResource.Embedded(typeof(FormedMaterial).Assembly, "material.svg"), new FormedSurface(Guid.Empty, [])) {
        Fields = [
            ContentField.Of<FormedSurface, Guid>("source", static surface => surface.Design, static (surface, id) => surface with { Design = id }),
            ContentField.Of<FormedSurface, string>("wearers", static surface => string.Join(' ', surface.Wearers.Map(static wearer
                    => string.Create(CultureInfo.InvariantCulture, $"{wearer.Object}:{(int)wearer.Face.ComponentIndexType}:{wearer.Face.Index}"))),
                static (surface, text) => toSeq(text.Split(' ', StringSplitOptions.RemoveEmptyEntries)).Traverse(static part => Wearer(part)).As()
                    .ToFin(Fault.Of(RhinoReason.Unreadable, text)).Map(wearers => surface with { Wearers = wearers.Strict() })),
            ContentField.Of<FormedSurface, int>("channel", static surface => surface.Channel, static (surface, channel) => surface with { Channel = channel }),
            ContentField.Of<FormedSurface, double>("texel", static surface => surface.Texel.Meters.ToDouble(), static (surface, meters) => surface with { Texel = UnitsNet.Length.FromMeters(Quantities.Exact(meters)) }),
            ContentField.Of<FormedSurface, string>("sheet", static surface => surface.Sheet.ToString("x32", CultureInfo.InvariantCulture), static (surface, text) =>
                UInt128.TryParse(text, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out UInt128 sheet) ? surface with { Sheet = sheet } : Fault.Of(RhinoReason.Unreadable, text)),
        ],
        Embedded = Pictures,
    };

    private static Option<SurfaceTarget> Wearer(string text) => text.Split(':') switch {
        [var id, var type, var index] => from owner in parseGuid(id)
                                         from kind in parseInt(type)
                                         from face in parseInt(index)
                                         select new SurfaceTarget(owner, new ComponentIndex((ComponentIndexType)kind, face)),
        _ => None,
    };

    private bool _prepared;

    internal static Seq<FormedMaterial> Of(RhinoDoc doc, Guid design)
        => Contents.Listed<FormedMaterial>(doc).Filter(held => held.Binding.Read().ToOption().Exists(surface => surface.Design == design)).Strict();

    // --- [DESIGN]

    internal Option<DesignMaterial> Source => Optional(DocumentOwner ?? DocumentAssoc).Bind(doc => Binding.Read().ToOption().Bind(surface => Contents.Live<DesignMaterial>(doc, surface.Design)));

    public override Fin<MaterialFinish> Finish
        => Source.Match(
            Some: static design => design.Binding.Read(),
            None: () => DesignMaterial.Source(this).Bind(held => held.ToFin(Fault.Of(RhinoReason.Missing, nameof(DesignMaterial)))));

    internal IO<DesignMaterial> Restored(RhinoDoc doc)
        => Source.Match(Some: IO.pure, None: () => (
            from finish in IO.lift(() => Finish)
            from surface in IO.lift(Binding.Read)
            from material in Contents.Pending(finish.Create(doc, Some(Name)))
            from design in IO.lift(() => Conversions.Cast<DesignMaterial>(material, surface.Design))
            from named in IO.lift(() => design.Id = surface.Design)
            from attached in Commits.Commit(doc, Name, Contents.Attach(doc, design))
            select design).Bracket().OnMainThread);

    public Option<Guid> Follows => Source.Map(static design => design.Id);

    // --- [APPEARANCE]

    internal static IO<FormedMaterial> Create(RhinoDoc doc, FormedSurface surface, MaterialFinish finish, MaterialBake bake, string name)
        => Scopes.Transfer(Contents.Create(doc, new ContentSource.Type(typeof(FormedMaterial).GUID), Some(name)), content =>
            from material in IO.lift(() => Conversions.Cast<FormedMaterial>(content, surface.Design))
            from written in material.Write(surface, finish, bake)
            select material).OnMainThread;

    internal IO<Unit> Write(FormedSurface surface, MaterialFinish finish, MaterialBake bake)
        => Binding.Change(_ => surface).Map(unit) >> Contents.Edit(this, DesignMaterial.Remember(finish)).Map(unit) >> Kept(bake);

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
        => IO.lift(() => Written(Shown, state, simulation, generation))
            >> when(IO.lift(() => generation is RenderTexture.TextureGeneration.Allow && Shown.Exists(static bake => !bake.IsAvailable) && !Interlocked.Exchange(ref _prepared, value: true)),
                IO.lift(() => ignore(Session.StartAsync(Prepare())))).As();
}
