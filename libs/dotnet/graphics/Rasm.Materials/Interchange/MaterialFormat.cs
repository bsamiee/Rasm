using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Intrinsics;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Fidelity { Kept, Approximated, Dropped }

public enum FidelityCondition { Varies, ColorVaries, Even, Mixed, AboveOne, Tinted, PartClear, PartScattering, Thin, Deep, Covered }

public sealed record FidelityRule(Fidelity Fidelity) {
    public Option<FidelityCondition> When { get; init; }
    public Option<string> As { get; init; }
    public Option<string> Unit { get; init; }
    public Option<string> Extension { get; init; }
    public Option<string> Conversion { get; init; }
    public Option<string> Reason { get; init; }
}

public sealed record PropertyFidelity(string Reader, material_property Property, FidelityRule Rule) {
    private static readonly FrozenSet<material_property> s_relief = FrozenSet.ToFrozenSet([
        material_property.height, material_property.slope, material_property.slope_variance, material_property.slope_covariance, material_property.spread_slope,
        material_property.coat_height, material_property.coat_slope, material_property.coat_slope_variance, material_property.coat_slope_covariance,
        material_property.displacement, material_property.visibility, material_property.glint_density, material_property.glint_roughness,
        material_property.coarse_glint_density, material_property.coarse_glint_roughness, material_property.coarse_glint_share,
    ]);

    public bool IsSeen => (int)Property * sizeof(float) < Unsafe.SizeOf<metal_surface_properties>() || s_relief.Contains(Property);
}

public sealed record FidelityTable(string Reader, FidelityRule Otherwise, HashMap<material_property, Seq<FidelityRule>> Rules) {
    private sealed record Delivery(string Title, FidelityRule Otherwise, ImmutableDictionary<string, Seq<FidelityRule>> Properties);

    [JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Skip)]
    private sealed record Listing(ImmutableDictionary<string, Delivery> Deliveries);

    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower), new OptionConverterFactory(), new SeqConverterFactory() },
    };
    private static readonly FrozenDictionary<string, FidelityTable> s_listed = Read(MaterialListing.Source.Span);

    public static FidelityTable Exr => s_listed["exr"];
    public static FidelityTable OpenPbr => s_listed["open_pbr"];
    public static FidelityTable PreviewSurface => s_listed["preview_surface"];
    public static FidelityTable Gltf => s_listed["gltf"];

    private static FrozenDictionary<string, FidelityTable> Read(ReadOnlySpan<byte> listing) {
        FrozenDictionary<string, material_property> names = MaterialListing.Current.Channels.ToFrozenDictionary(static channel => channel.Name, static channel => channel.Property, StringComparer.Ordinal);
        return (JsonSerializer.Deserialize<Listing>(listing, s_json) ?? throw new JsonException(nameof(FidelityTable))).Deliveries
            .ToFrozenDictionary(static row => row.Key, row => new FidelityTable(row.Value.Title, row.Value.Otherwise,
                toHashMap(row.Value.Properties.Select(rules => (names[rules.Key], rules.Value)))), StringComparer.Ordinal);
    }

    public Seq<material_property> Stated => material_texel.Stored.Map(static channel => channel.Property).Filter(States).Strict();

    public bool States(material_property property) => Rules.Find(property).IfNone([Otherwise]).Exists(static rule => rule.Fidelity is not Fidelity.Dropped);

    public Fin<Seq<PropertyFidelity>> Of(MaterialMaps maps) => maps.Stored.Map(Rows);

    internal Seq<PropertyFidelity> Rows(MaterialMaps stored)
        => material_texel.Stored.Map(static channel => channel.Property).Filter(stored.Matters).Map(property => new PropertyFidelity(Reader, property,
            Rules.Find(property).IfNone([]).Find(rule => rule.When.ForAll(condition => stored.Meets(condition, property))).IfNone(Otherwise))).Strict();
}

public sealed record MaterialImport(string Name, MaterialMaps Maps, Seq<string> Unread) {
    [Description("Width of a repeat the relief in meters was worked out for, where the source states none. Ask for the real one and lay the maps at it")]
    public Option<UnitsNet.Length> AssumedWidth { get; init; }
}

public abstract record MaterialFormat {
    public static Seq<MaterialFormat> Listed => [new MaterialX(), new GltfMaterials(), new UsdMaterials(), new MaterialExr(), new TextureSet()];

    public abstract string Name { get; }

    public abstract Seq<string> Extensions { get; }

    public virtual Seq<string> Written => Extensions;

    public virtual Seq<material_property> Properties => material_texel.Stored.Map(static channel => channel.Property).Strict();

    public static Option<MaterialFormat> Of(string path)
        => Listed.Find(format => format.Holds(path)) || Some<MaterialFormat>(new TextureSet()).Filter(_ => Directory.Exists(path));

    public bool Holds(string path) => Extensions.Exists(extension => path.EndsWith(extension, StringComparison.OrdinalIgnoreCase));

    public abstract Fin<Seq<PropertyFidelity>> Fidelity(MaterialMaps maps);

    public abstract IO<Seq<(string Name, BlobSource Source)>> Files(MaterialMaps maps, string file);

    public abstract IO<Seq<MaterialImport>> Read(string path);

    public IO<Seq<string>> Write(MaterialMaps maps, string path)
        => from target in IO.lift(() => FilePath.From(Path.GetFullPath(path)))
           from files in Files(maps, Path.GetFileName(target.To()))
           from placed in IO.lift(() => files.Traverse(file => FilePath.From(Path.GetFullPath(file.Name, target.Folder.To())).Map(at => (Target: at, file.Source))).As())
           from saved in FilePublication.Together(placed, FileWriteMode.Overwrite, Durability.Atomic)
           select placed.Map(static file => file.Target.To()).Strict();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MaterialReading {
    private static readonly FrozenDictionary<material_property, (material_property Weight, int Lane, bool Always)> s_weights
        = new Dictionary<material_property, (material_property, int, bool)> {
            [material_property.conductor] = (material_property.conductor, 3, true),
            [material_property.edge_tint] = (material_property.conductor, 3, false),
            [material_property.conductor_weight] = (material_property.conductor, 3, false),
            [material_property.haze] = (material_property.haze, 3, true),
            [material_property.haze_roughness] = (material_property.haze, 3, true),
            [material_property.haze_anisotropy] = (material_property.haze, 3, false),
            [material_property.haze_within] = (material_property.haze, 3, false),
            [material_property.transmission] = (material_property.transmission, 3, true),
            [material_property.transmission_depth] = (material_property.transmission, 3, false),
            [material_property.scattering] = (material_property.transmission, 3, false),
            [material_property.transmission_scatter_anisotropy] = (material_property.transmission, 3, false),
            [material_property.dispersion] = (material_property.transmission, 3, false),
            [material_property.thickness] = (material_property.transmission, 3, true),
            [material_property.subsurface] = (material_property.subsurface, 3, true),
            [material_property.subsurface_radius] = (material_property.subsurface, 3, false),
            [material_property.subsurface_scatter_anisotropy] = (material_property.subsurface, 3, false),
            [material_property.coat] = (material_property.coat, 3, true),
            [material_property.coat_roughness] = (material_property.coat, 3, true),
            [material_property.coat_ior] = (material_property.coat, 3, true),
            [material_property.coat_darkening] = (material_property.coat, 3, true),
            [material_property.coat_anisotropy] = (material_property.coat, 3, false),
            [material_property.coat_thickness] = (material_property.coat, 3, false),
            [material_property.coat_slope] = (material_property.coat, 3, false),
            [material_property.coat_slope_variance] = (material_property.coat, 3, false),
            [material_property.coat_slope_covariance] = (material_property.coat, 3, false),
            [material_property.fuzz] = (material_property.fuzz, 3, true),
            [material_property.fuzz_roughness] = (material_property.fuzz, 3, true),
            [material_property.fuzz_lean] = (material_property.fuzz, 3, false),
            [material_property.thin_film_thickness] = (material_property.thin_film_weight, 0, true),
            [material_property.thin_film_ior] = (material_property.thin_film_weight, 0, true),
            [material_property.emission] = (material_property.emission, 3, true),
            [material_property.glint_roughness] = (material_property.glint_density, 0, false),
            [material_property.coarse_glint_density] = (material_property.glint_density, 0, false),
            [material_property.coarse_glint_roughness] = (material_property.coarse_glint_density, 0, false),
            [material_property.coarse_glint_share] = (material_property.coarse_glint_density, 0, false),
            [material_property.fluorescence] = (material_property.fluorescence, 3, true),
            [material_property.fluorescence_band] = (material_property.fluorescence, 3, true),
        }.ToFrozenDictionary();

    extension(MaterialMaps maps) {
        internal bool Reaches(material_property property, int lane = 0) => maps.Range(property).Most[lane] > 0f;

        internal bool Varies(material_property property, int lanes = 4)
            => Enumerable.Range(0, int.Min(lanes, property.Channel.Lanes)).Any(maps.Range(property).Varies);

        internal bool Matters(material_property property)
            => property is material_property.coat_height ? !maps.Levelled
                : s_weights.TryGetValue(property, out (material_property Weight, int Lane, bool Always) gate) switch {
                    true when !maps.Reaches(gate.Weight, gate.Lane) => false,
                    true when gate.Always => true,
                    _ => maps.Varies(property) || maps.Range(property).Least != material_texel.Unformed.Values(property),
                };

        private bool Levelled
            => (maps.Plane(material_property.coat_height), maps.Plane(material_property.height)) switch {
                ( { IsSome: true } outer, { IsSome: true } inner) => (outer, inner).Apply(static (above, below) => above.Matches(below)).As().IfNone(false),
                ( { IsNone: true }, { IsNone: true }) => maps.Range(material_property.coat_height).Least == maps.Range(material_property.height).Least,
                _ => false,
            };

        internal bool Mixed => maps.Any(material_property.conductor, [material_property.@base, material_property.conductor_weight], static (texel, conductor)
            => conductor.W is > 0f and < 1f && Vector3.GreaterThanAny(
                Vector3.Abs(texel.surface.@base.AsVector3() * texel.surface.@base[3] - conductor.AsVector3() * texel.surface.conductor_weight), new Vector3(1f / byte.MaxValue)));

        internal bool Any(material_property property, Seq<material_property> others, Func<material_texel, Vector4, bool> holds)
            => maps.Range(property, others, (texel, value) => new Vector4(holds(texel, value) ? 1f : 0f)).Most.X > 0f;

        internal bool Meets(FidelityCondition condition, material_property property) => condition switch {
            FidelityCondition.Varies => maps.Varies(property),
            FidelityCondition.ColorVaries => maps.Varies(property, lanes: 3),
            FidelityCondition.Even => !maps.Varies(property),
            FidelityCondition.Mixed => maps.Mixed,
            FidelityCondition.AboveOne => Vector3.GreaterThanAny(maps.Range(property).Most.AsVector3(), Vector3.One),
            FidelityCondition.Tinted => maps.Range(property) is var range && (range.Least.AsVector3() != Vector3.One || range.Most.AsVector3() != Vector3.One),
            FidelityCondition.PartClear => maps.Any(material_property.transmission, [], static (_, clear) => clear.W is > 0f and < 1f),
            FidelityCondition.PartScattering => maps.Any(material_property.subsurface, [], static (_, scattered) => scattered.W is > 0f and < 1f),
            FidelityCondition.Thin => maps.Reaches(material_property.geometry_thin_walled),
            FidelityCondition.Covered => !maps.Levelled,
            FidelityCondition.Deep => maps.Range(property).Most.X is 0f && maps.Range(material_property.geometry_thin_walled).Least.X < 1f,
        };
    }
}
