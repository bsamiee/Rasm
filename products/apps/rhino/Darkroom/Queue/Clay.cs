using System.Runtime.InteropServices;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Objects;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Sessions;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.CustomRenderMeshes;
using Rhino.Render.ParameterNames;

namespace Darkroom.Queue;

// --- [SERVICES] ------------------------------------------------------------------------

[Guid("1E61FAC0-CB0C-4245-A299-03464E5F6EDC")]
internal sealed class ClayMeshProvider : DefinedMeshProvider {
    private readonly uint _serial;
    private readonly RenderMaterial _clay;

    private ClayMeshProvider(uint serial, RenderMaterial clay) : base("Clay") => (_serial, _clay) = (serial, clay);

    public static IO<Unit> Register(RhinoDoc document, float albedo)
        => from material in Products.Of(() => RenderContentType.NewContentFromTypeId(ContentUuids.PhysicallyBasedMaterialType, document) as RenderMaterial)
           from gamma in Lights.PreProcessGamma(document)
           from edited in Contents.Edit(material, RenderContent.ChangeContexts.Program, [
               Step.Of<RenderContent>(content => content.SetParameter(PhysicallyBased.BaseColor, Color4f.ApplyGamma(new Color4f(albedo, albedo, albedo, 1f), 1f / gamma))),
            Step.Of<RenderContent>(static content => content.SetParameter(PhysicallyBased.Roughness, 0.5))])
           from provider in Register(() => new ClayMeshProvider(document.RuntimeSerialNumber, material))
           select unit;

    protected override IO<(bool Provides, Flags Flags)> Provides(MeshRequest request, RhinoDoc document, Guid objectId)
        => IO.lift(() => (Provides: request.Display.IsNone && document.RuntimeSerialNumber == _serial, request.Flags));

    protected override IO<MeshBuild> Build(MeshRequest request, RhinoDoc document, Guid objectId, Seq<InstanceObject> ancestry, Seq<Instance> previous)
        => IO.lift(() => previous.Iter(instance => (instance.Material, instance.IsForcedMaterial) = (_clay, true)))
            .Map(_ => new MeshBuild(previous, ContentKeys.Of<ClayMeshProvider>(stream => stream.Integer(_clay.RenderHash)), request.Flags));
}
