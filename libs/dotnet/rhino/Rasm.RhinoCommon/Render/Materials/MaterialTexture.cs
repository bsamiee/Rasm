using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Exchange;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ChildSlotNames;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialTexture(TextureType Role, ContentSource Source) {
    private const string LinearField = "treat-as-linear";
    private const string AlphaField = "use-alpha-channel";

    private sealed record Channel(TextureType Role, material_property Input, params Seq<string> Names) {
        internal bool Color { get; init; }
        internal bool Floating { get; init; }
        internal uint Kept { get; init; } = uint.MaxValue;
        internal uint Reduced { get; init; }
        internal Seq<material_property> Sources { get; init; } = Input.Sources;
        internal Func<material_texel, Vector4, Vector3> Read { get; init; } = static (_, sample) => new Vector3(sample.X);
    }

    private static readonly Seq<Channel> s_channels = [
        new(TextureType.PBR_BaseColor, material_property.color, "albedo", "diffuse", "basecolor", "basemap", "diff", "col", "colour") {
            Color = true, Read = static (_, sample) => sample.AsVector3(),
        },
        new(TextureType.PBR_Metallic, material_property.metalness, "metallic", "metalness", "metal"),
        new(TextureType.PBR_Roughness, material_property.resolved_roughness, "roughness", "specularroughness", "rough"),
        new(TextureType.PBR_Specular, material_property.specular, "specular") {
            Sources = [material_property.specular, material_property.ior], Floating = true, Kept = 0b1000u,
            Read = static (texel, sample) => new Vector3((float)(sample.W * PhysicalMaterial.SpecularFor(texel.surface.ior))),
        },
        Tint(TextureType.PBR_SpecularTint, material_property.specular, "speculartint"),
        new(TextureType.PBR_Anisotropic, material_property.direction, "anisotropy", "anisotropic", "specularroughnessanisotropy"),
        new(TextureType.PBR_Anisotropic_Rotation, material_property.direction, "anisotropicrotation", "anisotropyrotation") {
            Read = static (_, sample) => new Vector3(sample.Y / float.Tau),
        },
        Weight(TextureType.PBR_Sheen, material_property.fuzz, "sheen", "fuzzweight"),
        Tint(TextureType.PBR_SheenTint, material_property.fuzz, "sheentint"),
        Weight(TextureType.PBR_Clearcoat, material_property.coat, "clearcoat", "coatweight"),
        new(TextureType.PBR_ClearcoatRoughness, material_property.coat_resolved_roughness, "clearcoatroughness", "coatroughness"),
        Normal(TextureType.PBR_ClearcoatBump, material_property.coat_normal, "clearcoatbump", "coatnormal", "clearcoatnormal"),
        Weight(TextureType.PBR_Subsurface, material_property.subsurface, "subsurface", "subsurfaceweight"),
        new(TextureType.PBR_SubsurfaceScattering, material_property.subsurface, "subsurfacecolor", "subsurfacescattering") {
            Color = true, Kept = 0b0111u, Read = static (_, sample) => sample.AsVector3(),
        },
        new(TextureType.PBR_SubsurfaceScatteringRadius, material_property.subsurface_radius, "subsurfaceradius", "subsurfacescatteringradius") {
            Kept = 0u, Reduced = 0b0111u,
            Read = static (_, sample) => new Vector3(Vector3.Dot(sample.AsVector3(), Gamut.StandardRgb.Luminance)),
        },
        new(TextureType.PBR_Emission, material_property.emission, "emissive", "emission", "emissioncolor") {
            Color = true, Read = static (_, sample) => sample.AsVector3() * sample.W,
        },
        new(TextureType.PBR_AmbientOcclusion, material_property.visibility, "ao", "occlusion", "ambientocclusion"),
        new(TextureType.PBR_Alpha, material_property.opacity, "alpha", "cutout", "opacity"),
        new(TextureType.Opacity, material_property.transmission, "pbropacity") { Kept = 0b1000u, Read = static (_, sample) => new Vector3(1f - sample.W) },
        new(TextureType.PBR_OpacityIor, material_property.ior, "ior", "opacityior", "refractionior") { Floating = true },
        new(TextureType.PBR_OpacityRoughness, material_property.resolved_roughness, "opacityroughness", "transmissionroughness"),
        Normal(TextureType.Bump, material_property.normal, "bump", "normal", "normalgl", "nor", "norgl", "norm", "nrm", "nrmgl", "normalopengl"),
        new(TextureType.PBR_Displacement, material_property.coat_height, "displacement", "disp", "height", "heightmap"),
    ];

    private static readonly FrozenDictionary<TextureType, Channel> s_byRole = s_channels.ToFrozenDictionary(static slot => slot.Role);
    private static readonly FrozenDictionary<string, TextureType> s_names = s_channels.Bind(static slot => slot.Names.Map(name => (Name: name, slot.Role)))
        .Concat(s_channels.Filter(static slot => slot.Color == slot.Input.Channel.Color)
            .Map(static slot => (Name: string.Concat(slot.Input.Channel.Exchange.Where(char.IsAsciiLetterOrDigit)), slot.Role))
            .Where(static item => item.Name.Length > 0)
            .GroupBy(static item => item.Name, StringComparer.OrdinalIgnoreCase)
            .Where(static group => group.Take(2).Count() is 1).Select(static group => group.First()))
        .DistinctBy(static item => item.Name, StringComparer.OrdinalIgnoreCase)
        .ToFrozenDictionary(static item => item.Name, static item => item.Role, StringComparer.OrdinalIgnoreCase);

    public static Seq<TextureType> Roles { get; } = s_channels.Map(static channel => channel.Role).Strict();
    internal static Seq<material_property> Properties { get; } = s_channels.Bind(static channel => channel.Sources).Distinct().Strict();

    internal static (uint Kept, uint Reduced) Carried(material_property property)
        => s_channels.Fold((Kept: 0u, Reduced: 0u), (held, channel) => (channel.Input == property, channel.Sources.Exists(source => source == property)) switch {
            (true, _) => (held.Kept | channel.Kept, held.Reduced | channel.Reduced),
            (false, true) => (uint.MaxValue, held.Reduced),
            (false, false) => held,
        });

    internal static Seq<TextureType> Supplied(MaterialMaps maps) {
        FrozenSet<material_property> inputs = maps.Constants.Map(static channel => channel.Property)
            .Concat(maps.Planes.Select(static plane => plane.Channel.Property)).ToFrozenSet();
        return s_channels.Filter(channel => channel.Role is not TextureType.PBR_OpacityRoughness || inputs.Contains(material_property.transmission))
            .Filter(channel => inputs.Contains(channel.Input) || channel.Input switch {
                material_property.color => inputs.Contains(material_property.@base),
                material_property.metalness => inputs.Contains(material_property.conductor),
                material_property.resolved_roughness => inputs.Contains(material_property.roughness),
                material_property.coat_resolved_roughness => inputs.Contains(material_property.coat_roughness),
                _ => channel.Input.Channel.Derived && channel.Input.Sources.Exists(inputs.Contains),
            }).Map(static channel => channel.Role).Strict();
    }

    public Option<Either<double, UnitsNet.Length>> Amount { get; init; }
    public bool Enabled { get; init; } = true;
    public Seq<Step<RenderContent>> Edits { get; init; }
    public Option<TextureProjection> Projection { get; init; }
    public Option<bool> Linear { get; init; }
    public Option<bool> UseAlpha { get; init; }
    public bool IsNormalMap { get; private init; }
    public Option<FilePath> File {
        get => Optional(Source as ContentSource.Image).Map(static image => image.File) || field.Filter(_ => Source is ContentSource.Xml);
        private init;
    }

    // --- [IMAGES]

    public static IO<Seq<MaterialTexture>> Images(RhinoDoc doc, Seq<(TextureType Role, FilePath File)> files)
        => Scopes.Acquired(Create(doc, new ContentSource.Type(ContentUuids.PhysicallyBasedMaterialType),
            files.Map(static row => Image(row.Role, row.File)))).Bind(material => Read(material, toHashMap(files))).Bracket().OnMainThread;

    public static Option<TextureType> Suggest(FilePath file)
        => TextureFile.Suffixes(file.To()).Choose(static term => Conversions.Present(s_names.TryGetValue(term, out TextureType role), role)).Head;

    public static MaterialTexture Image(TextureType role, FilePath file) => new(role, new ContentSource.Image(file)) {
        Linear = Some(!Colored(role) || file.To().EndsWith(Imaging.Files.ImageFile.Exr.Suffix, StringComparison.OrdinalIgnoreCase)),
        UseAlpha = Some(role is TextureType.PBR_BaseColor),
    };

    public MaterialTexture WithImage(FilePath file) => File switch {
        var held when held == Some(file) => this,
        { IsSome: true } when Source is ContentSource.Xml => this with { File = Some(file), IsNormalMap = false },
        { IsSome: true } => this with { Source = new ContentSource.Image(file), IsNormalMap = false },
        { IsSome: false } => Image(Role, file) with { Projection = Projection, Amount = Amount, Enabled = Enabled, Edits = Edits },
    };

    internal static MaterialTexture Sampled(TextureType role, FilePath file, TextureProjection projection, UnitsNet.Length heightSpan, UnitsNet.Length scatteringRadius)
        => Image(role, file) with {
            IsNormalMap = role is TextureType.Bump or TextureType.PBR_ClearcoatBump,
            Projection = Some(projection),
            Amount = Some<Either<double, UnitsNet.Length>>(role switch {
                TextureType.PBR_Displacement => heightSpan,
                TextureType.PBR_SubsurfaceScatteringRadius => scatteringRadius,
                _ => 1d,
            }),
        };

    public static IO<RenderMaterial> Create(RhinoDoc doc, ContentSource source, Seq<MaterialTexture> textures, Option<string> name = default)
        => Scopes.Transfer(Contents.Create(doc, source, name), content =>
            from material in IO.lift(() => Conversions.Cast<RenderMaterial>(content, source))
            from edited in Contents.Edit(material, textures.Map(static texture => texture.Applied))
            select material).OnMainThread;

    // --- [SLOTS]

    internal static IO<Seq<MaterialTexture>> Read(RenderMaterial material, HashMap<TextureType, FilePath> images = default)
        => IO.lift(() => Roles.Choose(role => {
            string slot = PhysicallyBased.FromTextureType(role);
            return Optional(material.FindChild(slot) as RenderTexture).Map(texture => {
                double amount = material.ChildSlotAmount(slot) / 100d;
                ContentSource source = images.Find(role).Map<ContentSource>(static file => new ContentSource.Image(file)).IfNone(() => new ContentSource.Xml(texture.Xml));
                return new MaterialTexture(role, source) {
                    Amount = Some<Either<double, UnitsNet.Length>>(role switch {
                        TextureType.PBR_Displacement or TextureType.PBR_SubsurfaceScatteringRadius => Quantities.From(amount, material.ModelUnits),
                        _ => amount,
                    }),
                    Enabled = material.ChildSlotOn(slot),
                    File = Conversions.Present(texture.Filename).Bind(static path => FilePath.From(path).ToOption()),
                    Projection = Some(TextureProjection.Read(texture)),
                    IsNormalMap = role is TextureType.Bump or TextureType.PBR_ClearcoatBump && texture.IsNormalMap(),
                    Linear = Conversions.Present(texture.Fields.TryGetValue(LinearField, out bool linear), linear),
                    UseAlpha = Conversions.Present(texture.Fields.TryGetValue(AlphaField, out bool alpha), alpha),
                };
            });
        }).Strict());

    public Step<RenderContent> Applied => Edited(None);

    internal Step<RenderContent> Edited(Option<MaterialTexture> previous)
        => Step.Then<RenderContent>(target =>
            from material in IO.lift(() => Conversions.Cast<RenderMaterial>(target, Role))
            from slot in IO.lift(() => Conversions.Present(material.TypeId switch {
                var id when id == ContentUuids.PhysicallyBasedMaterialType => PhysicallyBased.FromTextureType(Role),
                _ => material.TextureChildSlotName(RenderMaterial.SlotFromTextureType(Role)),
            }).ToFin(Fault.Of(RhinoReason.Unsupported, (material.TypeId, Role))))
            let context = Contents.Context(material)
            let current = Optional(material.FindChild(slot) as RenderTexture).Filter(texture =>
                (Source is ContentSource.Image && (texture.TypeId == ContentUuids.BitmapTextureType || texture.TypeId == ContentUuids.SimpleBitmapTextureType))
                || (Source is ContentSource.Xml xml && (previous.Exists(held => held.Source == Source) || string.Equals(texture.Xml, xml.Text, StringComparison.Ordinal))))
            let held = previous.Filter(_ => current.IsSome)
            let edits = Settings(held)
            from applied in current.Match(
                Some: child => edits.IsEmpty ? IO.pure(target) : Contents.Changed(child, context, edits),
                None: () => Contents.Child(Source, slot, edits).Run(target))
            from amount in Amount.Filter(value => !held.Exists(texture => texture.Amount == Some(value))).Traverse(value => IO.lift(() =>
                material.SetChildSlotAmount(slot, 100d * value.IfRight(length => Quantities.As(length, material.ModelUnits)), context))).As()
            from enabled in unless(held.Exists(texture => texture.Enabled == Enabled), IO.lift(() =>
                material.SetChildSlotOn(slot, Enabled, context))).As()
            select target);

    internal Seq<Step<RenderContent>> Settings(Option<MaterialTexture> previous = default) {
        return [
            .. Changed(static map => map.File).Map(static file =>
                Step.Set<RenderContent, string>(static image => image.Filename, static (image, path) => image.Filename = path, file.To())),
            .. Changed(static map => map.Linear).Map(static value => Step.Of<RenderContent>(image => image.SetParameter(LinearField, value))),
            .. Changed(static map => map.UseAlpha).Map(static value => Step.Of<RenderContent>(image => image.SetParameter(AlphaField, value))),
            .. Changed(static map => map.Projection).Map(static projection => projection.Applied),
            .. Edits,
        ];

        Seq<T> Changed<T>(Func<MaterialTexture, Option<T>> read) => read(this).Filter(value => previous.Bind(read) != Some(value)).ToSeq();
    }

    // --- [PROJECTION]

    public static IO<Seq<MaterialTexture>> Publish(
        MaterialMaps maps, Seq<TextureType> roles, Func<TextureType, PixelFrame, IO<FilePath>> publish,
        TextureProjection projection, UnitsNet.Length heightSpan = default, float tangentTurns = 0f,
        UnitsNet.Luminance whiteLuminance = default, UnitsNet.Length scatteringRadius = default)
        => roles.Distinct().MapM(role =>
            from sampled in IO.lift(() => Evaluated(maps, role, heightSpan, tangentTurns, whiteLuminance, scatteringRadius))
            let pixels = Displayed(sampled)
            from file in publish(role, pixels)
            select Sampled(role, file, projection, heightSpan, scatteringRadius) with { Linear = Some(!Colored(role)) });

    private static Channel Weight(TextureType role, material_property input, params Seq<string> names)
        => new(role, input, names) { Kept = 0b1000u, Read = static (_, sample) => new Vector3(sample.W) };

    private static Channel Normal(TextureType role, material_property input, params Seq<string> names)
        => new(role, input, names) {
            Read = static (_, sample) =>
            (sample.AsVector3() switch { { X: 0f, Y: 0f, Z: 0f } => Vector3.UnitZ, var normal => Vector3.Normalize(normal) } + Vector3.One) * 0.5f
        };

    private static Channel Tint(TextureType role, material_property input, string name)
        => new(role, input, name) {
            Kept = 0u, Reduced = 0b0111u,
            Sources = material_property.color.Sources.Add(input),
            Read = static (texel, sample) => {
                Vector3 direction = texel.surface.WeightedBase - Vector3.One;
                return direction.LengthSquared() switch {
                    0f => Vector3.Zero,
                    var length => new Vector3(float.Clamp(Vector3.Dot(sample.AsVector3() - Vector3.One, direction) / length, 0f, 1f)),
                };
            },
        };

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
            PixelContent content = channel.Color switch {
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

    public static PixelFrame Displayed(PixelFrame frame)
        => frame.Content.Encoding.Map(encoding => {
            PixelContent.Colors display = new(AlphaConvention.Straight, ColorEncoding.Srgb);
            return frame.Content is PixelContent.Colors colors && colors.Alpha == AlphaConvention.Straight
                ? frame.Map(display, encoding.Transform(ColorEncoding.Srgb))
                : new PixelFrame(frame.Origin, frame.Size, frame.Extent, display, block => {
                    using MemoryOwner<Vector4> pixels = MemoryOwner<Vector4>.Allocate(frame.Size.Width * frame.Size.Height);
                    _ = frame.Rebased().CopyStraightTo(pixels.Memory, ColorEncoding.Srgb).ThrowIfFail();
                    MemoryMarshal.Cast<Vector4, float>(pixels.Span).CopyTo(block);
                });
        }).IfNone(frame);

    public static bool Colored(TextureType role) => s_byRole.GetValueOrDefault(role) is { Color: true };
    internal static bool Floating(TextureType role) => s_byRole.GetValueOrDefault(role) is { Floating: true };
}
