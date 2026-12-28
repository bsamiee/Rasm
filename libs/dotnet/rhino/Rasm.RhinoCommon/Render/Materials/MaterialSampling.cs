using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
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
using SkiaSharp;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialSampling {
    private sealed record Channel(TextureType Role, MaterialProperty Input, params Seq<string> Names) {
        internal bool Floating { get; init; }
        internal uint Kept { get; init; } = uint.MaxValue;
        internal uint Reduced { get; init; }
        internal Seq<MaterialProperty> Sources { get; init; } = Input.Sources;
        internal Seq<MaterialProperty> Folded { get; init; }
        internal Option<string> Reason { get; init; }
        internal Func<material_texel, Vector4, Vector3> Read { get; init; } = static (_, sample) => new Vector3(sample.X);
    }

    [Description("How a property comes back from the slots it fills: its own, and for a weight the color beside it")]
    private sealed record Reading(MaterialProperty Property, TextureType Role, Func<(double Emission, double Relief, double Radius), Vector4, Vector4, Vector4> Value) {
        internal Option<TextureType> Beside { get; init; }

        internal bool States((double Emission, double Relief, double Radius) spans) => Property switch {
            MaterialProperty.CoatHeight => spans.Relief > 0d,
            MaterialProperty.SubsurfaceRadius => spans.Radius > 0d,
            _ => true,
        };
    }

    private static readonly Seq<Channel> s_channels = [
        new(TextureType.PBR_BaseColor, MaterialProperty.Color, "albedo", "diffuse", "basecolor", "basemap", "diff", "col", "colour") {
            Folded = [MaterialProperty.Haze, MaterialProperty.HazeWithin], Read = static (_, sample) => sample.AsVector3(),
        },
        new(TextureType.PBR_Metallic, MaterialProperty.BaseMetalness, "metallic", "metalness", "metal"),
        new(TextureType.PBR_Roughness, MaterialProperty.JoinedRoughness, "roughness", "specularroughness", "rough") {
            Folded = [MaterialProperty.Haze, MaterialProperty.HazeRoughness, MaterialProperty.HazeWithin], Reason = OneHighlight,
        },
        new(TextureType.PBR_Specular, MaterialProperty.Specular, "specular") {
            Sources = [MaterialProperty.Specular, MaterialProperty.SpecularIor], Floating = true, Kept = 0b1000u,
            Read = static (texel, sample) => new Vector3((float)(sample.W * PhysicalMaterial.SpecularFor(texel.surface.ior))),
        },
        Tint(TextureType.PBR_SpecularTint, MaterialProperty.Specular, "speculartint"),
        new(TextureType.PBR_Anisotropic, MaterialProperty.JoinedDirection, "anisotropy", "anisotropic", "specularroughnessanisotropy") {
            Folded = [MaterialProperty.Haze, MaterialProperty.HazeRoughness, MaterialProperty.HazeAnisotropy, MaterialProperty.HazeWithin], Reason = OneHighlight,
        },
        new(TextureType.PBR_Anisotropic_Rotation, MaterialProperty.JoinedDirection, "anisotropicrotation", "anisotropyrotation") {
            Folded = [MaterialProperty.Haze, MaterialProperty.HazeRoughness, MaterialProperty.HazeAnisotropy, MaterialProperty.HazeWithin], Reason = OneHighlight,
            Read = static (_, sample) => new Vector3(sample.Y / float.Tau),
        },
        Weight(TextureType.PBR_Sheen, MaterialProperty.Fuzz, "sheen", "fuzzweight"),
        Tint(TextureType.PBR_SheenTint, MaterialProperty.Fuzz, "sheentint"),
        Weight(TextureType.PBR_Clearcoat, MaterialProperty.Coat, "clearcoat", "coatweight") with { Reason = "Rhino's clear coat has no color" },
        new(TextureType.PBR_ClearcoatRoughness, MaterialProperty.CoatResolvedRoughness, "clearcoatroughness", "coatroughness"),
        Normal(TextureType.PBR_ClearcoatBump, MaterialProperty.GeometryCoatNormal, "clearcoatbump", "coatnormal", "clearcoatnormal"),
        Weight(TextureType.PBR_Subsurface, MaterialProperty.Subsurface, "subsurface", "subsurfaceweight"),
        new(TextureType.PBR_SubsurfaceScattering, MaterialProperty.Subsurface, "subsurfacecolor", "subsurfacescattering") {
            Kept = 0b0111u, Read = static (_, sample) => sample.AsVector3(),
        },
        new(TextureType.PBR_SubsurfaceScatteringRadius, MaterialProperty.SubsurfaceRadius, "subsurfaceradius", "subsurfacescatteringradius") {
            Kept = 0u, Reduced = 0b0111u,
            Read = static (_, sample) => new Vector3(Vector3.Dot(sample.AsVector3(), Gamut.StandardRgb.Luminance)),
        },
        new(TextureType.PBR_Emission, MaterialProperty.Emission, "emissive", "emission", "emissioncolor") {
            Read = static (_, sample) => sample.AsVector3() * sample.W,
        },
        new(TextureType.PBR_AmbientOcclusion, MaterialProperty.Visibility, "ao", "occlusion", "ambientocclusion"),
        new(TextureType.PBR_Alpha, MaterialProperty.GeometryOpacity, "alpha", "cutout", "opacity"),
        new(TextureType.Opacity, MaterialProperty.Transmission, "pbropacity") { Kept = 0b1000u, Reason = "Rhino colors what shines through by the base color", Read = static (_, sample) => new Vector3(1f - sample.W) },
        new(TextureType.PBR_OpacityIor, MaterialProperty.SpecularIor, "ior", "opacityior", "refractionior") { Floating = true },
        new(TextureType.PBR_OpacityRoughness, MaterialProperty.JoinedRoughness, "opacityroughness", "transmissionroughness") {
            Folded = [MaterialProperty.Haze, MaterialProperty.HazeRoughness, MaterialProperty.HazeWithin], Reason = OneHighlight,
        },
        Normal(TextureType.Bump, MaterialProperty.GeometryNormal, "bump", "normal", "normalgl", "nor", "norgl", "norm", "nrm", "nrmgl", "normalopengl"),
        new(TextureType.PBR_Displacement, MaterialProperty.CoatHeight, "displacement", "disp", "height", "heightmap"),
    ];

    private static readonly Seq<Reading> s_readings = [
        new(MaterialProperty.Base, TextureType.PBR_BaseColor, static (_, color, _) => color with { W = 1f }),
        new(MaterialProperty.Conductor, TextureType.PBR_Metallic, static (_, weight, color) => color with { W = weight.X }) { Beside = TextureType.PBR_BaseColor },
        new(MaterialProperty.SpecularRoughness, TextureType.PBR_Roughness, static (_, value, _) => value),
        new(MaterialProperty.GeometryOpacity, TextureType.PBR_Alpha, static (_, value, _) => value),
        new(MaterialProperty.Visibility, TextureType.PBR_AmbientOcclusion, static (_, value, _) => value),
        new(MaterialProperty.CoatRoughness, TextureType.PBR_ClearcoatRoughness, static (_, value, _) => value),
        new(MaterialProperty.GeometryNormal, TextureType.Bump, static (_, packed, _) => Unpacked(packed)),
        new(MaterialProperty.GeometryCoatNormal, TextureType.PBR_ClearcoatBump, static (_, packed, _) => Unpacked(packed)),
        new(MaterialProperty.Coat, TextureType.PBR_Clearcoat, static (_, weight, _) => new Vector4(Vector3.One, weight.X)),
        new(MaterialProperty.Fuzz, TextureType.PBR_Sheen, static (_, weight, _) => new Vector4(Vector3.One, weight.X)),
        new(MaterialProperty.Subsurface, TextureType.PBR_Subsurface, static (_, weight, color) => color with { W = weight.X }) { Beside = TextureType.PBR_SubsurfaceScattering },
        new(MaterialProperty.SubsurfaceRadius, TextureType.PBR_SubsurfaceScatteringRadius, static (spans, share, _) => new Vector4((float)(spans.Radius * share.X))),
        new(MaterialProperty.Transmission, TextureType.Opacity, static (_, covered, _) => new Vector4(Vector3.One, 1f - covered.X)),
        new(MaterialProperty.Emission, TextureType.PBR_Emission, static (spans, light, _) => light with { W = light.AsVector3() == Vector3.Zero ? 0f : (float)spans.Emission }),
        new(MaterialProperty.CoatHeight, TextureType.PBR_Displacement, static (spans, raised, _) => new Vector4((float)(spans.Relief * (raised.X - 0.5f)))),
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

    private static Channel Weight(TextureType role, MaterialProperty input, params Seq<string> names)
        => new(role, input, names) { Kept = 0b1000u, Read = static (_, sample) => new Vector3(sample.W) };

    private static Channel Normal(TextureType role, MaterialProperty input, params Seq<string> names)
        => new(role, input, names) { Read = static (_, sample) => Packed(sample.AsVector3()) };

    private static Channel Tint(TextureType role, MaterialProperty input, string name)
        => new(role, input, name) {
            Kept = 0u, Reduced = 0b0111u, Reason = "Rhino tints it between white and the base color alone",
            Sources = MaterialProperty.Color.Sources.Add(input),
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

    private static Vector4 Unpacked(Vector4 packed) => new(Vector3.Normalize(packed.AsVector3() * 2f - Vector3.One), 0f);

    // --- [SLOTS]

    internal static Seq<MaterialProperty> Properties { get; } = s_channels.Bind(static channel => channel.Sources).Distinct().Strict();

    internal static bool Floating(TextureType role) => s_byRole.GetValueOrDefault(role) is { Floating: true };

    internal static (uint Kept, uint Reduced) Carried(MaterialProperty property)
        => s_channels.Fold((Kept: 0u, Reduced: 0u), (held, channel) => channel switch {
            { Input: var input } when input == property => (held.Kept | channel.Kept, held.Reduced | channel.Reduced),
            _ when channel.Folded.Exists(folded => folded == property) => (held.Kept, uint.MaxValue),
            _ when channel.Sources.Exists(source => source == property) => (uint.MaxValue, held.Reduced),
            _ => held,
        });

    public static FidelityTable Losses { get; } = new("Rhino", new FidelityRule(Fidelity.Dropped), toHashMap(material_texel.Stored.Map(static channel => {
        (uint kept, uint reduced) = Carried(channel.Property);
        return (channel.Property, FidelityRule.Of(channel, kept, reduced, new FidelityRule(Fidelity.Approximated) {
            Reason = s_channels.Filter(slot => slot.Input == channel.Property || slot.Folded.Exists(folded => folded == channel.Property)).Choose(static slot => slot.Reason).Head,
        }));
    })));

    public static Option<TextureType> Suggest(FilePath file)
        => TextureFile.Suffixes(file.To()).Choose(static term => Conversions.Present(s_names.TryGetValue(term, out TextureType role), role)).Head;

    private static Seq<TextureType> Supplied(MaterialMaps maps)
        => s_channels.Filter(channel => maps.States(channel.Input)
            && (channel.Role is not TextureType.PBR_OpacityRoughness || maps.States(MaterialProperty.Transmission))).Map(static channel => channel.Role).Strict();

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
                true => new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.LinearSrgb),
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
        => maps.Evaluate(new PixelContent.Values(), MaterialProperty.Slope, [MaterialProperty.Slope, MaterialProperty.CoatSlope],
            static (texel, _) => new Vector4(Packed(new Vector3(texel.coat_slope.X - texel.slope.X, texel.slope.Y - texel.coat_slope.Y, 1f)), 1f), compact: true);

    // --- [ENCODING]

    private static Fin<ColorEncoding> Power(float gamma) => Transfer.Gamma.Of(gamma).Map(static curve => new ColorEncoding(Gamut.StandardRgb, curve));

    public static Fin<PixelFrame> Encoded(PixelFrame light, float gamma)
        => light.Content.Encoding.Match<Fin<PixelFrame>>(
            Some: _ => Power(gamma).Bind(light.Straight.Converted).Map(static coded => coded.As(new PixelContent.Values())),
            None: () => light);

    internal static Fin<PixelFrame> Recoded(PixelFrame stored, float from, float to)
        => Power(from).Bind(held => Encoded(stored.As(new PixelContent.Colors(AlphaConvention.Straight, held)), to));

    // --- [RESTORING]

    [Description("The properties behind slots of a material, colors in linear light. A slot without a picture has its level everywhere. Those asked for alone are read, or all where none is named")]
    internal static IO<MaterialMaps> Restored(
        Seq<MaterialSlot> slots, Func<MaterialSlot, IO<Option<PixelFrame>>> picture, (double Emission, double Relief, double Radius) spans, Seq<MaterialProperty> properties) {
        Seq<MaterialProperty> wanted = properties.Bind(static property => property.Sources).Distinct().Strict();
        Seq<(Reading Reading, MaterialSlot Slot, Option<MaterialSlot> Beside)> rows = s_readings
            .Filter(reading => reading.States(spans) && (wanted.IsEmpty || reading.Property.Sources.Exists(source => wanted.Exists(asked => asked == source))))
            .Choose(reading => Of(reading.Role).Map(slot => (reading, slot, reading.Beside.Bind(Of)))).Strict();
        return from shared in toSeq(rows.Choose(static row => row.Beside).DistinctBy(static slot => slot.Role)).Strict().MapM(slot => picture(slot).Map(frame => (slot.Role, Frame: frame)))
               from read in rows.MapM(row => from own in Picture(shared, row.Slot)
                                             from beside in row.Beside.Traverse(slot => Picture(shared, slot)).As()
                                             from plane in MaterialBake.InBackground(IO.lift(() => Plane(row, own, beside.Bind(identity))))
                                             select plane)
               from texel in IO.lift(PixelExtent.Validated(1, 1))
               let shape = read.Choose(static row => row.Varying).Head.Map(static plane => (plane.Extent, plane.Window)).IfNone((texel, new Rectangle(0, 0, 1, 1)))
               from maps in MaterialBake.InBackground(IO.lift(() => MaterialMaps.Of(MaterialValues.Empty,
                   read.Map(row => row.Varying.IfNone(() => PropertyPlane.Of(row.Property, shape.Extent, shape.Window, _ => row.Level))).Strict())))
               select maps;

        Option<MaterialSlot> Of(TextureType role) => slots.Find(slot => slot.Role == role);

        IO<Option<PixelFrame>> Picture(Seq<(TextureType Role, Option<PixelFrame> Frame)> held, MaterialSlot slot)
            => held.Find(row => row.Role == slot.Role).Match(Some: static row => IO.pure(row.Frame), None: () => picture(slot));

        Fin<(MaterialProperty Property, Vector4 Level, Option<PropertyPlane> Varying)> Plane((Reading Reading, MaterialSlot Slot, Option<MaterialSlot> Beside) row, Option<PixelFrame> own, Option<PixelFrame> beside) {
            (Vector4 level, Vector4 other) = (Level(row.Slot), row.Beside.Map(Level).IfNone(Vector4.One));
            (Func<int, Vector4> read, Func<int, Vector4> next) = (Texels(own, level), Texels(beside, other));
            return (own || beside).Traverse(shape => Fault.Unless(Seq(own, beside).Somes().ForAll(frame => (frame.Extent, frame.Window) == (shape.Extent, shape.Window)), RhinoReason.Mismatched, row.Reading.Property)
                    .Map(_ => PropertyPlane.Of(row.Reading.Property, shape.Extent, shape.Window, index => row.Reading.Value(spans, read(index), next(index))))).As()
                .Map(plane => (row.Reading.Property, row.Reading.Value(spans, level, other), plane));
        }

        static Vector4 Level(MaterialSlot slot) => slot.Level is [var red, var green, var blue, ..] ? new Vector4(red, green, blue, 1f) : Vector4.One;

        static Func<int, Vector4> Texels(Option<PixelFrame> frame, Vector4 level) => frame.Match<Func<int, Vector4>>(Some: static held => index => held[index], None: () => _ => level);
    }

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

    // --- [PICTURES]

    [Description("A picture as a screen shows it. What is brighter than white keeps its value")]
    public static Fin<SKImage> Shown(PixelFrame picture)
        => picture.Straight.Converted(ColorEncoding.Srgb).Bind(static shown => {
            SKImageInfo info = new(shown.Size.Width, shown.Size.Height, SKColorType.RgbaF32, SKAlphaType.Unpremul, SKColorSpace.CreateSrgb());
            return Optional(SKImage.FromPixelCopy(info, MemoryMarshal.AsBytes(shown.Block), info.RowBytes)).ToFin(Fault.Of(RhinoReason.Unreadable, shown.Size));
        });
}
