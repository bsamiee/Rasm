using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using Rasm.Storage.Files;
using Rasm.Imaging.Color;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialTexture(TextureType Role, ContentSource Source) {
    public Option<Either<double, UnitsNet.Length>> Amount { get; init; }
    public bool Enabled { get; init; } = true;
    public Seq<Step<RenderContent>> Edits { get; init; }

    public static IO<RenderMaterial> Create(RhinoDoc doc, ContentSource source, Seq<MaterialTexture> textures, Option<string> name = default)
        => Scopes.Transfer(Contents.Create(doc, source, name), content =>
            from material in IO.lift(() => Conversions.Cast<RenderMaterial>(content, source))
            from edited in Contents.Edit(material, textures.Map(texture => texture.Bind(material, doc.ModelUnits)))
            select material).OnMainThread;

    private Step<RenderContent> Bind(RenderMaterial material, LengthUnit units)
        => Step.Then<RenderContent>(target =>
            from slot in IO.lift(() => Conversions.Present(material.TextureChildSlotName(RenderMaterial.SlotFromTextureType(Role)))
                .ToFin(Fault.Of(RhinoReason.Unsupported, (material.TypeId, Role))))
            from applied in Contents.Child(Source, slot, Edits).Run(target)
            from mapped in IO.lift(() => {
                string parameter = material.ParamNameFromChildSlotName(slot);
                Amount.Iter(value => material.SetChildSlotAmount(parameter, value.IfRight(length => 100d * Quantities.As(length, units)), RenderContent.ChangeContexts.Program));
                material.SetChildSlotOn(parameter, Enabled, RenderContent.ChangeContexts.Program);
            })
            select applied);

    public static IO<Seq<MaterialTexture>> Publish(
        MaterialMaps maps, Seq<TextureType> roles, Func<TextureType, PixelFrame, IO<FilePath>> publish,
        TextureProjection projection, UnitsNet.Length heightSpan = default, float tangentTurns = 0f,
        UnitsNet.Luminance whiteLuminance = default)
        => roles.Distinct().MapM(role =>
            from sampled in IO.lift(() => Evaluated(maps, role, heightSpan, tangentTurns, whiteLuminance))
            from file in publish(role, sampled)
            select new MaterialTexture(role, new ContentSource.Image(file)) {
                Amount = role is TextureType.PBR_Displacement ? Some<Either<double, UnitsNet.Length>>(heightSpan) : None,
                Edits = [
                    Step.Of<RenderContent>(image => image.SetParameter("treat-as-linear", !role.Colored)),
                    Step.Of<RenderContent>(static image => image.SetParameter("use-alpha-channel", value: false)),
                    projection.Applied,
                ],
            });

    public static Fin<PixelFrame> Evaluated(
        MaterialMaps maps, TextureType role, UnitsNet.Length heightSpan = default, float turns = 0f, UnitsNet.Luminance whiteLuminance = default) {
        float span = (float)heightSpan.Meters;
        float white = (float)whiteLuminance.CandelasPerSquareMeter;
        return role switch {
            TextureType.PBR_BaseColor => Color(static surface => Vector3.Lerp(
                surface.@base.AsVector3() * surface.@base[3], surface.conductor.AsVector3() * surface.conductor_weight, surface.conductor[3])),
            TextureType.PBR_SubsurfaceScattering => Color(static surface => surface.subsurface.AsVector3()),
            TextureType.PBR_Emission when white is > 0f and < float.PositiveInfinity => Color(surface => surface.emission.AsVector3() * (surface.emission[3] / white)),
            TextureType.PBR_Alpha => Scalar(static texel => texel.surface.opacity),
            TextureType.Opacity => Scalar(static texel => 1f - texel.surface.transmission[3]),
            TextureType.PBR_OpacityIor => Scalar(static texel => float.Clamp(texel.surface.ior - 1f, 0f, 1f)),
            TextureType.PBR_OpacityRoughness or TextureType.PBR_Roughness => Scalar(static texel => {
                RoughnessLobe lobe = texel.surface.SpecularLobe;
                float ratio = 1f - lobe.Anisotropy;
                return Resolved(lobe.Roughness, 2f * ratio / (1f + ratio * ratio), texel.slope_variance);
            }),
            TextureType.PBR_Metallic => Scalar(static texel => texel.surface.conductor[3]),
            TextureType.PBR_Specular => Scalar(static texel => {
                float slope = (texel.surface.ior - 1f) / (texel.surface.ior + 1f);
                return float.Clamp(texel.surface.specular[3] * slope * slope / 0.08f, 0f, 1f);
            }),
            TextureType.PBR_Subsurface => Scalar(static texel => texel.surface.subsurface[3]),
            TextureType.PBR_Sheen => Scalar(static texel => texel.surface.fuzz[3]),
            TextureType.PBR_Clearcoat => Scalar(static texel => texel.surface.coat[3]),
            TextureType.PBR_ClearcoatRoughness => Scalar(static texel => Resolved(texel.surface.coat_roughness, 1f, texel.coat_slope_variance)),
            TextureType.PBR_Anisotropic => Scalar(static texel => float.Min(1f, texel.surface.SpecularLobe.Anisotropy / 0.9f)),
            TextureType.PBR_Anisotropic_Rotation => Scalar(texel => {
                float angle = turns + 0.25f * float.Atan2Pi(texel.surface.anisotropy[1], texel.surface.anisotropy[0]);
                return angle - float.Floor(angle);
            }),
            TextureType.Bump or TextureType.PBR_Displacement when span is > 0f and < float.PositiveInfinity => Scalar(texel => Height(texel.height)),
            TextureType.PBR_ClearcoatBump when span is > 0f and < float.PositiveInfinity => Scalar(texel => Height(texel.coat_height)),
            _ => Fault.Of(RhinoReason.Unsupported, role),
        };

        static float Resolved(float roughness, float narrowing, float hidden) => float.RootN(float.Min(float.Pow(roughness, 4f) * narrowing + hidden, 1f), 4);

        float Height(float meters) => float.Clamp(0.5f + meters / span, 0f, 1f);

        Fin<PixelFrame> Color(Func<metal_surface_properties, Vector3> value)
            => Displayed(maps.Evaluate(new PixelContent.Colors(AlphaConvention.Straight, ColorMetadata.LinearSrgb.Encoding), texel => new Vector4(value(texel.surface), 1f)));

        PixelFrame Scalar(Func<material_texel, float> value) => maps.Evaluate(new PixelContent.Values(), texel => new Vector4(new Vector3(value(texel)), 1f));
    }
    internal static Fin<PixelFrame> Displayed(PixelFrame light) {
        Vector4[] shown = new Vector4[light.Extent.Width * light.Extent.Height];
        return light.CopyStraightTo(shown, ColorEncoding.Srgb).Map(_ => new PixelFrame(default, light.Extent, light.Extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb),
            block => shown.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TextureTypeContent {
    extension(TextureType role) {
        public bool Colored => role is TextureType.Diffuse or TextureType.PBR_BaseColor or TextureType.PBR_SubsurfaceScattering or TextureType.PBR_Emission;
    }
}
