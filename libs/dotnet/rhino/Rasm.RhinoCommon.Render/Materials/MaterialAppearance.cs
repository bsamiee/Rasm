using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Units;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ParameterNames;
using Riok.Mapperly.Abstractions;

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

    [Description("The projection of the height map and the appearance on a mesh with those coordinates in channel one. The span on the displacement texture is centered on the surface")]
    public virtual Option<(TextureProjection Projection, MaterialAppearance Appearance)> OnDisplacedMesh() => None;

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

    public override IO<Unit> Write(RenderMaterial material) => Contents.Replace(material, Content).Map(static _ => unit);

    public override MaterialAppearance Mapped(int channel, Option<UnitsNet.Length> width) => this;

    public bool Equals([NotNullWhen(true)] StoredMaterial? other) => other is not null && other.Content.Id == Content.Id;

    public override int GetHashCode() => Content.Id.GetHashCode();
}

public sealed record PhysicalMaterial : MaterialAppearance {
    private sealed record Snapshot(Guid Id, uint? Document, LengthUnit Units, ContentSource.Xml Content, PhysicalMaterial Surface);

    [Description("A parameter of the material and the slot whose picture takes its place")]
    private sealed record Parameter(TextureType Role, string Name, Func<PhysicalMaterial, object> Read, Func<PhysicalMaterial, object, PhysicalMaterial> Write);

    private const string Multiplier = "emission-multiplier";
    private const string BaseAlpha = "pbr-use-base-color-texture-alpha";
    private const double Reflectance = 0.08d;

    private static readonly Seq<Parameter> s_parameters = [
        new(TextureType.PBR_BaseColor, PhysicallyBased.BaseColor, static held => held.BaseColor, static (held, value) => held with { BaseColor = (Color4f)value }),
        new(TextureType.PBR_Metallic, PhysicallyBased.Metallic, static held => held.Metallic, static (held, value) => held with { Metallic = (double)value }),
        new(TextureType.PBR_Roughness, PhysicallyBased.Roughness, static held => held.Roughness, static (held, value) => held with { Roughness = (double)value }),
        new(TextureType.PBR_Specular, PhysicallyBased.Specular, static held => held.Specular, static (held, value) => held with { Specular = (double)value }),
        new(TextureType.PBR_SpecularTint, PhysicallyBased.SpecularTint, static held => held.SpecularTint, static (held, value) => held with { SpecularTint = (double)value }),
        new(TextureType.PBR_Anisotropic, PhysicallyBased.Anisotropic, static held => held.Anisotropic, static (held, value) => held with { Anisotropic = (double)value }),
        new(TextureType.PBR_Anisotropic_Rotation, PhysicallyBased.AnisotropicRotation, static held => held.AnisotropicRotation, static (held, value) => held with { AnisotropicRotation = (UnitsNet.Angle)value }),
        new(TextureType.PBR_Subsurface, PhysicallyBased.Subsurface, static held => held.Subsurface, static (held, value) => held with { Subsurface = (double)value }),
        new(TextureType.PBR_SubsurfaceScattering, PhysicallyBased.SubsurfaceScatteringColor, static held => held.SubsurfaceScatteringColor, static (held, value) => held with { SubsurfaceScatteringColor = (Color4f)value }),
        new(TextureType.PBR_SubsurfaceScatteringRadius, PhysicallyBased.SubsurfaceScatteringRadius, static held => held.SubsurfaceScatteringRadius, static (held, value) => held with { SubsurfaceScatteringRadius = (UnitsNet.Length)value }),
        new(TextureType.PBR_Sheen, PhysicallyBased.Sheen, static held => held.Sheen, static (held, value) => held with { Sheen = (double)value }),
        new(TextureType.PBR_SheenTint, PhysicallyBased.SheenTint, static held => held.SheenTint, static (held, value) => held with { SheenTint = (double)value }),
        new(TextureType.PBR_Clearcoat, PhysicallyBased.Clearcoat, static held => held.Clearcoat, static (held, value) => held with { Clearcoat = (double)value }),
        new(TextureType.PBR_ClearcoatRoughness, PhysicallyBased.ClearcoatRoughness, static held => held.ClearcoatRoughness, static (held, value) => held with { ClearcoatRoughness = (double)value }),
        new(TextureType.Opacity, PhysicallyBased.Opacity, static held => held.Opacity, static (held, value) => held with { Opacity = (double)value }),
        new(TextureType.PBR_OpacityIor, PhysicallyBased.OpacityIor, static held => held.OpacityIOR, static (held, value) => held with { OpacityIOR = (double)value }),
        new(TextureType.PBR_OpacityRoughness, PhysicallyBased.OpacityRoughness, static held => held.OpacityRoughness, static (held, value) => held with { OpacityRoughness = (double)value }),
        new(TextureType.PBR_Alpha, PhysicallyBased.Alpha, static held => held.Alpha, static (held, value) => held with { Alpha = (double)value }),
        new(TextureType.PBR_Emission, PhysicallyBased.Emission, static held => held.Emission, static (held, value) => held with { Emission = (Color4f)value }),
    ];

    private static readonly Lazy<PhysicalMaterial> s_default = new(static () => {
        using Material material = new();
        material.ToPhysicallyBased();
        return Surface(material.PhysicallyBased, LengthUnit.Meters, 1d, []);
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

    public static double SpecularFor(double ior) {
        double amplitude = (ior - 1d) / (ior + 1d);
        return amplitude * amplitude / Reflectance;
    }

    public PhysicalMaterial() : this(s_default.Value) { }

    [MapperConstructor]
    internal PhysicalMaterial(UnitsNet.Angle anisotropicRotation, UnitsNet.Length subsurfaceScatteringRadius)
        => (AnisotropicRotation, SubsurfaceScatteringRadius) = (anisotropicRotation, subsurfaceScatteringRadius);

    // --- [SLOTS]

    private HashMap<TextureType, MaterialTexture> Slots => toHashMap(Textures.Map(static map => (map.Role, map)));

    [Description("What a slot shows without a picture, a number alike in each channel. A distance is in meters and an angle in turns. None for a slot that takes a picture alone")]
    public Option<Color4f> Level(TextureType role)
        => s_parameters.Find(row => row.Role == role).Map(row => row.Read(this) switch {
            Color4f color => color,
            UnitsNet.Length distance => Even(distance.Meters.ToDouble()),
            UnitsNet.Angle turn => Even(turn.Revolutions.ToDouble()),
            var number => Even((double)number),
        });

    public PhysicalMaterial With(TextureType role, Color4f level)
        => s_parameters.Find(row => row.Role == role).Map(row => row.Write(this, row.Read(this) switch {
            Color4f => level,
            UnitsNet.Length => UnitsNet.Length.FromMeters(Quantities.Exact(level.R)),
            UnitsNet.Angle => UnitsNet.Angle.FromRevolutions(Quantities.Exact(level.R)),
            _ => (double)level.R,
        })).IfNone(this);

    private static Color4f Even(double value) => new((float)value, (float)value, (float)value, 1f);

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

    public PhysicalMaterial WithSlots(Seq<TextureType> roles, PhysicalMaterial imported) {
        HashMap<TextureType, MaterialTexture> textures = imported.Slots;
        HashSet<TextureType> even = toHashSet(roles.Filter(role => !textures.ContainsKey(role)));
        PhysicalMaterial merged = WithTextures(roles.Choose(textures.Find));
        return s_parameters.Filter(row => even.Contains(row.Role)).Fold(merged with {
            Textures = merged.Textures.Filter(map => !even.Contains(map.Role)),
            EmissionMultiplier = roles.Exists(static role => role is TextureType.PBR_Emission) ? imported.EmissionMultiplier : EmissionMultiplier,
        }, (held, row) => row.Write(held, row.Read(imported)));
    }

    // --- [NATIVE MATERIALS]

    public static new IO<PhysicalMaterial> Read(RenderMaterial material)
        => ReadSurface(material).Map(surface => surface with {
            Source = Some(new Snapshot(material.Id, material.DocumentAssoc?.RuntimeSerialNumber, material.ModelUnits, new ContentSource.Xml(material.Xml), surface)),
        }).OnMainThread;

    private static IO<PhysicalMaterial> ReadSurface(RenderMaterial material) {
        return (from native in IO.lift(() => Fault.Unless(material.TypeId == ContentUuids.PhysicallyBasedMaterialType, RhinoReason.Mismatched, material.TypeId))
                from simulation in use(() => material.ToMaterial(RenderTexture.TextureGeneration.Skip))
                from surface in Calls.Of(() => simulation.PhysicallyBased)
                from textures in MaterialTexture.Read(material)
                let fields = material.Fields
                select Surface(surface, material.ModelUnits, Number(Multiplier, 1d), textures) with {
                    Specular = Number(PhysicallyBased.Specular, surface.Specular),
                    OpacityIOR = Number(PhysicallyBased.OpacityIor, surface.OpacityIOR),
                    Emission = Conversions.Present(fields.TryGetValue(PhysicallyBased.Emission, out Color4f color), color).IfNone(surface.Emission),
                    UseBaseColorAlpha = Conversions.Present(fields.TryGetValue(BaseAlpha, out bool alpha), alpha).IfNone(surface.UseBaseColorTextureAlphaForObjectAlphaTransparencyTexture),
                })
            .Bracket();

        double Number(string key, double fallback) => Conversions.Present(material.Fields.TryGetValue(key, out double scalar), scalar).IfNone(fallback);
    }

    [Description("What Rhino's simulation of a material holds. The textures are read by their owner, as a simulation knows no projection of theirs")]
    public static PhysicalMaterial Surface(Rhino.DocObjects.PhysicallyBasedMaterial surface, LengthUnit units, double emissionMultiplier, Seq<MaterialTexture> textures)
        => MaterialParameters.Read(surface, UnitsNet.Angle.FromRevolutions(Quantities.Exact(surface.AnisotropicRotation)),
            Quantities.From(surface.SubsurfaceScatteringRadius, units), emissionMultiplier, textures);

    [Description("Writes this into Rhino's simulation of a material, with the maps that are image files, as a content that shows itself this way does")]
    public Fin<Unit> Simulate(Material simulation, RhinoDoc? doc) {
        simulation.ToPhysicallyBased();
        Rhino.DocObjects.PhysicallyBasedMaterial surface = simulation.PhysicallyBased;
        LengthUnit units = doc?.ModelUnits ?? LengthUnit.Meters;
        float strength = (float)EmissionMultiplier;
        MaterialParameters.Write(this, surface);
        (surface.AnisotropicRotation, surface.SubsurfaceScatteringRadius) = (AnisotropicRotation.Revolutions.ToDouble(), Quantities.As(SubsurfaceScatteringRadius, units));
        surface.Emission = new Color4f(Emission.R * strength, Emission.G * strength, Emission.B * strength, 1f);
        return Textures.Traverse(map => map.Simulate(surface, doc, units)).As().Map(_ => {
            surface.SynchronizeLegacyMaterial();
            return unit;
        });
    }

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
           from edited in Contents.Edit(material, (parameters + textures + removed).Strict())
           select material;

    private Seq<(string Name, object Value)> Parameters(LengthUnit units) => [
        (PhysicallyBased.BRDF, BRDF switch {
            Rhino.DocObjects.PhysicallyBasedMaterial.BRDFs.GGX => "ggx",
            Rhino.DocObjects.PhysicallyBasedMaterial.BRDFs.Ward => "ward",
        }),
        .. s_parameters.Map(row => (row.Name, Value: row.Read(this) switch {
            UnitsNet.Length distance => Quantities.As(distance, units),
            UnitsNet.Angle turn => turn.Revolutions.ToDouble(),
            var value => value,
        })),
        (BaseAlpha, UseBaseColorAlpha),
        (Multiplier, EmissionMultiplier),
    ];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Mapper(RequiredMappingStrategy = RequiredMappingStrategy.Target)]
internal static partial class MaterialParameters {
    [MapProperty(nameof(Rhino.DocObjects.PhysicallyBasedMaterial.UseBaseColorTextureAlphaForObjectAlphaTransparencyTexture), nameof(PhysicalMaterial.UseBaseColorAlpha))]
    [MapperIgnoreTarget(nameof(PhysicalMaterial.ReflectiveIOR), Justification = "Specular already sets this dependent value")]
    internal static partial PhysicalMaterial Read(Rhino.DocObjects.PhysicallyBasedMaterial source, UnitsNet.Angle anisotropicRotation,
        UnitsNet.Length subsurfaceScatteringRadius, double emissionMultiplier, Seq<MaterialTexture> textures);

    [MapProperty(nameof(PhysicalMaterial.UseBaseColorAlpha), nameof(Rhino.DocObjects.PhysicallyBasedMaterial.UseBaseColorTextureAlphaForObjectAlphaTransparencyTexture))]
    [MapperIgnoreTarget(nameof(Rhino.DocObjects.PhysicallyBasedMaterial.ReflectiveIOR), Justification = "Specular already sets this dependent value")]
    [MapperIgnoreTarget(nameof(Rhino.DocObjects.PhysicallyBasedMaterial.AnisotropicRotation), Justification = "Written in turns by its caller")]
    [MapperIgnoreTarget(nameof(Rhino.DocObjects.PhysicallyBasedMaterial.SubsurfaceScatteringRadius), Justification = "Written in units of the model by its caller")]
    [MapperIgnoreTarget(nameof(Rhino.DocObjects.PhysicallyBasedMaterial.Emission), Justification = "Written at its strength by its caller")]
    internal static partial void Write(PhysicalMaterial source, Rhino.DocObjects.PhysicallyBasedMaterial target);
}
