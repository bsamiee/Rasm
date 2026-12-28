using Rasm.Imaging.Materials;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ParameterNames;
using Riok.Mapperly.Abstractions;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PhysicalMaterial : MaterialAppearance {
    private sealed record Snapshot(Guid Id, uint? Document, LengthUnit Units, ContentSource.Xml Content, PhysicalMaterial Surface);

    private const string Multiplier = "emission-multiplier";
    private const string BaseAlpha = "pbr-use-base-color-texture-alpha";
    private const double Reflectance = 0.08d;
    private static readonly Lazy<PhysicalMaterial> s_default = new(static () => {
        using Material material = new();
        material.ToPhysicallyBased();
        return Surface(material.PhysicallyBased, LengthUnit.Meters, 1d, [], None);
    });

    public Rhino.DocObjects.PhysicallyBasedMaterial.BRDFs BRDF { get; init; }
    public Color4f BaseColor { get; init; }
    public double Metallic { get; init; }
    public double Roughness { get; init; }
    public double Specular { get; init; }
    public double SpecularTint { get; init; }
    public double Anisotropic { get; init; }
    public UnitsNet.Angle AnisotropicRotation { get; init; }
    public double Subsurface { get; init; }
    public Color4f SubsurfaceScatteringColor { get; init; }
    public UnitsNet.Length SubsurfaceScatteringRadius { get; init; }
    public double Sheen { get; init; }
    public double SheenTint { get; init; }
    public double Clearcoat { get; init; }
    public double ClearcoatRoughness { get; init; }
    public double Opacity { get; init; }
    public double OpacityIOR { get; init; }
    public double OpacityRoughness { get; init; }
    public double Alpha { get; init; }
    public bool UseBaseColorAlpha { get; init; }
    public Color4f Emission { get; init; }
    public double EmissionMultiplier { get; init; }
    public Seq<MaterialTexture> Textures {
        get;
        init => field = toSeq(value.AsEnumerable().GroupBy(static texture => texture.Role).Select(static group => group.Last())).Strict();
    }
    public Option<MaterialFinish> Original { get; init; }
    private Option<Snapshot> Source { get; init; }

    public override string Title => Textures.Choose(static map => map.File).Head
        .Map(static file => Path.GetFileNameWithoutExtension(file.To())).IfNone("Physically Based");

    public override Option<UnitsNet.Length> Repeat => Textures.Choose(static map => map.Projection)
        .Choose(static projection => projection is TextureProjection.Boxed box ? Some(box.Width) : None).Head;

    public double ReflectiveIOR {
        get {
            double amplitude = double.Sqrt(Specular * Reflectance);
            return (1d + amplitude) / (1d - amplitude);
        }
        init => Specular = SpecularFor(value);
    }

    internal static double SpecularFor(double ior) {
        double amplitude = (ior - 1d) / (ior + 1d);
        return amplitude * amplitude / Reflectance;
    }

    public PhysicalMaterial() : this(s_default.Value) { }

    [MapperConstructor]
    internal PhysicalMaterial(UnitsNet.Angle anisotropicRotation, UnitsNet.Length subsurfaceScatteringRadius)
        => (AnisotropicRotation, SubsurfaceScatteringRadius) = (anisotropicRotation, subsurfaceScatteringRadius);

    private HashMap<TextureType, MaterialTexture> Slots => toHashMap(Textures.Map(static map => (map.Role, map)));

    public PhysicalMaterial WithTextures(Seq<MaterialTexture> textures) {
        HashMap<TextureType, MaterialTexture> existing = Slots;
        return this with {
            Textures = Textures + textures.Map(next => existing.Find(next.Role).Map(held => next with {
                Projection = held.Projection || next.Projection,
                Amount = held.Amount || next.Amount,
                Enabled = held.Enabled,
                Linear = next.Source is ContentSource.Image ? held.Linear || next.Linear : next.Linear,
                UseAlpha = next.Source is ContentSource.Image ? held.UseAlpha || next.UseAlpha : next.UseAlpha,
            }).IfNone(next)),
        };
    }

    public PhysicalMaterial WithTextures(MaterialMaps maps, PhysicalMaterial imported) {
        Seq<TextureType> roles = MaterialTexture.Supplied(maps);
        HashMap<TextureType, MaterialTexture> textures = imported.Slots;
        HashSet<TextureType> uniform = toHashSet(roles.Filter(role => !textures.ContainsKey(role)));
        PhysicalMaterial merged = WithTextures(roles.Choose(textures.Find));
        return merged with {
            Textures = merged.Textures.Filter(map => !uniform.Contains(map.Role)),
            BaseColor = Level(TextureType.PBR_BaseColor).BaseColor,
            Metallic = Level(TextureType.PBR_Metallic).Metallic,
            Roughness = Level(TextureType.PBR_Roughness).Roughness,
            Specular = Level(TextureType.PBR_Specular).Specular,
            SpecularTint = Level(TextureType.PBR_SpecularTint).SpecularTint,
            Anisotropic = Level(TextureType.PBR_Anisotropic).Anisotropic,
            AnisotropicRotation = Level(TextureType.PBR_Anisotropic_Rotation).AnisotropicRotation,
            Subsurface = Level(TextureType.PBR_Subsurface).Subsurface,
            SubsurfaceScatteringColor = Level(TextureType.PBR_SubsurfaceScattering).SubsurfaceScatteringColor,
            SubsurfaceScatteringRadius = Level(TextureType.PBR_SubsurfaceScatteringRadius).SubsurfaceScatteringRadius,
            Sheen = Level(TextureType.PBR_Sheen).Sheen,
            SheenTint = Level(TextureType.PBR_SheenTint).SheenTint,
            Clearcoat = Level(TextureType.PBR_Clearcoat).Clearcoat,
            ClearcoatRoughness = Level(TextureType.PBR_ClearcoatRoughness).ClearcoatRoughness,
            Opacity = Level(TextureType.Opacity).Opacity,
            OpacityIOR = Level(TextureType.PBR_OpacityIor).OpacityIOR,
            OpacityRoughness = Level(TextureType.PBR_OpacityRoughness).OpacityRoughness,
            Alpha = Level(TextureType.PBR_Alpha).Alpha,
            Emission = Level(TextureType.PBR_Emission).Emission,
            EmissionMultiplier = roles.Exists(static role => role is TextureType.PBR_Emission) ? imported.EmissionMultiplier : EmissionMultiplier,
        };

        PhysicalMaterial Level(TextureType role) => uniform.Contains(role) ? imported : this;
    }

    // --- [NATIVE MATERIALS]

    public static IO<PhysicalMaterial> Read(RenderMaterial material)
        => ReadSurface(material).Map(surface => surface with {
            Source = Some(new Snapshot(material.Id, material.DocumentAssoc?.RuntimeSerialNumber, material.ModelUnits, new ContentSource.Xml(material.Xml), surface)),
        }).OnMainThread;

    private static IO<PhysicalMaterial> ReadSurface(RenderMaterial material) {
        return (from native in IO.lift(() => Fault.Unless(material.TypeId == ContentUuids.PhysicallyBasedMaterialType, RhinoReason.Mismatched, material.TypeId))
                from simulation in use(() => material.ToMaterial(RenderTexture.TextureGeneration.Skip))
                from surface in Calls.Of(() => simulation.PhysicallyBased)
                from original in IO.lift(() => DesignMaterial.Original(material))
                from textures in MaterialTexture.Read(material)
                let fields = material.Fields
                select Surface(surface, material.ModelUnits, Number(Multiplier, 1d), textures, original) with {
                    Specular = Number(PhysicallyBased.Specular, surface.Specular),
                    OpacityIOR = Number(PhysicallyBased.OpacityIor, surface.OpacityIOR),
                    Emission = Conversions.Present(fields.TryGetValue(PhysicallyBased.Emission, out Color4f color), color).IfNone(surface.Emission),
                    UseBaseColorAlpha = Conversions.Present(fields.TryGetValue(BaseAlpha, out bool alpha), alpha).IfNone(surface.UseBaseColorTextureAlphaForObjectAlphaTransparencyTexture),
                })
            .Bracket();

        double Number(string key, double fallback) => Conversions.Present(material.Fields.TryGetValue(key, out double scalar), scalar).IfNone(fallback);
    }

    internal static PhysicalMaterial Surface(
        Rhino.DocObjects.PhysicallyBasedMaterial surface, LengthUnit units, double multiplier, Seq<MaterialTexture> textures, Option<MaterialFinish> original)
        => MaterialParameters.Read(surface, UnitsNet.Angle.FromRevolutions(Quantities.Exact(surface.AnisotropicRotation)),
            Quantities.From(surface.SubsurfaceScatteringRadius, units), multiplier, textures, original);

    public override IO<RenderMaterial> Create(RhinoDoc doc, Option<string> name = default)
        => Scopes.Transfer(IO.lift(() => Source.Map<ContentSource>(source =>
                source.Document == doc.RuntimeSerialNumber && doc.RenderMaterials.Find(source.Id) is { } live && live.TypeId == ContentUuids.PhysicallyBasedMaterialType
                    ? new ContentSource.Copy(live) : source.Content).IfNone(static () => new ContentSource.Type(ContentUuids.PhysicallyBasedMaterialType)))
            .Bind(source => Contents.Create(doc, source, name || Some(Title))), content =>
            IO.lift(() => Conversions.Cast<RenderMaterial>(content, content.TypeId)).Bind(material => Write(material, Source))).OnMainThread;

    public override MaterialAppearance Mapped(int channel, Option<UnitsNet.Length> width)
        => this with {
            Textures = Textures.Map(texture => texture with {
                Projection = Some(texture.Projection.IfNone(static () => new TextureProjection.Mapped(1, TextureWrapType.Repeating)).On(channel, width || Repeat)),
            }).Strict(),
        };

    public override IO<Unit> Write(RenderMaterial material)
        => IO.lift(() => Source.Filter(source => source.Id == material.Id && source.Document == material.DocumentAssoc?.RuntimeSerialNumber
                && material.TypeId == ContentUuids.PhysicallyBasedMaterialType))
            .Bind(source => Write(material, source)).Map(static _ => unit).OnMainThread;

    private IO<RenderMaterial> Write(RenderMaterial material, Option<Snapshot> source)
        => from current in source.Match(Some: static saved => IO.pure(saved.Surface), None: () => ReadSurface(material))
           let units = material.ModelUnits
           let previous = source.Map(static saved => saved.Units).IfNone(units)
           let parameters = Parameters(units).Zip(current.Parameters(previous)).Filter(static pair => !Equals(pair.First.Value, pair.Second.Value))
               .Map(static pair => Step.Of<RenderContent>(target => target.SetParameter(pair.First.Name, pair.First.Value)))
           let before = current.Slots
           let after = Slots
           let removed = current.Textures.Filter(held => !after.ContainsKey(held.Role))
               .Map(static held => Step.Of<RenderContent>(target => target.DeleteChild(Rhino.Render.ChildSlotNames.PhysicallyBased.FromTextureType(held.Role), Contents.Context(target))))
           let textures = Textures.Choose(next => {
               Option<MaterialTexture> held = before.Find(next.Role).Map(map => !units.Equals(previous) && map.Amount.Exists(static amount => amount.IsRight)
                   ? map with { Amount = None } : map);
               return Conversions.Present(held != Some(next), next).Map(texture => texture.Edited(held));
           })
           let original = Conversions.Present(Original != current.Original, Original)
               .Map(static finish => finish.Map(DesignMaterial.Remember).IfNone(() => DesignMaterial.Forget)).ToSeq()
           from edited in Contents.Edit(material, (parameters + textures + removed + original).Strict())
           select material;

    private Seq<(string Name, object Value)> Parameters(LengthUnit units) => [
        (PhysicallyBased.BRDF, BRDF switch {
            Rhino.DocObjects.PhysicallyBasedMaterial.BRDFs.GGX => "ggx",
            Rhino.DocObjects.PhysicallyBasedMaterial.BRDFs.Ward => "ward",
        }),
        (PhysicallyBased.BaseColor, BaseColor),
        (PhysicallyBased.Metallic, Metallic),
        (PhysicallyBased.Roughness, Roughness),
        (PhysicallyBased.Specular, Specular),
        (PhysicallyBased.SpecularTint, SpecularTint),
        (PhysicallyBased.Anisotropic, Anisotropic),
        (PhysicallyBased.AnisotropicRotation, AnisotropicRotation.Revolutions.ToDouble()),
        (PhysicallyBased.Subsurface, Subsurface),
        (PhysicallyBased.SubsurfaceScatteringColor, SubsurfaceScatteringColor),
        (PhysicallyBased.SubsurfaceScatteringRadius, Quantities.As(SubsurfaceScatteringRadius, units)),
        (PhysicallyBased.Sheen, Sheen),
        (PhysicallyBased.SheenTint, SheenTint),
        (PhysicallyBased.Clearcoat, Clearcoat),
        (PhysicallyBased.ClearcoatRoughness, ClearcoatRoughness),
        (PhysicallyBased.Opacity, Opacity),
        (PhysicallyBased.OpacityIor, OpacityIOR),
        (PhysicallyBased.OpacityRoughness, OpacityRoughness),
        (PhysicallyBased.Alpha, Alpha),
        (BaseAlpha, UseBaseColorAlpha),
        (PhysicallyBased.Emission, Emission),
        (Multiplier, EmissionMultiplier),
    ];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Mapper(RequiredMappingStrategy = RequiredMappingStrategy.Target)]
internal static partial class MaterialParameters {
    [MapProperty(nameof(Rhino.DocObjects.PhysicallyBasedMaterial.UseBaseColorTextureAlphaForObjectAlphaTransparencyTexture), nameof(PhysicalMaterial.UseBaseColorAlpha))]
    [MapperIgnoreTarget(nameof(PhysicalMaterial.ReflectiveIOR), Justification = "Specular already sets this dependent value")]
    internal static partial PhysicalMaterial Read(Rhino.DocObjects.PhysicallyBasedMaterial source, UnitsNet.Angle anisotropicRotation,
        UnitsNet.Length subsurfaceScatteringRadius, double emissionMultiplier, Seq<MaterialTexture> textures, Option<MaterialFinish> original);
}
