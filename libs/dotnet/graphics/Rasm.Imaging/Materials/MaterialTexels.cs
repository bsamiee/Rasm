using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct RoughnessLobe(float Roughness, float Anisotropy, Option<Angle> Tangent) {
    internal static RoughnessLobe Of(float roughness, Vector64<float> moment) {
        float strength = float.Min(float.Hypot(moment[0], moment[1]), 1f);
        return new(roughness, 1f - float.Sqrt((1f - strength) / (1f + strength)), strength > 0f ? Some(Angle.FromRadians(0.5f * float.Atan2(moment[1], moment[0]))) : None);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialTexels {
    private static readonly FrozenDictionary<material_property, MaterialChannel> s_channels = MaterialListing.Current.Channels.ToFrozenDictionary(static channel => channel.Property);

    private static readonly Seq<MaterialChannel> s_stored
        = toSeq(MaterialListing.Current.Channels).Filter(static channel => !channel.Derived && !MaterialListing.Current.Channels.Any(wider => wider.Covers(channel))).Strict();

    private static readonly material_texel s_unformed = s_stored.Fold(default(material_texel), static (texel, channel) => texel.With(channel.Property, channel.Unformed.AsSpan()));

    extension(material_property property) {
        public MaterialChannel Channel => s_channels[property];
    }

    extension(metal_surface_properties) {
        public static Vector64<float> SlopeMoment(float anisotropy, Angle tangent) {
            float narrowing = (1f - anisotropy) * (1f - anisotropy);
            (float sin, float cos) = float.SinCos(2f * (float)tangent.Radians);
            return (1f - narrowing) / (1f + narrowing) * Vector64.Create(cos, sin);
        }
    }

    extension(metal_surface_properties surface) {
        private Seq<(float Roughness, Vector64<float> Moment, float Share)> Highlights
            => [
                (surface.roughness, surface.anisotropy, 1f - surface.haze),
                (float.Lerp(surface.roughness, 1f, surface.haze_spread), (1f - 2f * surface.haze_crossing) * surface.anisotropy, surface.haze),
            ];

        public Seq<(RoughnessLobe Lobe, float Share)> SpecularLobes
            => surface.Highlights.Filter(static lobe => lobe.Share > 0f).Map(static lobe => (RoughnessLobe.Of(lobe.Roughness, lobe.Moment), lobe.Share)).Strict();

        public RoughnessLobe SpecularLobe {
            get {
                (float spread, Vector64<float> moment) = surface.Highlights.Fold((Spread: 0f, Moment: Vector64<float>.Zero), static (sum, lobe) => {
                    float share = lobe.Share * float.Pow(lobe.Roughness, 4f);
                    return (sum.Spread + share, sum.Moment + share * lobe.Moment);
                });
                return RoughnessLobe.Of(float.RootN(spread, 4), spread > 0f ? moment / spread : surface.anisotropy);
            }
        }

        public RoughnessLobe CoatLobe => RoughnessLobe.Of(surface.coat_roughness, surface.coat_anisotropy);
    }

    extension(material_texel) {
        public static Seq<MaterialChannel> Stored => s_stored;

        public static material_texel Unformed => s_unformed;
    }

    extension(material_texel texel) {
        public Vector4 Values(material_property property) => Padded(At(ref texel, property.Channel));

        public material_texel With(material_property property, ReadOnlySpan<float> values) {
            values.CopyTo(At(ref texel, property.Channel));
            return texel;
        }

        public Fin<material_texel> Validated()
            => toSeq(s_channels.Values).Filter(channel => !channel.Derived && Enumerable.Range(0, channel.Lanes)
                .Any(lane => !(texel.Values(channel.Property)[lane] >= channel.Least && texel.Values(channel.Property)[lane] <= channel.Most))).Strict() switch {
                    [] => texel,
                    var outside => Fault.Of(ImagingReason.Range, outside.Map(channel => (channel.Name, texel.Values(channel.Property)))),
                };
    }

    internal static Span<float> At(ref material_texel texel, MaterialChannel channel)
        => MemoryMarshal.Cast<material_texel, float>(new Span<material_texel>(ref texel)).Slice((int)channel.Property, channel.Lanes);

    internal static Vector4 Padded(ReadOnlySpan<float> lanes) {
        Vector4 padded = default;
        lanes.CopyTo(MemoryMarshal.Cast<Vector4, float>(new Span<Vector4>(ref padded)));
        return padded;
    }
}
