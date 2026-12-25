using System.Numerics;
using System.Runtime.CompilerServices;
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
        public RoughnessLobe SpecularLobe {
            get {
                float narrow = (1f - surface.haze) * float.Pow(surface.roughness, 4f);
                float broad = surface.haze * float.Pow(float.Lerp(surface.roughness, 1f, surface.haze_spread), 4f);
                float variance = narrow + broad;
                float stretch = variance > 0f ? (narrow + (broad * (1f - (2f * surface.haze_crossing)))) / variance : 1f;
                return RoughnessLobe.Of(float.RootN(variance, 4), surface.anisotropy * stretch);
            }
        }

        public RoughnessLobe CoatLobe => RoughnessLobe.Of(surface.coat_roughness, surface.coat_anisotropy);
    }

    extension(material_texel) {
        internal static int Lanes => Unsafe.SizeOf<material_texel>() / sizeof(float);

        public static Seq<MaterialChannel> Stored { get; }
            = toSeq(MaterialListing.Current.Channels).Filter(static channel => channel.IsStored && !MaterialListing.Current.Channels.Any(wider => wider.Covers(channel))).Strict();

        public static material_texel Unformed { get; }
            = material_texel.Stored.Fold(default(material_texel), static (texel, channel) => texel.With(channel.Property, channel.Unformed.AsSpan()));
    }

    extension(material_texel texel) {
        public Vector4 Values(material_property property) {
            Vector4 values = default;
            At(ref texel, property).CopyTo(MemoryMarshal.CreateSpan(ref values.X, Unsafe.SizeOf<Vector4>() / sizeof(float)));
            return values;
        }

        public material_texel With(material_property property, ReadOnlySpan<float> values) {
            values.CopyTo(At(ref texel, property));
            return texel;
        }

        public Fin<material_texel> Validated()
            => Fault.Unless(
                MaterialListing.Current.Channels.All(channel => !channel.IsStored || !At(ref texel, channel.Property).ContainsAnyExceptInRange(channel.Least, channel.Most)),
                ImagingReason.Range, texel).Map(_ => texel);
    }

    private static Span<float> At(ref material_texel texel, material_property property)
        => MemoryMarshal.Cast<material_texel, float>(new Span<material_texel>(ref texel)).Slice((int)property, property.Channel.Lanes);
}
