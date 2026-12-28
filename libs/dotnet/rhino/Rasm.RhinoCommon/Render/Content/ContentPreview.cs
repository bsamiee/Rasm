using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Commands;
using Rhino.PlugIns;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ContentPreview(Size Size) {
    private sealed record Picture(Bitmap Image, Utilities.PreviewQuality Quality);

    public Utilities.PreviewQuality Quality { get; init; } = Utilities.PreviewQuality.Full;
    public CreatePreviewReason Reason { get; init; } = CreatePreviewReason.Other;
    public Seq<Step<PreviewAppearance>> Look { get; init; }
    public bool LocalMapping { get; init; } = true;
    public Option<LinearWorkflow> Workflow { get; init; }

    public IO<Bitmap> Image(RenderContent content)
        => Drawn(content, early: false, Option<Bitmap>.None, static (_, image, _) => IO.pure(Some(image)))
            .Bind(image => IO.lift(image.ToFin(Fault.Of(RhinoReason.Missing, Size))));

    public IO<Unit> Each(RenderContent content, Func<Bitmap, Utilities.PreviewQuality, IO<Unit>> show) => Drawn(content, early: true, unit, (_, image, quality) => show(image, quality));

    // --- [DRAWING]

    private IO<T> Drawn<T>(RenderContent content, bool early, T initial, Func<T, Bitmap, Utilities.PreviewQuality, IO<T>> show)
        => (from valid in IO.lift(Fault.Unless(Size is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, Size))
            from signature in Scopes.Acquired(IO.lift(static () => new PreviewJobSignature()), static held => IO.lift(held.Dispose).OnMainThread)
            from later in (Quality is Utilities.PreviewQuality.None ? HostEvent.Empty<Fin<Picture>>() : Rendered(signature, early) + Outdated(content)).OpenFeed()
            from first in Requested(content, signature, early)
            from shown in first.Match(Some: picture => show(initial, picture.Image, picture.Quality), None: () => IO.pure(initial))
            from last in Quality is Utilities.PreviewQuality.None || first.Exists(picture => picture.Quality >= Quality)
                ? IO.pure(shown)
                : IO.env.Bind(scope => Session.Waited(_ => later.ReduceIO(shown, (held, next) =>
                    from picture in IO.lift(next)
                    from value in show(held, picture.Image, picture.Quality)
                    select picture.Quality >= Quality ? Reduced.Done(value) : Reduced.Continue(value)).RunAsync(scope).AsTask()))
            select last).Bracket().OnMainThread;

    private HostEvent<Fin<Picture>> Rendered(PreviewJobSignature signature, bool early)
        => HostEvent.Of<PreviewRenderedEventArgs>(static h => RenderContent.PreviewRendered += h, static h => RenderContent.PreviewRendered -= h)
            .Choose(args => Conversions.Present((early || args.Quality >= Quality) && signature.Compare(args.PreviewJobSignature), args)
                .Map(static drawn => Optional(drawn.Bitmap).ToFin(Fault.Of(RhinoReason.Missing, drawn.Quality)).Map(image => new Picture((Bitmap)image.Clone(), drawn.Quality))));

    private static HostEvent<Fin<Picture>> Outdated(RenderContent content) {
        (Guid id, uint hash) = (content.Id, content.RenderHash);
        return Optional(content.DocumentOwner).Map(doc => Contents.Changes.In(doc)
                .Choose(_ => Conversions.Present(Contents.Live<RenderContent>(doc, id).Map(static live => live.RenderHash) != Some(hash),
                    Fin.Fail<Picture>(Fault.Of(RhinoReason.Unfinished, id)))))
            .IfNone(HostEvent.Empty<Fin<Picture>>);
    }

    private IO<Option<Picture>> Requested(RenderContent content, PreviewJobSignature signature, bool early)
        => (from workflow in Workflow.Match(
                Some: IO.pure,
                None: () => Optional(content.DocumentAssoc).Match(
                    Some: static doc => use(() => doc.RenderSettings).Bind(static settings => use(() => settings.LinearWorkflow)),
                    None: static () => use(static () => new LinearWorkflow())))
            from appearance in use(() => new PreviewAppearance(content.CppPointer))
            from looked in EditStage.InPlace<PreviewAppearance>().Apply(appearance, Look)
            from rendered in Quality is Utilities.PreviewQuality.None ? IO.pure(Option<Bitmap>.None) : IO.lift(() => Rendered(workflow, content, signature, looked))
            from quick in rendered.IsNone && (early || Quality is Utilities.PreviewQuality.None) ? Quick(workflow, content, looked) : IO.pure(Option<Bitmap>.None)
            select rendered.Map(static image => new Picture(image, Utilities.PreviewQuality.Full))
                || quick.Map(static image => new Picture(image, Utilities.PreviewQuality.None))).Bracket().OnMainThread;

    private Fin<Option<Bitmap>> Rendered(LinearWorkflow workflow, RenderContent content, PreviewJobSignature signature, PreviewAppearance appearance) {
        Utilities.PreviewRenderResult result = Utilities.PreviewRenderResult.Nothing;
        Bitmap? image = RenderContent.GenerateRenderContentPreview(workflow, content, Size.Width, Size.Height, !LocalMapping, signature, appearance, ref result);
        return result switch {
            Utilities.PreviewRenderResult.CacheOK => Optional(image),
            Utilities.PreviewRenderResult.Rendering => Option<Bitmap>.None,
            Utilities.PreviewRenderResult.CacheFail or Utilities.PreviewRenderResult.Nothing => Fault.Of(RhinoReason.Declined, (content.Id, result)),
        };
    }

    private IO<Option<Bitmap>> Quick(LinearWorkflow workflow, RenderContent content, PreviewAppearance appearance)
        => from scene in use(() => new SceneServerData(appearance, SceneServerDataUsage.Synchronous))
           from server in Scopes.Acquired(Calls.Of(() => content.NewPreviewSceneServer(scene)))
           from drawn in IO.lift(Fin<Option<Bitmap>> () => {
               server.ApplyRotation(appearance.RotationX(), appearance.RotationY(), appearance.RotationType());
               server.SetSceneScale(appearance.SceneScale);
               Result result = Result.Nothing;
               Bitmap? image = RenderContent.GenerateQuickContentPreview(workflow, content, Size.Width, Size.Height, server, !LocalMapping, (int)Reason, ref result);
               return result switch {
                   Result.Success => Optional(image),
                   Result.Nothing => Option<Bitmap>.None,
                   Result.Cancel => Errors.Cancelled,
                   _ => Fault.Of(RhinoReason.Declined, (content.Id, result)),
               };
           })
           select drawn;
}

public sealed record PreviewProvider(
    RenderPlugIn.PreviewRenderTypes Type,
    Func<CreatePreviewEventArgs, IO<Option<Bitmap>>> Content,
    Func<CreateTexture2dPreviewEventArgs, IO<Option<Bitmap>>> Texture);
