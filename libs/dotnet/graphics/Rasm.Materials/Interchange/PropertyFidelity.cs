using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Intrinsics;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Fidelity { Kept, Approximated, Dropped }

internal enum FidelityCondition { Varies, ColorVaries, Even, Mixed, AboveOne, Tinted, Weighted, PartClear, PartScattering, Thin, Deep, Covered, Endless }

[Description("What one reader makes of a property this material uses")]
public sealed record PropertyFidelity(Fidelity Fidelity) {
    private static readonly FrozenSet<MaterialProperty> s_relief = FrozenSet.ToFrozenSet([
        MaterialProperty.Height, MaterialProperty.Slope, MaterialProperty.SlopeVariance, MaterialProperty.SlopeCovariance, MaterialProperty.SpreadSlope,
        MaterialProperty.CoatHeight, MaterialProperty.CoatSlope, MaterialProperty.CoatSlopeVariance, MaterialProperty.CoatSlopeCovariance,
        MaterialProperty.Displacement, MaterialProperty.Visibility, MaterialProperty.GlintDensity, MaterialProperty.GlintRoughness,
        MaterialProperty.CoarseGlintDensity, MaterialProperty.CoarseGlintRoughness, MaterialProperty.CoarseGlintShare,
    ]);

    public string Reader { get; init; } = "";
    public MaterialProperty Property { get; init; }

    [Description("What the reader calls it")]
    public Option<string> As { get; init; }

    public Option<string> Unit { get; init; }
    public Option<string> Extension { get; init; }

    [Description("Function of the native library that turns the value into the one the reader takes")]
    public Option<string> Conversion { get; init; }

    public Option<string> Reason { get; init; }

    [JsonInclude]
    internal Option<FidelityCondition> When { get; init; }

    [Description("Whether a person sees it, apart from what only tells pieces and places from each other")]
    public bool IsSeen => (int)Property * sizeof(float) < Unsafe.SizeOf<metal_surface_properties>() || Property is >= MaterialProperty.Wall and <= MaterialProperty.WallShare || s_relief.Contains(Property);

    [Description("""
        The rows of a reader of your own, from the lanes of each property it keeps and those it keeps in part, one bit each.
        A color without its weight or a weight without its color loses nothing where the missing one is even and at its default
        """)]
    public static Fin<Seq<PropertyFidelity>> Of(string reader, MaterialMaps maps, Func<MaterialProperty, (uint Kept, uint Reduced, Option<string> Reason)> holds)
        => new FidelityTable(reader, new(Fidelity.Dropped), toHashMap(material_texel.Properties.Map(property => {
            (uint kept, uint reduced, Option<string> reason) = holds(property);
            return (property, Rules(property, kept, reduced, new(Fidelity.Approximated) { Reason = reason }));
        }))).Of(maps);

    internal static Seq<PropertyFidelity> Rules(MaterialProperty property, uint kept, uint reduced, PropertyFidelity approximated) {
        uint whole = (1u << property.Lanes) - 1u;
        PropertyFidelity held = approximated with { Fidelity = Fidelity.Kept, Reason = None };
        return (kept & whole, reduced & whole) switch {
            (0u, 0u) => [],
            (var every, _) when every == whole => [held],
            (0b1000u, _) => [approximated with { When = FidelityCondition.Tinted }, held],
            (0b0111u, _) => [approximated with { When = FidelityCondition.Weighted }, held],
            _ => [approximated],
        };
    }
}

internal sealed record FidelityTable(string Reader, PropertyFidelity Otherwise, HashMap<MaterialProperty, Seq<PropertyFidelity>> Rules) {
    private static readonly FrozenDictionary<string, FidelityTable> s_listed = FormatListing.Current.Deliveries.ToFrozenDictionary(static row => row.Key, static row =>
        new FidelityTable(row.Value.Title, row.Value.Otherwise, toHashMap(row.Value.Properties.Select(static rules => (FormatListing.Lane(rules.Key).Property, rules.Value)))), StringComparer.Ordinal);

    internal static FidelityTable Exr => s_listed["exr"];
    internal static FidelityTable OpenPbr => s_listed["open_pbr"];
    internal static FidelityTable PreviewSurface => s_listed["preview_surface"];
    internal static FidelityTable Gltf => s_listed["gltf"];
    internal static FidelityTable Textures => s_listed["textures"];

    internal Seq<MaterialProperty> Stated => material_texel.Properties.Filter(property => Rules.Find(property).IfNone([Otherwise]).Exists(static rule => rule.Fidelity is not Fidelity.Dropped)).Strict();

    [Description("Properties a reader holds as such, without those another one takes in")]
    internal Seq<MaterialProperty> Own => Stated.Filter(static property => property is not (MaterialProperty.SlopeVariance or MaterialProperty.SlopeCovariance
        or MaterialProperty.CoatSlopeVariance or MaterialProperty.CoatSlopeCovariance or MaterialProperty.CoatThickness)).Strict();

    internal Fin<Seq<PropertyFidelity>> Of(MaterialMaps maps) => maps.Stored.Map(Rows);

    internal Seq<PropertyFidelity> Rows(MaterialMaps stored)
        => material_texel.Properties.Filter(stored.Matters).Map(property => Row(stored, property) with { Reader = Reader, Property = property }).Strict();

    internal PropertyFidelity Row(MaterialMaps stored, MaterialProperty property)
        => Rules.Find(property).IfNone([]).Find(rule => rule.When.ForAll(condition => stored.Meets(condition, property))).IfNone(Otherwise);

    [Description("What a file states beside its surface: constants its reader has no place for, and the finish of a coat a reader with one highlight took into the color")]
    internal string Statement(MaterialMaps stored, bool finish) {
        FrozenSet<MaterialProperty> lost = Rows(stored).Filter(row => row.Fidelity is Fidelity.Dropped
            || (finish && row.Property is MaterialProperty.Coat or MaterialProperty.CoatIor or MaterialProperty.CoatDarkening)).Map(static row => row.Property).ToFrozenSet();
        return JsonSerializer.Serialize(MaterialExr.Fields(stored, MaterialExr.Constants(stored).Filter(row => lost.Contains(row.Channel.Property)))
            .ToSeq().ToImmutableSortedDictionary(static row => row.Key, static row => row.Value, StringComparer.Ordinal), JsonSerializerOptions.Strict);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MaterialReading {
    private static readonly FrozenDictionary<MaterialProperty, ((MaterialProperty Property, int Index) Weight, bool Always)> s_weights = FormatListing.Current.Weights
        .SelectMany(static row => Seq((Names: row.Value.Always, Always: true), (Names: row.Value.Changed, Always: false))
            .Bind(gate => gate.Names.Map(name => (FormatListing.Lane(name).Property, Gate: (FormatListing.Lane(row.Key), gate.Always)))))
        .ToFrozenDictionary(static row => row.Property, static row => row.Gate);

    extension(MaterialProperty property) {
        [Description("Property whose weight decides whether this one shows, itself where none does")]
        internal MaterialProperty Owner => s_weights.TryGetValue(property, out ((MaterialProperty Property, int Index) Weight, bool Always) gate) ? gate.Weight.Property : property;
    }

    extension(MaterialMaps maps) {
        internal bool Reaches(MaterialProperty property, int lane = 0) => maps.Range(property).Most[lane] > 0f;

        internal bool Varies(MaterialProperty property, int lanes = 4)
            => Enumerable.Range(0, int.Min(lanes, property.Lanes)).Any(maps.Range(property).Varies);

        internal bool Matters(MaterialProperty property) => property is MaterialProperty.CoatHeight ? !maps.Levelled : maps.Matters(property, maps.Range(property));

        [Description("Whether it shows where it reaches so far")]
        internal bool Matters(MaterialProperty property, LaneRange range)
            => s_weights.TryGetValue(property, out ((MaterialProperty Property, int Index) Weight, bool Always) gate) switch {
                true when !maps.Reaches(gate.Weight.Property, gate.Weight.Index) => false,
                true when gate.Always => true,
                _ => range.Least != range.Most || range.Least != material_texel.Unformed.Values(property),
            };

        private bool Levelled
            => (maps.Plane(MaterialProperty.CoatHeight), maps.Plane(MaterialProperty.Height)) switch {
                ( { IsSome: true } outer, { IsSome: true } inner) => (outer, inner).Apply(static (above, below) => above.Matches(below)).As().IfNone(noneValue: false),
                ( { IsNone: true }, { IsNone: true }) => maps.Range(MaterialProperty.CoatHeight).Least == maps.Range(MaterialProperty.Height).Least,
                _ => false,
            };

        internal bool Mixed => maps.Any(MaterialProperty.Conductor, [MaterialProperty.Base, MaterialProperty.ConductorWeight], static (texel, conductor)
            => conductor.W is > 0f and < 1f && Vector3.GreaterThanAny(
                Vector3.Abs(texel.surface.@base.AsVector3() * texel.surface.@base[3] - conductor.AsVector3() * texel.surface.conductor_weight), new Vector3(1f / byte.MaxValue)));

        [Description("The largest number stands for a thing that is nowhere near")]
        private bool Endless(MaterialProperty property)
            => maps.Range(property) is var range && (Vector4.EqualsAny(Vector4.Abs(range.Least), new Vector4(float.MaxValue)) || Vector4.EqualsAny(Vector4.Abs(range.Most), new Vector4(float.MaxValue)));

        [Description("Range of the numbers a picture can hold, as the largest one would leave no step for the rest")]
        internal LaneRange Bounded(MaterialProperty property)
            => maps.Endless(property) ? maps.Range(property, [], static (_, value) => Vector4.ConditionalSelect(Vector4.Equals(Vector4.Abs(value), new Vector4(float.MaxValue)), new Vector4(float.NaN), value))
                : maps.Range(property);

        internal bool Any(MaterialProperty property, Seq<MaterialProperty> others, Func<material_texel, Vector4, bool> holds)
            => maps.Range(property, others, (texel, value) => new Vector4(holds(texel, value) ? 1f : 0f)).Most.X > 0f;

        internal bool Meets(FidelityCondition condition, MaterialProperty property) => condition switch {
            FidelityCondition.Varies => maps.Varies(property),
            FidelityCondition.ColorVaries => maps.Varies(property, lanes: 3),
            FidelityCondition.Even => !maps.Varies(property),
            FidelityCondition.Mixed => maps.Mixed,
            FidelityCondition.AboveOne => Vector3.GreaterThanAny(maps.Range(property).Most.AsVector3(), Vector3.One),
            FidelityCondition.Tinted => maps.Range(property) is var range && (range.Least.AsVector3() != Vector3.One || range.Most.AsVector3() != Vector3.One),
            FidelityCondition.Weighted => maps.Range(property) is var range && (range.Least.W, range.Most.W) != (1f, 1f),
            FidelityCondition.Endless => maps.Endless(property),
            FidelityCondition.PartClear => maps.Any(MaterialProperty.Transmission, [], static (_, clear) => clear.W is > 0f and < 1f),
            FidelityCondition.PartScattering => maps.Any(MaterialProperty.Subsurface, [], static (_, scattered) => scattered.W is > 0f and < 1f),
            FidelityCondition.Thin => maps.Reaches(MaterialProperty.GeometryThinWalled),
            FidelityCondition.Covered => !maps.Levelled,
            FidelityCondition.Deep => maps.Range(property).Most.X is 0f && maps.Range(MaterialProperty.GeometryThinWalled).Least.X < 1f,
        };
    }
}
