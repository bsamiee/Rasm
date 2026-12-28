using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using Rasm.Editing.Quantities;
using Rasm.Imaging;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using UnitsNet;
using static Rasm.Imaging.Shading.ShadingTypes;
using static Rasm.Materials.MaterialTypes;

namespace Rasm.Materials.Maps;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct RoughnessLobe(float Roughness, float Anisotropy, Option<Angle> Tangent) {
    internal static RoughnessLobe Of(material_highlight highlight) {
        Vector2 direction = material_moment_direction(highlight.moment);
        return new(highlight.roughness, direction.X, direction.X > 0f ? Some(Angle.FromRadians(-direction.Y)) : None);
    }
}

internal sealed record Derivation(Func<material_texel, Vector4> Value, Seq<(MaterialProperty Property, Func<material_texel, Vector4, Vector4> Value)> Inverse) {
    internal static Derivation Color { get; } = new(
        static texel => new Vector4(texel.surface.WeightedBase, texel.surface.opacity), [
            (MaterialProperty.Base, static (texel, color) => new Vector4(color.AsVector3() / Vector3.Max(texel.surface.Returned, new Vector3(1e-3f)), 1f)),
            (MaterialProperty.Conductor, static (texel, color) => color with { W = texel.surface.conductor[3] }),
            (MaterialProperty.GeometryOpacity, static (_, color) => new Vector4(color.W, 0f, 0f, 0f)),
        ]);

    internal static Derivation Normal(MaterialProperty slope) => new(
        texel => new Vector4(material_slope_normal(texel.Values(slope).AsVector2()), 0f),
        [(slope, static (_, normal) => new Vector4(-normal.X, normal.Y, 0f, 0f) / float.Max(normal.Z, 1e-3f))]);

    internal static Derivation Roughness(Func<shading_surface_properties, material_highlight> highlight, MaterialProperty stored, MaterialProperty variance) => new(
        texel => new Vector4(material_highlight_resolved(highlight(texel.surface), texel.Values(variance).X, Vector2.Zero).roughness, 0f, 0f, 0f),
        [(stored, (texel, seen) => new Vector4(float.RootN(float.Max(float.Pow(seen.X, 4f) - texel.Values(variance).X, 0f), 4), 0f, 0f, 0f))]);

    internal static Derivation Direction(
        Func<shading_surface_properties, material_highlight> highlight, MaterialProperty stored, MaterialProperty variance, MaterialProperty covariance) => new(
        texel => new Vector4(material_moment_direction(
            material_highlight_resolved(highlight(texel.surface), texel.Values(variance).X, texel.Values(covariance).AsVector2()).moment), 0f, 0f),
        [(stored, static (_, seen) => shading_surface_properties.SlopeMoment(seen.X, Angle.FromRadians(-seen.Y)).ToVector128().AsVector4())]);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialTexels {
    private static readonly FrozenDictionary<MaterialProperty, MaterialChannel> s_channels = MaterialListing.Current.Channels.ToFrozenDictionary(static channel => channel.Property);

    internal static FrozenDictionary<MaterialProperty, Derivation> Derivations { get; } = new Dictionary<MaterialProperty, Derivation> {
        [MaterialProperty.Color] = Derivation.Color,
        [MaterialProperty.GeometryNormal] = Derivation.Normal(MaterialProperty.Slope),
        [MaterialProperty.GeometryCoatNormal] = Derivation.Normal(MaterialProperty.CoatSlope),
        [MaterialProperty.ResolvedRoughness] = Derivation.Roughness(static surface => surface.Core, MaterialProperty.SpecularRoughness, MaterialProperty.SlopeVariance),
        [MaterialProperty.CoatResolvedRoughness] = Derivation.Roughness(static surface => surface.Coat, MaterialProperty.CoatRoughness, MaterialProperty.CoatSlopeVariance),
        [MaterialProperty.HazeResolvedRoughness] = Derivation.Roughness(static surface => surface.Haze, MaterialProperty.HazeRoughness, MaterialProperty.SlopeVariance),
        [MaterialProperty.JoinedRoughness] = Derivation.Roughness(static surface => surface.Highlight, MaterialProperty.SpecularRoughness, MaterialProperty.SlopeVariance),
        [MaterialProperty.Direction] = Derivation.Direction(
            static surface => surface.Core, MaterialProperty.Anisotropy, MaterialProperty.SlopeVariance, MaterialProperty.SlopeCovariance),
        [MaterialProperty.CoatDirection] = Derivation.Direction(
            static surface => surface.Coat, MaterialProperty.CoatAnisotropy, MaterialProperty.CoatSlopeVariance, MaterialProperty.CoatSlopeCovariance),
        [MaterialProperty.HazeDirection] = Derivation.Direction(
            static surface => surface.Haze, MaterialProperty.HazeAnisotropy, MaterialProperty.SlopeVariance, MaterialProperty.SlopeCovariance),
        [MaterialProperty.JoinedDirection] = Derivation.Direction(
            static surface => surface.Highlight, MaterialProperty.Anisotropy, MaterialProperty.SlopeVariance, MaterialProperty.SlopeCovariance),
    }.ToFrozenDictionary();

    private static readonly Seq<MaterialChannel> s_stored
        = toSeq(MaterialListing.Current.Channels).Filter(static channel => !channel.Derived && !MaterialListing.Current.Channels.Any(wider => wider.Covers(channel))).Strict();

    private static readonly Seq<MaterialProperty> s_properties = s_stored.Map(static channel => channel.Property).Strict();

    private static readonly material_texel s_unformed = s_stored.Fold(default(material_texel), static (texel, channel) => texel.With(channel.Property, channel.Unformed.AsSpan()));

    extension(parameter_scalar scalar) {
        public int Size => (int)parameter_scalar_size(scalar);
    }

    // --- [PROPERTIES]

    extension(MaterialProperty property) {
        internal MaterialChannel Channel => s_channels[property];

        [Description("What a person reads")]
        public string Title => property.Channel.Title;

        [Description("Name files give it, as specular_roughness")]
        public string Exchange => property.Channel.Exchange;

        [Description("Numbers it has at each place, a color with a weight having four")]
        public int Lanes => property.Channel.Lanes;

        [Description("Whether the first three are a color, in linear Rec.709")]
        public bool IsColor => property.Channel.Color;

        [Description("Unit and limits of its numbers")]
        public Scale Scale => MaterialEditor.Scaled(property.Channel.Unit, property.Channel.Code, whole: false, usual: None)
            .Within(property.Channel.Least is float.MinValue ? double.NegativeInfinity : property.Channel.Least, property.Channel.Most is float.MaxValue ? double.PositiveInfinity : property.Channel.Most);

        public Seq<MaterialProperty> Sources => property.Channel is { Derived: true } derived ? derived.Sources : [property];

        [Description("Rows of the surface record it is read from, one bit each, as a bake takes them")]
        public ulong Rows => property.Sources.Bind(static source => toSeq(source.Floats)).Fold(0ul, static (rows, lane) => rows | (1ul << (lane / Vector128<float>.Count)));

        internal IEnumerable<int> Floats => Enumerable.Range((int)property, property.Lanes);
    }

    // --- [SURFACES]

    extension(shading_surface_properties) {
        public static Vector64<float> SlopeMoment(float anisotropy, Angle tangent) {
            (float sin, float cos) = float.SinCos(2f * (float)tangent.Radians);
            return shading_surface_anisotropy_stretch(anisotropy) * Vector64.Create(cos, sin);
        }
    }

    extension(shading_surface_properties surface) {
        public Vector3 WeightedBase
            => shading_surface_color(surface.@base.AsVector4(), surface.conductor.AsVector4(), surface.conductor_weight, surface.haze.AsVector4(), surface.haze_within);

        [Description("Share of its base color a body shows with the haze from inside it, 1 where that haze is white or absent")]
        public Vector3 Returned => shading_surface_color(Vector4.One, Vector4.Zero, 0f, surface.haze.AsVector4(), surface.haze_within);

        internal material_highlight Core => Stated(surface.roughness, surface.anisotropy);

        internal material_highlight Haze => Stated(surface.haze_roughness, surface.haze_anisotropy);

        internal material_highlight Coat => Stated(surface.coat_roughness, surface.coat_anisotropy);

        internal material_highlight Highlight => material_exchange_highlight(surface);

        public RoughnessLobe SpecularLobe => RoughnessLobe.Of(surface.Highlight);

        public RoughnessLobe CoatLobe => RoughnessLobe.Of(surface.Coat);

        public Seq<(RoughnessLobe Lobe, Vector3 Share)> SpecularLobes {
            get {
                Vector3 haze = surface.haze.AsVector3() * surface.haze[3];
                return Seq<(RoughnessLobe Lobe, Vector3 Share)>((RoughnessLobe.Of(surface.Core), Vector3.One - haze), (RoughnessLobe.Of(surface.Haze), haze))
                    .Filter(static lobe => lobe.Share != Vector3.Zero).Strict();
            }
        }
    }

    private static material_highlight Stated(float roughness, Vector64<float> moment) => new() { roughness = roughness, moment = new Vector2(moment[0], moment[1]) };

    // --- [TEXELS]

    extension(material_texel) {
        internal static Seq<MaterialChannel> Stored => s_stored;

        [Description("Every property a texel stores, a part of a wider one left out")]
        public static Seq<MaterialProperty> Properties => s_properties;

        public static material_texel Unformed => s_unformed;
    }

    extension(material_texel texel) {
        public Vector4 Values(MaterialProperty property)
            => Derivations.TryGetValue(property, out Derivation? derived) ? derived.Value(texel) : Padded(At(ref texel, property.Channel));

        public material_texel With(MaterialProperty property, ReadOnlySpan<float> values) {
            values.CopyTo(At(ref texel, property.Channel));
            return texel;
        }

        internal material_texel With(MaterialProperty property, Vector4 values) => texel.With(property, MemoryMarshal.CreateReadOnlySpan(in values.X, 4)[..property.Channel.Lanes]);

        public Fin<material_texel> Validated() {
            float[] lanes = Floats(ref texel).ToArray();
            return s_stored.Filter(channel => !channel.Property.Floats.All(lane => lanes[lane] >= channel.Least && lanes[lane] <= channel.Most)).Strict() switch {
                [] => texel,
                var outside => Fault.Of(ImagingReason.Range, outside.Map(channel => (channel.Title, string.Join(", ", channel.Property.Floats.Select(lane => lanes[lane]))))),
            };
        }
    }

    internal static Span<float> Floats(ref material_texel texel) => MemoryMarshal.Cast<material_texel, float>(new Span<material_texel>(ref texel));

    internal static Span<float> At(ref material_texel texel, MaterialChannel channel) => Floats(ref texel).Slice((int)channel.Property, channel.Lanes);

    internal static Vector4 Padded(ReadOnlySpan<float> lanes) {
        Vector4 padded = default;
        lanes.CopyTo(MemoryMarshal.Cast<Vector4, float>(new Span<Vector4>(ref padded)));
        return padded;
    }
}
