using System.Collections.Generic;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialSampling {
    private sealed record Channel(TextureType Role, material_property Input, params Seq<string> Names) {
        internal bool Floating { get; init; }
        internal uint Kept { get; init; } = uint.MaxValue;
        internal uint Reduced { get; init; }
        internal Seq<material_property> Sources { get; init; } = Input.Sources;
        internal Seq<material_property> Folded { get; init; }
        internal material_property Stated { get; init; } = Input.Sources[0];
        internal Option<string> Reason { get; init; }
        internal Func<material_texel, Vector4, Vector3> Read { get; init; } = static (_, sample) => new Vector3(sample.X);
    }

    private static readonly Seq<Channel> s_channels = [
        new(TextureType.PBR_BaseColor, material_property.color, "albedo", "diffuse", "basecolor", "basemap", "diff", "col", "colour") {
            Folded = [material_property.haze, material_property.haze_within], Read = static (_, sample) => sample.AsVector3(),
        },
        new(TextureType.PBR_Metallic, material_property.base_metalness, "metallic", "metalness", "metal"),
        new(TextureType.PBR_Roughness, material_property.joined_roughness, "roughness", "specularroughness", "rough") {
            Folded = [material_property.haze, material_property.haze_roughness, material_property.haze_within], Reason = OneHighlight,
        },
        new(TextureType.PBR_Specular, material_property.specular, "specular") {
            Sources = [material_property.specular, material_property.specular_ior], Floating = true, Kept = 0b1000u,
            Read = static (texel, sample) => new Vector3((float)(sample.W * PhysicalMaterial.SpecularFor(texel.surface.ior))),
        },
        Tint(TextureType.PBR_SpecularTint, material_property.specular, "speculartint"),
        new(TextureType.PBR_Anisotropic, material_property.joined_direction, "anisotropy", "anisotropic", "specularroughnessanisotropy") {
            Stated = material_property.anisotropy, Folded = [material_property.haze, material_property.haze_roughness, material_property.haze_anisotropy, material_property.haze_within], Reason = OneHighlight,
        },
        new(TextureType.PBR_Anisotropic_Rotation, material_property.joined_direction, "anisotropicrotation", "anisotropyrotation") {
            Stated = material_property.anisotropy, Folded = [material_property.haze, material_property.haze_roughness, material_property.haze_anisotropy, material_property.haze_within], Reason = OneHighlight,
            Read = static (_, sample) => new Vector3(sample.Y / float.Tau),
        },
        Weight(TextureType.PBR_Sheen, material_property.fuzz, "sheen", "fuzzweight"),
        Tint(TextureType.PBR_SheenTint, material_property.fuzz, "sheentint"),
        Weight(TextureType.PBR_Clearcoat, material_property.coat, "clearcoat", "coatweight") with { Reason = "Rhino's clear coat has no color" },
        new(TextureType.PBR_ClearcoatRoughness, material_property.coat_resolved_roughness, "clearcoatroughness", "coatroughness"),
        Normal(TextureType.PBR_ClearcoatBump, material_property.geometry_coat_normal, "clearcoatbump", "coatnormal", "clearcoatnormal"),
        Weight(TextureType.PBR_Subsurface, material_property.subsurface, "subsurface", "subsurfaceweight"),
        new(TextureType.PBR_SubsurfaceScattering, material_property.subsurface, "subsurfacecolor", "subsurfacescattering") {
            Kept = 0b0111u, Read = static (_, sample) => sample.AsVector3(),
        },
        new(TextureType.PBR_SubsurfaceScatteringRadius, material_property.subsurface_radius, "subsurfaceradius", "subsurfacescatteringradius") {
            Kept = 0u, Reduced = 0b0111u,
            Read = static (_, sample) => new Vector3(Vector3.Dot(sample.AsVector3(), Gamut.StandardRgb.Luminance)),
        },
        new(TextureType.PBR_Emission, material_property.emission, "emissive", "emission", "emissioncolor") {
            Read = static (_, sample) => sample.AsVector3() * sample.W,
        },
        new(TextureType.PBR_AmbientOcclusion, material_property.visibility, "ao", "occlusion", "ambientocclusion"),
        new(TextureType.PBR_Alpha, material_property.geometry_opacity, "alpha", "cutout", "opacity"),
        new(TextureType.Opacity, material_property.transmission, "pbropacity") { Kept = 0b1000u, Reason = "Rhino colors what shines through by the base color", Read = static (_, sample) => new Vector3(1f - sample.W) },
        new(TextureType.PBR_OpacityIor, material_property.specular_ior, "ior", "opacityior", "refractionior") { Floating = true },
        new(TextureType.PBR_OpacityRoughness, material_property.joined_roughness, "opacityroughness", "transmissionroughness") {
            Folded = [material_property.haze, material_property.haze_roughness, material_property.haze_within], Reason = OneHighlight,
        },
        Normal(TextureType.Bump, material_property.geometry_normal, "bump", "normal", "normalgl", "nor", "norgl", "norm", "nrm", "nrmgl", "normalopengl"),
        new(TextureType.PBR_Displacement, material_property.coat_height, "displacement", "disp", "height", "heightmap"),
    ];

    private const string OneHighlight = "Rhino has one highlight, so the haze is taken into it";

    private static readonly FrozenDictionary<TextureType, Channel> s_byRole = s_channels.ToFrozenDictionary(static slot => slot.Role);

    private static readonly FrozenDictionary<string, TextureType> s_names = s_channels.Bind(static slot => slot.Names.Map(name => (Name: name, slot.Role)))
        .Concat(s_channels.Filter(static slot => MaterialTexture.Colored(slot.Role) == slot.Input.Channel.Color)
            .Map(static slot => (Name: string.Concat(slot.Input.Channel.Exchange.Where(char.IsAsciiLetterOrDigit)), slot.Role))
            .Where(static item => item.Name.Length > 0)
            .GroupBy(static item => item.Name, StringComparer.OrdinalIgnoreCase)
            .Where(static group => group.Take(2).Count() is 1).Select(static group => group.First()))
        .DistinctBy(static item => item.Name, StringComparer.OrdinalIgnoreCase)
        .ToFrozenDictionary(static item => item.Name, static item => item.Role, StringComparer.OrdinalIgnoreCase);

    private static Channel Weight(TextureType role, material_property input, params Seq<string> names)
        => new(role, input, names) { Kept = 0b1000u, Read = static (_, sample) => new Vector3(sample.W) };

    private static Channel Normal(TextureType role, material_property input, params Seq<string> names)
        => new(role, input, names) { Read = static (_, sample) => Packed(sample.AsVector3()) };

    private static Channel Tint(TextureType role, material_property input, string name)
        => new(role, input, name) {
            Kept = 0u, Reduced = 0b0111u, Reason = "Rhino tints it between white and the base color alone",
            Sources = material_property.color.Sources.Add(input),
            Read = static (texel, sample) => {
                Vector3 direction = texel.surface.WeightedBase - Vector3.One;
                return direction.LengthSquared() switch {
                    0f => Vector3.Zero,
                    var length => new Vector3(float.Clamp(Vector3.Dot(sample.AsVector3() - Vector3.One, direction) / length, 0f, 1f)),
                };
            },
        };

    private static Vector3 Packed(Vector3 normal)
        => (normal switch { { X: 0f, Y: 0f, Z: 0f } => Vector3.UnitZ, var stated => Vector3.Normalize(stated) } + Vector3.One) * 0.5f;

    // --- [SLOTS]

    internal static Seq<material_property> Properties { get; } = s_channels.Bind(static channel => channel.Sources).Distinct().Strict();

    internal static bool Floating(TextureType role) => s_byRole.GetValueOrDefault(role) is { Floating: true };

    internal static (uint Kept, uint Reduced) Carried(material_property property)
        => s_channels.Fold((Kept: 0u, Reduced: 0u), (held, channel) => channel switch {
            { Input: var input } when input == property => (held.Kept | channel.Kept, held.Reduced | channel.Reduced),
            _ when channel.Folded.Exists(folded => folded == property) => (held.Kept, uint.MaxValue),
            _ when channel.Sources.Exists(source => source == property) => (uint.MaxValue, held.Reduced),
            _ => held,
        });

    public static FidelityTable Losses { get; } = new("Rhino", new FidelityRule(Fidelity.Dropped), toHashMap(material_texel.Stored.Map(static channel => (channel.Property, Rules(channel)))));

    private static Seq<FidelityRule> Rules(MaterialChannel channel) {
        uint whole = (1u << channel.Lanes) - 1u;
        (uint kept, uint reduced) = Carried(channel.Property);
        Option<string> reason = s_channels.Filter(slot => slot.Input == channel.Property || slot.Folded.Exists(folded => folded == channel.Property)).Choose(static slot => slot.Reason).Head;
        return (kept & whole, reduced & whole) switch {
            var (held, _) when held == whole => [new FidelityRule(Fidelity.Kept)],
            (0b1000u, _) => [new FidelityRule(Fidelity.Approximated) { When = FidelityCondition.Tinted, Reason = reason }, new FidelityRule(Fidelity.Kept)],
            (0u, 0u) => [],
            _ => [new FidelityRule(Fidelity.Approximated) { Reason = reason }],
        };
    }

    public static Option<TextureType> Suggest(FilePath file)
        => TextureFile.Suffixes(file.To()).Choose(static term => Conversions.Present(s_names.TryGetValue(term, out TextureType role), role)).Head;

    private static Seq<TextureType> Supplied(MaterialMaps maps)
        => s_channels.Filter(channel => (maps.States(channel.Input) || maps.States(channel.Stated))
            && (channel.Role is not TextureType.PBR_OpacityRoughness || maps.States(material_property.transmission))).Map(static channel => channel.Role).Strict();

    extension(PhysicalMaterial material) {
        public PhysicalMaterial WithTextures(MaterialMaps maps, PhysicalMaterial imported) => material.WithSlots(Supplied(maps), imported);
    }

    extension(TextureProjection) {
        public static TextureProjection From(MaterialMaps maps) {
            TextureWrapType wrap = maps.Placement.Edges == (WrapMode.Periodic, WrapMode.Periodic) ? TextureWrapType.Repeating : TextureWrapType.Clamped;
            return maps.Placement switch {
                MapPlacement.Unwrapped map => new TextureProjection.Mapped(map.UvMap.Bind(static name => parseInt(name)).Filter(static channel => channel > 0).IfNone(1), wrap),
                MapPlacement.Tile or MapPlacement.Constant => maps.Pitch.Match<TextureProjection>(
                    Some: pitch => new TextureProjection.Boxed(pitch * maps.Window.Width, pitch * maps.Window.Height) { Wrap = wrap },
                    None: () => new TextureProjection.Mapped(1, wrap)),
            };
        }
    }

    // --- [SAMPLES]

    public static Fin<PixelFrame> Evaluated(
        MaterialMaps maps, TextureType role, UnitsNet.Length heightSpan = default, float turns = 0f, UnitsNet.Luminance whiteLuminance = default,
        UnitsNet.Length scatteringRadius = default, bool compact = false) {
        float span = (float)heightSpan.Meters;
        float white = (float)whiteLuminance.CandelasPerSquareMeter;
        float radius = (float)scatteringRadius.Meters;
        return s_byRole.GetValueOrDefault(role) switch {
            null => Fault.Of(RhinoReason.Unsupported, role),
            { Role: TextureType.PBR_Displacement } when compact && span is 0f => PixelFrame.Row([new Vector4(new Vector3(0.5f), 1f)], new PixelContent.Values()),
            { Role: TextureType.PBR_Displacement } when span is not (> 0f and < float.PositiveInfinity) => Fault.Of(RhinoReason.OutOfRange, heightSpan),
            { Role: TextureType.PBR_Emission } when white is not (> 0f and < float.PositiveInfinity) => Fault.Of(RhinoReason.OutOfRange, whiteLuminance),
            { Role: TextureType.PBR_SubsurfaceScatteringRadius } when !compact && radius is not (> 0f and < float.PositiveInfinity) => Fault.Of(RhinoReason.OutOfRange, scatteringRadius),
            var channel => Sample(channel),
        };

        Fin<PixelFrame> Sample(Channel channel) {
            PixelContent content = MaterialTexture.Colored(role) switch {
                true => new PixelContent.Colors(AlphaConvention.Straight, ColorMetadata.LinearSrgb.Encoding),
                false => new PixelContent.Values(),
            };
            return maps.Evaluate(content, channel.Input, channel.Sources, Read, compact);

            Vector4 Read(material_texel texel, Vector4 signal) {
                Vector3 value = channel.Read(texel, signal);
                return new Vector4(role switch {
                    TextureType.PBR_Anisotropic_Rotation => new Vector3(turns + value.X - float.Floor(turns + value.X)),
                    TextureType.PBR_Displacement => Vector3.Clamp(new Vector3(0.5f) + value / span, Vector3.Zero, Vector3.One),
                    TextureType.PBR_Emission => value / white,
                    TextureType.PBR_SubsurfaceScatteringRadius when radius > 0f => value / radius,
                    TextureType.PBR_SubsurfaceScatteringRadius => Vector3.Zero,
                    _ => value,
                }, 1f);
            }
        }
    }

    internal static Fin<PixelFrame> OverDisplacement(MaterialMaps maps)
        => maps.Evaluate(new PixelContent.Values(), material_property.slope, [material_property.slope, material_property.coat_slope],
            static (texel, _) => new Vector4(Packed(new Vector3(texel.coat_slope.X - texel.slope.X, texel.slope.Y - texel.coat_slope.Y, 1f)), 1f), compact: true);

    // --- [ENCODING]

    private static Fin<ColorEncoding> Power(float gamma) => Transfer.Gamma.Of(gamma).Map(static curve => new ColorEncoding(Gamut.StandardRgb, curve));

    public static Fin<PixelFrame> Encoded(PixelFrame light, float gamma)
        => light.Content.Encoding.Match<Fin<PixelFrame>>(
            Some: _ => Power(gamma).Bind(light.Straight.Converted).Map(static coded => coded.As(new PixelContent.Values())),
            None: () => light);

    internal static Fin<PixelFrame> Recoded(PixelFrame stored, float from, float to)
        => Power(from).Bind(held => Encoded(stored.As(new PixelContent.Colors(AlphaConvention.Straight, held)), to));

    // --- [PUBLISHING]

    internal static MaterialTexture Sampled(TextureType role, FilePath file, TextureProjection projection, UnitsNet.Length heightSpan, UnitsNet.Length scatteringRadius)
        => MaterialTexture.Image(role, file) with {
            IsNormalMap = role is TextureType.Bump or TextureType.PBR_ClearcoatBump,
            Linear = Some(!MaterialTexture.Colored(role)),
            Projection = Some(projection),
            Amount = Some<Either<double, UnitsNet.Length>>(role switch {
                TextureType.PBR_Displacement => heightSpan,
                TextureType.PBR_SubsurfaceScatteringRadius => scatteringRadius,
                _ => 1d,
            }),
        };

    public static IO<Seq<MaterialTexture>> Publish(
        MaterialMaps maps, Seq<TextureType> roles, float gamma, Func<TextureType, PixelFrame, IO<FilePath>> publish,
        TextureProjection projection, UnitsNet.Length heightSpan = default, float tangentTurns = 0f,
        UnitsNet.Luminance whiteLuminance = default, UnitsNet.Length scatteringRadius = default)
        => roles.Distinct().MapM(role =>
            from pixels in IO.lift(() => Evaluated(maps, role, heightSpan, tangentTurns, whiteLuminance, scatteringRadius).Bind(light => Encoded(light, gamma)))
            from file in publish(role, pixels)
            select Sampled(role, file, projection, heightSpan, scatteringRadius));
}
