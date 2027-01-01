using System.Collections.Generic;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialTexels {
    private static readonly Seq<TexelChannel> s_stored
        = toSeq(MaterialListing.Current.Channels).Filter(static channel => !channel.Derived && !MaterialListing.Current.Channels.Any(wider => wider.Covers(channel))).Strict();

    private static readonly FrozenDictionary<MaterialProperty, (TexelChannel Channel, TexelChannel Widest)> s_channels =
        MaterialListing.Current.Channels.ToFrozenDictionary(static channel => channel.Property, static channel => (channel, s_stored.Find(wider => wider.Covers(channel)).IfNone(channel)));

    private static readonly Seq<MaterialProperty> s_properties = s_stored.Map(static channel => channel.Property).Strict();
    private static readonly material_texel s_unformed = s_stored.Fold(default(material_texel), static (texel, channel) => texel.With(channel.Property, channel.Unformed.AsSpan()));

    // --- [CHANNELS]

    extension(parameter_scalar scalar) {
        public int Size => (int)parameter_scalar_size(scalar);
    }

    extension(TexelChannel channel) {
        internal TexelChannel Widest => s_channels[channel.Property].Widest;

        internal Seq<(MaterialProperty Property, Func<material_texel, Vector4, Vector4> Value)> Inverse => channel switch {
            { Color: true } => [
                (MaterialProperty.Base, static (texel, color) => new Vector4(color.AsVector3() / Vector3.Max(texel.surface.Returned, new Vector3(1e-3f)), 1f)),
                (MaterialProperty.Conductor, static (texel, color) => color with { W = texel.surface.conductor[3] }),
                (MaterialProperty.GeometryOpacity, static (_, color) => new Vector4(color.W, 0f, 0f, 0f)),
            ],
            { Transform: material_transform.direction_up } => [(channel.Sources[0], static (_, normal) => new Vector4(-normal.X, normal.Y, 0f, 0f) / float.Max(normal.Z, 1e-3f))],
            { Transform: material_transform.axis } => [(channel.Sources[1], static (_, seen) => shading_surface_properties.SlopeMoment(seen.X, Angle.FromRadians(-seen.Y)).ToVector128().AsVector4())],
            _ => [(channel.Sources[0], (texel, seen) => new Vector4(float.RootN(float.Max(float.Pow(seen.X, 4f) - texel.Values(channel.Sources[^1]).X, 0f), 4), 0f, 0f, 0f))],
        };
    }

    extension(MaterialProperty property) {
        internal TexelChannel Channel => s_channels[property].Channel;
        public string Title => property.Channel.Title;
        public string Exchange => property.Channel.Exchange;
        public int Lanes => property.Channel.Lanes;
        public bool IsColor => property.Channel.Color;
        public bool IsIdentity => property.Channel.Identity;
        public bool IsStated => property.Channel.Stated;

        public Scale Scale => MaterialEditor.Scaled(property.Channel.Unit, property.Channel.Code, whole: false, usual: None)
            .Within(property.Channel.Least is float.MinValue ? double.NegativeInfinity : property.Channel.Least, property.Channel.Most is float.MaxValue ? double.PositiveInfinity : property.Channel.Most);

        public Seq<MaterialProperty> Sources => property.Channel is { Derived: true } derived ? derived.Sources : [property];
        public ulong Rows => property.Sources.Fold(0ul, static (rows, source) => rows | (1ul << ((int)source / Vector128<float>.Count)));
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
        internal static Seq<TexelChannel> Stored => s_stored;
        public static Seq<MaterialProperty> Properties => s_properties;
        public static material_texel Unformed => s_unformed;
    }

    extension(material_texel texel) {
        public Vector4 Values(MaterialProperty property)
            => property.Channel is { Derived: false } stored ? Padded(At(ref texel, stored)) : MaterialLibrary.Derived(ref texel, property);

        public material_texel With(MaterialProperty property, ReadOnlySpan<float> values) {
            values.CopyTo(At(ref texel, property.Channel));
            return texel;
        }

        internal material_texel With(MaterialProperty property, Vector4 values) => texel.With(property, MemoryMarshal.CreateReadOnlySpan(in values.X, 4)[..property.Channel.Lanes]);

        public Fin<material_texel> Validated()
            => s_stored.Choose(channel => {
                ReadOnlySpan<float> values = MemoryMarshal.Cast<material_texel, float>(MemoryMarshal.CreateReadOnlySpan(in texel, 1)).Slice((int)channel.Property, channel.Lanes);
                return values.ContainsAnyExceptInRange(channel.Least, channel.Most) ? Some((channel.Title, string.Join(", ", values.ToArray()))) : None;
            }).Strict() switch {
                [] => texel,
                var outside => Fault.Of(ImagingReason.Range, outside),
            };
    }

    internal static Span<float> Floats(ref material_texel texel) => MemoryMarshal.Cast<material_texel, float>(new Span<material_texel>(ref texel));
    internal static Span<float> At(ref material_texel texel, TexelChannel channel) => Floats(ref texel).Slice((int)channel.Property, channel.Lanes);

    internal static Vector4 Padded(ReadOnlySpan<float> lanes) {
        Vector4 padded = default;
        lanes.CopyTo(MemoryMarshal.Cast<Vector4, float>(new Span<Vector4>(ref padded)));
        return padded;
    }
}
