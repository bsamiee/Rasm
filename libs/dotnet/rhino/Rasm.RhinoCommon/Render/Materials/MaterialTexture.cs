using System.Numerics;
using Rasm.Storage.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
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

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MaterialTexture(TextureType Role, ContentSource Source) {
    public Option<Either<double, UnitsNet.Length>> Amount { get; init; }
    public bool Enabled { get; init; } = true;
    public Seq<Step<RenderContent>> Edits { get; init; }

    public static IO<RenderMaterial> Create(RhinoDoc doc, ContentSource source, Seq<MaterialTexture> textures, Option<string> name = default)
        => Scopes.Transfer(Contents.Create(doc, source, name), content =>
            from material in IO.lift(() => Conversions.Cast<RenderMaterial>(content, source))
            from edited in Contents.Edit(material, RenderContent.ChangeContexts.Program, textures.Map(texture => texture.Bind(material, doc.ModelUnits)))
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

    // --- [LINEAR MAPS]

    public static IO<Seq<MaterialTexture>> Publish(
        MaterialPlanes<PixelFrame> maps, Seq<TextureType> roles, Func<TextureType, PixelFrame, IO<FilePath>> publish,
        int channel, TextureWrapType wrap, UnitsNet.Length heightSpan = default, float tangentTurns = 0f)
        => roles.Distinct().MapM(role =>
            from sampled in IO.lift(() => Plane(maps, role, heightSpan, tangentTurns))
            from file in publish(role, sampled)
            select new MaterialTexture(role, new ContentSource.Image(file)) {
                Amount = role is TextureType.PBR_Displacement ? Some<Either<double, UnitsNet.Length>>(heightSpan) : None,
                Edits = [
                    Step.Of<RenderContent>(static image => image.SetParameter("treat-as-linear", value: true)),
                    Step.Of<RenderContent>(static image => image.SetParameter("use-alpha-channel", value: false)),
                    Step.Write<RenderContent>(image => IO.lift(() => Conversions.Cast<RenderTexture>(image, role)).Bind(texture => IO.lift(() => {
                        texture.SetProjectionMode(TextureProjectionMode.MappingChannel, RenderContent.ChangeContexts.Program);
                        texture.SetMappingChannel(channel, RenderContent.ChangeContexts.Program);
                        texture.SetWrapType(wrap, RenderContent.ChangeContexts.Program);
                    }))),
                ],
            });

    private static Fin<PixelFrame> Plane(MaterialPlanes<PixelFrame> maps, TextureType role, UnitsNet.Length heightSpan, float turns) {
        float span = (float)heightSpan.Meters;
        return role switch {
            TextureType.PBR_BaseColor => maps.BaseColor.Map(maps.BaseColor.Content, static color => new Vector4(color.AsVector3(), 1f)),
            TextureType.PBR_Alpha => Scalar(maps.BaseColor, static color => color.W),
            TextureType.PBR_Roughness => Scalar(maps.Properties, static properties => properties.Y),
            TextureType.PBR_Metallic => Scalar(maps.Properties, static properties => properties.Z),
            TextureType.Bump or TextureType.PBR_Displacement when float.IsFinite(span) && span > 0f =>
                Scalar(maps.Properties, properties => float.Clamp(0.5f + properties.X / span, 0f, 1f)),
            TextureType.PBR_Anisotropic => Scalar(maps.Direction, static axis => float.Min(1f, float.Abs(axis.Z) * float.Hypot(axis.X, axis.Y))),
            TextureType.PBR_Anisotropic_Rotation => Scalar(maps.Direction, axis => {
                float angle = turns + 0.25f * (float.Atan2Pi(axis.Y, axis.X) + (axis.Z < 0f ? 1f : 0f));
                return angle - float.Floor(angle);
            }),
            TextureType.PBR_Sheen => Scalar(maps.Direction, static axis => axis.W),
            _ => Fault.Of(RhinoReason.Unsupported, role),
        };
    }

    private static PixelFrame Scalar(PixelFrame frame, Func<Vector4, float> value)
        => frame.Map(new PixelContent.Values(), pixel => new Vector4(new Vector3(value(pixel)), 1f));
}
