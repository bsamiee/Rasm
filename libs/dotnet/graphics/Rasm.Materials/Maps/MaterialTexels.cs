using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using Rasm.Imaging;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Materials.Maps;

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

    private static readonly FrozenDictionary<material_property, (Seq<material_property> Sources, Func<material_texel, Vector4> Project)> s_projections
        = new Dictionary<material_property, (Seq<material_property>, Func<material_texel, Vector4>)> {
            [material_property.color] = ([material_property.@base, material_property.conductor, material_property.conductor_weight, material_property.opacity],
                static texel => new Vector4(texel.surface.WeightedBase, texel.surface.opacity)),
            [material_property.normal] = ([material_property.slope], static texel => Normal(texel.slope)),
            [material_property.coat_normal] = ([material_property.coat_slope], static texel => Normal(texel.coat_slope)),
            [material_property.resolved_roughness] = ([material_property.roughness, material_property.slope_variance],
                static texel => Resolved(texel.surface.roughness, texel.slope_variance)),
            [material_property.coat_resolved_roughness] = ([material_property.coat_roughness, material_property.coat_slope_variance],
                static texel => Resolved(texel.surface.coat_roughness, texel.coat_slope_variance)),
            [material_property.direction] = ([material_property.anisotropy], static texel => {
                RoughnessLobe lobe = RoughnessLobe.Of(texel.surface.roughness, texel.surface.anisotropy);
                return new Vector4(lobe.Anisotropy, lobe.Tangent.Map(static tangent => -(float)tangent.Radians).IfNone(0f), 0f, 0f);
            }
            ),
        }.ToFrozenDictionary();

    private static Vector4 Normal(Vector2 slope) => new(Vector3.Normalize(new Vector3(-slope.X, slope.Y, 1f)), 0f);

    private static Vector4 Resolved(float roughness, float variance) => new(float.Sqrt(float.Sqrt(float.Clamp(float.Pow(roughness, 4f) + variance, 0f, 1f))), 0f, 0f, 0f);

    private static readonly Seq<MaterialChannel> s_stored
        = toSeq(MaterialListing.Current.Channels).Filter(static channel => !channel.Derived && !MaterialListing.Current.Channels.Any(wider => wider.Covers(channel))).Strict();

    private static readonly material_texel s_unformed = s_stored.Fold(default(material_texel), static (texel, channel) => texel.With(channel.Property, channel.Unformed.AsSpan()));

    extension(material_scalar scalar) {
        public int Size => scalar switch {
            material_scalar.float32 => sizeof(float),
            material_scalar.uint32 => sizeof(uint),
            material_scalar.int32 => sizeof(int),
            material_scalar.uint16 => sizeof(ushort),
            material_scalar.uint8 => sizeof(byte),
        };
    }

    extension(material_property property) {
        public MaterialChannel Channel => s_channels[property];

        public Seq<material_property> Sources => property.Channel.Derived ? s_projections[property].Sources : [property];
    }

    extension(metal_surface_properties) {
        public static Vector64<float> SlopeMoment(float anisotropy, Angle tangent) {
            float narrowing = (1f - anisotropy) * (1f - anisotropy);
            (float sin, float cos) = float.SinCos(2f * (float)tangent.Radians);
            return (1f - narrowing) / (1f + narrowing) * Vector64.Create(cos, sin);
        }
    }

    extension(metal_surface_properties surface) {
        public Vector3 WeightedBase => Vector3.Lerp(surface.@base.AsVector3() * surface.@base[3], surface.conductor.AsVector3() * surface.conductor_weight, surface.conductor[3]);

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
        public Vector4 Values(material_property property)
            => property.Channel.Derived ? s_projections[property].Project(texel) : Padded(At(ref texel, property.Channel));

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
