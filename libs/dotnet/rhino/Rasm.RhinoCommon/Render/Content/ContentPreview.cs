using System.Drawing;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Media;
using Rasm.Storage.Digests;
using Rhino.Commands;
using Rhino.PlugIns;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PreviewQuality {
    public sealed record Quick(CreatePreviewReason Reason = CreatePreviewReason.Other) : PreviewQuality;
    public sealed record Rendered(params Seq<Step<PreviewAppearance>> Look) : PreviewQuality;
}

public sealed record ContentPreview(Size Size, PreviewQuality Quality) {
    public bool LocalMapping { get; init; } = true;
    public Option<LinearWorkflow> Workflow { get; init; }

    public IO<Option<ImageSource.Still>> Image(RenderContent content)
        => Scopes.Acquired(Of(content)).Bind(static image => image.Traverse(static bitmap => BitmapImages.Of(bitmap).Map(static pixels => new ImageSource.Still(pixels))).As())
            .Bracket().OnMainThread;

    public IO<Option<Bitmap>> Of(RenderContent content)
        => (from valid in IO.lift(Fault.Unless(Size.Width > 0 && Size.Height > 0, RhinoReason.OutOfRange, Size))
            from workflow in Workflow.Match(
                Some: IO.pure,
                None: () => Optional(content.DocumentAssoc).Match(
                    Some: static doc => use(() => doc.RenderSettings).Bind(static settings => use(() => settings.LinearWorkflow)),
                    None: static () => use(static () => new LinearWorkflow())))
            from appearance in use(() => new PreviewAppearance(content.CppPointer))
            from image in Quality switch {
                PreviewQuality.Quick { Reason: var reason } =>
                    from scene in use(() => new SceneServerData(appearance, SceneServerDataUsage.Synchronous))
                    from server in Scopes.Acquired(Calls.Of(() => content.NewPreviewSceneServer(scene)))
                    from drawn in IO.lift(() => Quick(workflow, content, server, reason))
                    select drawn,
                PreviewQuality.Rendered { Look: var look } =>
                    from looked in EditStage.InPlace<PreviewAppearance>().Apply(appearance, look)
                    from signature in use(() => Signature(workflow, content, looked))
                    from drawn in IO.lift(() => Rendered(workflow, content, signature, looked))
                    select drawn,
            }
            select image).Bracket().OnMainThread;

    private PreviewJobSignature Signature(LinearWorkflow workflow, RenderContent content, PreviewAppearance appearance) {
        CrcRenderHashFlags flags = LocalMapping ? CrcRenderHashFlags.Normal : CrcRenderHashFlags.ExcludeLocalMapping;
        uint hash = uint.CreateTruncating(ContentKeys.Of(nameof(PreviewJobSignature), stream => stream
            .Integer(Contents.Hash(content, flags, workflow: Some(workflow)))
            .Integer(workflow.Hash)
            .Integer(Convert.ToInt32(LocalMapping))
            .Number(appearance.Scale)
            .Number(appearance.SceneScale)
            .Number(appearance.RotationX())
            .Number(appearance.RotationY())
            .Integer((int)appearance.RotationType())
            .Rows(Optional(appearance.Geometry()).ToSeq(), static (held, geometry) => held.Text(geometry.ElementKind()))
            .Rows(Optional(appearance.Background()).ToSeq(), (held, background) => {
                Guid id = background.EnvironmentInstanceId();
                Option<RenderContent> environment = Optional(content.DocumentAssoc).Bind(doc => Optional(RenderContent.FromId(doc, id)));
                return held.Text(background.ElementKind()).Id(id).Rows(environment.ToSeq(), (current, value) =>
                    current.Integer(Contents.Hash(value, workflow: Some(workflow))));
            })
            .Rows(Optional(appearance.Lighting()).ToSeq(), static (held, lighting) => held.Text(lighting.ElementKind()))));
        return new PreviewJobSignature(Size.Width, Size.Height, hash, content.Id);
    }

    private Fin<Option<Bitmap>> Quick(LinearWorkflow workflow, RenderContent content, PreviewSceneServer server, CreatePreviewReason reason) {
        Result result = Result.Nothing;
        Bitmap? image = RenderContent.GenerateQuickContentPreview(workflow, content, Size.Width, Size.Height, server, !LocalMapping, (int)reason, ref result);
        return result switch {
            Result.Success => Optional(image),
            Result.Nothing => Option<Bitmap>.None,
            Result.Cancel => Errors.Cancelled,
            _ => Fault.Of(RhinoReason.Declined, (content.Id, result)),
        };
    }

    private Fin<Option<Bitmap>> Rendered(LinearWorkflow workflow, RenderContent content, PreviewJobSignature signature, PreviewAppearance appearance) {
        Utilities.PreviewRenderResult result = Utilities.PreviewRenderResult.Nothing;
        Bitmap? image = RenderContent.GenerateRenderContentPreview(workflow, content, Size.Width, Size.Height, !LocalMapping, signature, appearance, ref result);
        return result switch {
            Utilities.PreviewRenderResult.CacheOK => Optional(image),
            Utilities.PreviewRenderResult.Rendering or Utilities.PreviewRenderResult.Nothing => Option<Bitmap>.None,
            Utilities.PreviewRenderResult.CacheFail => Fault.Of(RhinoReason.Declined, (content.Id, result)),
        };
    }
}

public sealed record PreviewProvider(
    RenderPlugIn.PreviewRenderTypes Type,
    Func<CreatePreviewEventArgs, IO<Option<Bitmap>>> Content,
    Func<CreateTexture2dPreviewEventArgs, IO<Option<Bitmap>>> Texture);
