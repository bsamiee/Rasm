using Rasm.Data.Files;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialTextures {
    public static Step<RenderContent> Bind(
        TextureType role, ContentSource source, Option<double> amount = default, bool enabled = true, params Seq<Step<RenderContent>> edits)
        => Step.Then<RenderContent>(target =>
            from material in IO.lift(() => Conversions.Cast<RenderMaterial>(target, role))
            from slot in IO.lift(() => Conversions.Present(material.TextureChildSlotName(RenderMaterial.SlotFromTextureType(role)))
                .ToFin(Fault.Of(RhinoReason.Unsupported, (material.TypeId, role))))
            from applied in Contents.Child(source, slot, edits).Run(material)
            from updated in IO.lift(() => {
                amount.Iter(value => material.SetChildSlotAmount(slot, value, RenderContent.ChangeContexts.Program));
                material.SetChildSlotOn(slot, enabled, RenderContent.ChangeContexts.Program);
            })
            select applied);

    extension(MaterialPlanes<FilePath> maps) {
        public Fin<Step<RenderContent>> LinearTexture(TextureType role, Option<double> amount = default)
            => role switch {
                TextureType.PBR_BaseColor => Bind(role, new ContentSource.Image(maps.BaseColor), amount, edits: Image(alpha: false)),
                TextureType.PBR_Alpha => Mask(maps.BaseColor, "alpha", role, amount),
                TextureType.PBR_Roughness => Mask(maps.Properties, "green", role, amount),
                TextureType.PBR_Metallic => Mask(maps.Properties, "blue", role, amount),
                TextureType.PBR_Displacement when amount.IsNone => Step.Then<RenderContent>(target =>
                    Calls.Of(() => target.DocumentAssoc).Bind(doc => Mask(maps.Properties, "red", role,
                        Some(100d * LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))).Run(target))),
                TextureType.Bump or TextureType.PBR_Displacement => Mask(maps.Properties, "red", role, amount),
                TextureType.PBR_Sheen => Mask(maps.Direction, "alpha", role, amount),
                _ => Fault.Of(RhinoReason.Unsupported, role),
            };
    }

    private static Step<RenderContent> Mask(FilePath image, string component, TextureType role, Option<double> amount)
        => Bind(role, new ContentSource.Type(ContentUuids.MaskTextureType), amount, edits: [
            Step.Of<RenderContent>(mask => mask.SetParameter("mask-type", component)),
            Contents.Child(new ContentSource.Image(image), "source-texture", Image(role is TextureType.PBR_Alpha or TextureType.PBR_Sheen)),
        ]);

    private static Seq<Step<RenderContent>> Image(bool alpha) => [
        Step.Of<RenderContent>(static image => image.SetParameter("treat-as-linear", value: true)),
        Step.Of<RenderContent>(image => image.SetParameter("use-alpha-channel", alpha)),
    ];
}
