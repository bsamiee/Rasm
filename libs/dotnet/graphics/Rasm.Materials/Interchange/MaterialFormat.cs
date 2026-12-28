using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Intrinsics;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Fidelity { Kept, Approximated, Dropped }

public enum FidelityCondition { Varies, ColorVaries, Even, Mixed, AboveOne, Tinted, Weighted, PartClear, PartScattering, Thin, Deep, Covered, Endless }

public sealed record FidelityRule(Fidelity Fidelity) {
    public Option<FidelityCondition> When { get; init; }
    public Option<string> As { get; init; }
    public Option<string> Unit { get; init; }
    public Option<string> Extension { get; init; }
    public Option<string> Conversion { get; init; }
    public Option<string> Reason { get; init; }

    [Description("Rules of a property whose lanes a reader keeps, keeps in part or lacks, one bit each. A color without its weight or a weight without its color loses nothing where the missing one is even and at its default")]
    public static Seq<FidelityRule> Of(MaterialChannel channel, uint kept, uint reduced, FidelityRule approximated) {
        uint whole = (1u << channel.Lanes) - 1u;
        FidelityRule held = approximated with { Fidelity = Fidelity.Kept, Reason = None };
        return (kept & whole, reduced & whole) switch {
            (0u, 0u) => [],
            (var every, _) when every == whole => [held],
            (0b1000u, _) => [approximated with { When = FidelityCondition.Tinted }, held],
            (0b0111u, _) => [approximated with { When = FidelityCondition.Weighted }, held],
            _ => [approximated],
        };
    }
}

public sealed record PropertyFidelity(string Reader, MaterialProperty Property, FidelityRule Rule) {
    private static readonly FrozenSet<MaterialProperty> s_relief = FrozenSet.ToFrozenSet([
        MaterialProperty.Height, MaterialProperty.Slope, MaterialProperty.SlopeVariance, MaterialProperty.SlopeCovariance, MaterialProperty.SpreadSlope,
        MaterialProperty.CoatHeight, MaterialProperty.CoatSlope, MaterialProperty.CoatSlopeVariance, MaterialProperty.CoatSlopeCovariance,
        MaterialProperty.Displacement, MaterialProperty.Visibility, MaterialProperty.GlintDensity, MaterialProperty.GlintRoughness,
        MaterialProperty.CoarseGlintDensity, MaterialProperty.CoarseGlintRoughness, MaterialProperty.CoarseGlintShare,
    ]);

    public bool IsSeen => (int)Property * sizeof(float) < Unsafe.SizeOf<metal_surface_properties>() || Property is >= MaterialProperty.Wall and <= MaterialProperty.WallShare || s_relief.Contains(Property);
}

public sealed record FidelityTable(string Reader, FidelityRule Otherwise, HashMap<MaterialProperty, Seq<FidelityRule>> Rules) {
    private sealed record Delivery(string Title, FidelityRule Otherwise, ImmutableDictionary<string, Seq<FidelityRule>> Properties);

    [JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Skip)]
    private sealed record Listing(ImmutableDictionary<string, Delivery> Deliveries);

    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        TypeInfoResolver = JsonTypeInfoResolver.Combine(LanguageExtJson.Instance, new DefaultJsonTypeInfoResolver()),
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.SnakeCaseLower) },
    };
    private static readonly FrozenDictionary<string, FidelityTable> s_listed = Read(MaterialListing.Source.Span);

    public static FidelityTable Exr => s_listed["exr"];
    public static FidelityTable OpenPbr => s_listed["open_pbr"];
    public static FidelityTable PreviewSurface => s_listed["preview_surface"];
    public static FidelityTable Gltf => s_listed["gltf"];
    internal static FidelityTable Textures => s_listed["textures"];

    private static FrozenDictionary<string, FidelityTable> Read(ReadOnlySpan<byte> listing) {
        FrozenDictionary<string, MaterialProperty> names = MaterialListing.Current.Channels.ToFrozenDictionary(static channel => channel.Name, static channel => channel.Property, StringComparer.Ordinal);
        return (JsonSerializer.Deserialize<Listing>(listing, s_json) ?? throw new JsonException(nameof(FidelityTable))).Deliveries
            .ToFrozenDictionary(static row => row.Key, row => new FidelityTable(row.Value.Title, row.Value.Otherwise,
                toHashMap(row.Value.Properties.Select(rules => (names[rules.Key], rules.Value)))), StringComparer.Ordinal);
    }

    public Seq<MaterialProperty> Stated => material_texel.Stored.Map(static channel => channel.Property).Filter(States).Strict();

    public bool States(MaterialProperty property) => Rules.Find(property).IfNone([Otherwise]).Exists(static rule => rule.Fidelity is not Fidelity.Dropped);

    [Description("Properties a reader holds as such, without those another one takes in")]
    internal Seq<MaterialProperty> Own => Stated.Filter(static property => property is not (MaterialProperty.SlopeVariance or MaterialProperty.SlopeCovariance
        or MaterialProperty.CoatSlopeVariance or MaterialProperty.CoatSlopeCovariance or MaterialProperty.CoatThickness)).Strict();

    public Fin<Seq<PropertyFidelity>> Of(MaterialMaps maps) => maps.Stored.Map(Rows);

    internal Seq<PropertyFidelity> Rows(MaterialMaps stored)
        => material_texel.Stored.Map(static channel => channel.Property).Filter(stored.Matters).Map(property => new PropertyFidelity(Reader, property, Rule(stored, property))).Strict();

    internal FidelityRule Rule(MaterialMaps stored, MaterialProperty property)
        => Rules.Find(property).IfNone([]).Find(rule => rule.When.ForAll(condition => stored.Meets(condition, property))).IfNone(Otherwise);

    [Description("What a file states beside its surface: constants its reader has no place for, and the finish of a coat a reader with one highlight took into the color")]
    internal string Statement(MaterialMaps stored, bool finish) {
        FrozenSet<MaterialProperty> lost = Rows(stored).Filter(row => row.Rule.Fidelity is Fidelity.Dropped
            || (finish && row.Property is MaterialProperty.Coat or MaterialProperty.CoatIor or MaterialProperty.CoatDarkening)).Map(static row => row.Property).ToFrozenSet();
        return JsonSerializer.Serialize(MaterialExr.Fields(stored, MaterialExr.Constants(stored).Filter(row => lost.Contains(row.Channel.Property)))
            .ToSeq().ToImmutableSortedDictionary(static row => row.Key, static row => row.Value, StringComparer.Ordinal), JsonSerializerOptions.Strict);
    }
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

    public virtual Seq<MaterialProperty> Properties => material_texel.Stored.Map(static channel => channel.Property).Strict();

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
    private static readonly FrozenDictionary<MaterialProperty, (MaterialProperty Weight, int Lane, bool Always)> s_weights = new (MaterialProperty Weight, int Lane, Seq<MaterialProperty> Always, Seq<MaterialProperty> Changed)[] {
        (MaterialProperty.Conductor, 3, [MaterialProperty.Conductor], [MaterialProperty.EdgeTint, MaterialProperty.ConductorWeight]),
        (MaterialProperty.Haze, 3, [MaterialProperty.Haze, MaterialProperty.HazeRoughness], [MaterialProperty.HazeAnisotropy, MaterialProperty.HazeWithin, MaterialProperty.HazeLean]),
        (MaterialProperty.Transmission, 3, [MaterialProperty.Transmission, MaterialProperty.Thickness], [
            MaterialProperty.TransmissionDepth, MaterialProperty.Scattering, MaterialProperty.TransmissionScatterAnisotropy, MaterialProperty.Dispersion,
        ]),
        (MaterialProperty.Subsurface, 3, [MaterialProperty.Subsurface], [MaterialProperty.SubsurfaceRadius, MaterialProperty.SubsurfaceScatterAnisotropy]),
        (MaterialProperty.Coat, 3, [MaterialProperty.Coat, MaterialProperty.CoatRoughness, MaterialProperty.CoatIor, MaterialProperty.CoatDarkening], [
            MaterialProperty.CoatAnisotropy, MaterialProperty.CoatThickness, MaterialProperty.CoatSlope, MaterialProperty.CoatSlopeVariance, MaterialProperty.CoatSlopeCovariance,
        ]),
        (MaterialProperty.Fuzz, 3, [MaterialProperty.Fuzz, MaterialProperty.FuzzRoughness], [MaterialProperty.FuzzLean]),
        (MaterialProperty.ThinFilmWeight, 0, [MaterialProperty.ThinFilmThickness, MaterialProperty.ThinFilmIor], []),
        (MaterialProperty.Emission, 3, [MaterialProperty.Emission], []),
        (MaterialProperty.Fluorescence, 3, [MaterialProperty.Fluorescence, MaterialProperty.FluorescenceBand], []),
        (MaterialProperty.GlintDensity, 0, [], [MaterialProperty.GlintRoughness, MaterialProperty.CoarseGlintDensity]),
        (MaterialProperty.CoarseGlintDensity, 0, [], [MaterialProperty.CoarseGlintRoughness, MaterialProperty.CoarseGlintShare]),
        (MaterialProperty.WallDepth, 0, [], material_texel.Stored.Map(static channel => channel.Property).Filter(static property => property is >= MaterialProperty.Wall and <= MaterialProperty.WallFrom and not MaterialProperty.WallDepth).Strict()),
    }.SelectMany(static row => row.Always.Map(property => (Property: property, Gate: (row.Weight, row.Lane, true))) + row.Changed.Map(property => (Property: property, Gate: (row.Weight, row.Lane, false))))
        .ToFrozenDictionary(static row => row.Property, static row => row.Gate);

    extension(MaterialMaps maps) {
        internal bool Reaches(MaterialProperty property, int lane = 0) => maps.Range(property).Most[lane] > 0f;

        internal bool Varies(MaterialProperty property, int lanes = 4)
            => Enumerable.Range(0, int.Min(lanes, property.Channel.Lanes)).Any(maps.Range(property).Varies);

        internal bool Matters(MaterialProperty property)
            => property is MaterialProperty.CoatHeight ? !maps.Levelled
                : s_weights.TryGetValue(property, out (MaterialProperty Weight, int Lane, bool Always) gate) switch {
                    true when !maps.Reaches(gate.Weight, gate.Lane) => false,
                    true when gate.Always => true,
                    _ => maps.Varies(property) || maps.Range(property).Least != material_texel.Unformed.Values(property),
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
