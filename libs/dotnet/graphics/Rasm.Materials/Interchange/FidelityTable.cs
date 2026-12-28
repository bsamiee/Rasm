using System.Collections.Generic;
using System.Numerics;
using System.Resources;
using System.Runtime.Intrinsics;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Fidelity { Kept, Approximated, Dropped }

public enum FidelityCondition { Varies, ColorVaries, Even, Mixed, AboveOne, Tinted, Thin, Deep, Covered }

public sealed record FidelityRule(Fidelity Fidelity) {
    public Option<FidelityCondition> When { get; init; }
    public Option<string> As { get; init; }
    public Option<string> Unit { get; init; }
    public Option<string> Extension { get; init; }
    public Option<string> Conversion { get; init; }
    public Option<string> Reason { get; init; }
}

public sealed record PropertyFidelity(string Reader, material_property Property, FidelityRule Rule);

internal sealed record FidelityTable(string Title, FidelityRule Otherwise, ImmutableDictionary<string, Seq<FidelityRule>> Properties) {
    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower), new OptionConverterFactory(), new SeqConverterFactory() },
    };
    private static readonly FrozenDictionary<string, FidelityTable> s_listed = Embedded();

    internal static FidelityTable Exr => s_listed["exr"];
    internal static FidelityTable OpenPbr => s_listed["open_pbr"];
    internal static FidelityTable PreviewSurface => s_listed["preview_surface"];
    internal static FidelityTable Gltf => s_listed["gltf"];

    private static FrozenDictionary<string, FidelityTable> Embedded() {
        using Stream source = typeof(FidelityTable).Assembly.GetManifestResourceStream("deliveries.json") ?? throw new MissingManifestResourceException("deliveries.json");
        return (JsonSerializer.Deserialize<ImmutableDictionary<string, ImmutableDictionary<string, FidelityTable>>>(source, s_json) ?? throw new JsonException(nameof(FidelityTable)))
            .Values.Single().ToFrozenDictionary(StringComparer.Ordinal);
    }

    internal bool States(material_property property)
        => Properties.GetValueOrDefault(property.Channel.Name, [Otherwise]).Exists(static rule => rule.Fidelity is not Fidelity.Dropped);

    internal Seq<material_property> Stated => material_texel.Stored.Map(static channel => channel.Property).Filter(States).Strict();

    internal Fin<Seq<PropertyFidelity>> Of(MaterialMaps maps) => maps.Stored.Map(Rows);

    internal Seq<PropertyFidelity> Rows(MaterialMaps stored)
        => material_texel.Stored.Filter(channel => stored.Matters(channel.Property)).Map(channel => new PropertyFidelity(Title, channel.Property,
            Properties.GetValueOrDefault(channel.Name, []).Find(rule => rule.When.ForAll(condition => stored.Meets(condition, channel.Property))).IfNone(Otherwise))).Strict();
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
            [material_property.transmission] = (material_property.transmission, 3, true),
            [material_property.transmission_depth] = (material_property.transmission, 3, false),
            [material_property.scattering] = (material_property.transmission, 3, false),
            [material_property.transmission_scatter_anisotropy] = (material_property.transmission, 3, false),
            [material_property.dispersion] = (material_property.transmission, 3, false),
            [material_property.thickness] = (material_property.transmission, 3, true),
            [material_property.subsurface] = (material_property.subsurface, 3, true),
            [material_property.subsurface_radius] = (material_property.subsurface, 3, true),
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
            FidelityCondition.Tinted => maps.Any(property, [], static (_, value) => value.X != value.Y || value.Y != value.Z),
            FidelityCondition.Thin => maps.Reaches(material_property.geometry_thin_walled),
            FidelityCondition.Covered => !maps.Levelled,
            FidelityCondition.Deep => maps.Range(property).Most.X is 0f && maps.Range(material_property.geometry_thin_walled).Least.X < 1f,
        };
    }
}
