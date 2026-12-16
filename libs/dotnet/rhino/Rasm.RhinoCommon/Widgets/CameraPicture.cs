using System.Drawing;
using System.Runtime.Versioning;
using Metal;
using Rasm.Metal.Frames;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public closed record PictureTexture(IMTLTexture Texture) : IDisposable {
    public sealed record Borrowed(IMTLTexture Texture) : PictureTexture(Texture);

    public sealed record Owned(IMTLTexture Texture) : PictureTexture(Texture);

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing)
        => (this switch {
            Owned { Texture: var texture } when disposing => Some(texture),
            Owned or Borrowed => Option<IMTLTexture>.None,
        }).Iter(static texture => texture.Dispose());
}

public sealed record CameraPicture(CameraView Camera, object Identity, object Content, Func<Size, IO<PictureTexture>> Render) : Primitive {
    public Option<UnitLine> Side { get; init; }

    // --- [SHOWING]

    internal static IO<Unit> Shown(Atom<Seq<CameraPicture>> pictures, RhinoDoc document)
        => OperatingSystem.IsMacOS()
            ? Drawn(pictures, document)
            : pictures.ValueIO.Bind(static held => held.IsEmpty ? unitIO : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, typeof(CameraPicture))));

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Drawn(Atom<Seq<CameraPicture>> pictures, RhinoDoc document)
        => from scope in IO.env
           from tolerances in Tolerances.Read(document)
           from shown in IO.lift(static () => Ref(HashMap<object, Owned<(object Content, Size Size, PictureTexture Texture)>>()))
           from running in IO.lift(static () => Ref(HashMap<object, Owned<(object Content, Size Size)>>()))
           from presenters in atomIO(HashMap<nint, Lazy<ViewportPresenter>>())
           from released in Products.Released(IO.lift(() => toSeq(presenters.Value.Values).Filter(static presenter => presenter.IsValueCreated).Iter(static presenter => presenter.Value.Dispose())))
           let held = (Pictures: pictures, Shown: shown, Running: running, Presenters: presenters, Document: document, Tolerances: tolerances, Scope: scope)
           from enabled in new Rasm.RhinoCommon.Display.Conduits.Conduit(
                   new ConduitChannel.Drawn(FrameStage.Overlay, args => Painted(args, held, overlay: true)),
                   new ConduitChannel.Drawn(FrameStage.Foreground, args => Painted(args, held, overlay: false)))
               .Enable(new Redraw.Overlays())
           from trimmed in HostEvent.Of(pictures).Within(current => (toSeq(running.Value.Keys) + toSeq(shown.Value.Keys)).Distinct()
               .Filter(identity => !current.Exists(picture => picture.Identity.Equals(identity)))
               .MapM(identity => Products.Clear(running, identity) >> Products.Clear(shown, identity))
               .Map(static _ => unit))
           select unit;

    [SupportedOSPlatform("macos")]
    private static void Painted(
        DrawEventArgs args,
        (Atom<Seq<CameraPicture>> Pictures, Ref<HashMap<object, Owned<(object Content, Size Size, PictureTexture Texture)>>> Shown, Ref<HashMap<object, Owned<(object Content, Size Size)>>> Running,
            Atom<HashMap<nint, Lazy<ViewportPresenter>>> Presenters, RhinoDoc Document, Tolerances Tolerances, EnvIO Scope) held,
        bool overlay)
        => ignore(args.Viewport.ParentView?.Document?.RuntimeSerialNumber == held.Document.RuntimeSerialNumber
            ? Session.Run(MetalFrame.Read(args.Display, held.Tolerances.Absolute)
                .Bind(frame => overlay || frame.Print.IsSome
                    ? held.Pictures.Value.Filter(picture => picture.Stands(args.Viewport, held.Tolerances)).Traverse(picture => picture.Placed(args, frame, held)).As().Map(static _ => unit)
                    : unitIO)
                .Scoped(Some(held.Scope)))
            : unit);

    // --- [PLACEMENT]

    private bool Stands(RhinoViewport viewport, Tolerances tolerances)
        => (Camera.Pose.Lens, viewport.IsParallelProjection) switch {
            (CameraLens.Parallel, true) => (Camera.Pose.Target - Camera.Pose.Frame.Origin).IsParallelTo(viewport.CameraDirection, tolerances.Angle) is 1,
            (CameraLens.Perspective or CameraLens.TwoPoint, false) => Camera.Pose.Frame.Origin.DistanceTo(viewport.CameraLocation) <= tolerances.Absolute
                && (Camera.Pose.Target - Camera.Pose.Frame.Origin).IsParallelTo(viewport.CameraDirection, tolerances.Angle) is 1,
            (CameraLens.Parallel, false) or (CameraLens.Perspective or CameraLens.TwoPoint, true) => false,
        };

    [SupportedOSPlatform("macos")]
    private IO<Unit> Placed(
        DrawEventArgs args,
        MetalFrame frame,
        (Atom<Seq<CameraPicture>> Pictures, Ref<HashMap<object, Owned<(object Content, Size Size, PictureTexture Texture)>>> Shown, Ref<HashMap<object, Owned<(object Content, Size Size)>>> Running,
            Atom<HashMap<nint, Lazy<ViewportPresenter>>> Presenters, RhinoDoc Document, Tolerances Tolerances, EnvIO Scope) held)
        => Region(args).Match(
            Some: region => Started(Size.Round(region.Size), args.Viewport.ParentView, held).Bind(_ =>
                (from encoder in frame.Encoder
                 from device in frame.Device
                 from shown in held.Shown.Value.Find(Identity)
                 select IO.lift(() => Presented(encoder, Presenter(held.Presenters, device), frame, shown.Value.Texture.Texture, region))).IfNone(unitIO)),
            None: static () => unitIO);

    private Option<RectangleF> Region(DrawEventArgs args)
        => toSeq(Camera.Sheet.ToPolyline()).Map(args.Viewport.WorldToClient).Map(point => new PointF((float)(point.X * args.Display.DpiScale), (float)(point.Y * args.Display.DpiScale))) switch {
            { IsEmpty: false } corners => Some(RectangleF.FromLTRB(corners.Min(static point => point.X), corners.Min(static point => point.Y), corners.Max(static point => point.X), corners.Max(static point => point.Y)))
                .Filter(static area => area.Width >= 1f && area.Height >= 1f),
            _ => None,
        };

    [SupportedOSPlatform("macos")]
    private static ViewportPresenter Presenter(Atom<HashMap<nint, Lazy<ViewportPresenter>>> presenters, IMTLDevice device)
        => presenters.Swap(held => held.ContainsKey(device.Handle) ? held : held.Add(device.Handle, new Lazy<ViewportPresenter>(() => new ViewportPresenter(device))))[device.Handle].Value;

    [SupportedOSPlatform("macos")]
    private IO<Unit> Started(
        Size size,
        RhinoView? view,
        (Atom<Seq<CameraPicture>> Pictures, Ref<HashMap<object, Owned<(object Content, Size Size, PictureTexture Texture)>>> Shown, Ref<HashMap<object, Owned<(object Content, Size Size)>>> Running,
            Atom<HashMap<nint, Lazy<ViewportPresenter>>> Presenters, RhinoDoc Document, Tolerances Tolerances, EnvIO Scope) held)
        => held.Running.Value.Find(Identity).Exists(run => run.Value.Equals((Content, size)))
            ? unitIO
            : Products.Replace(held.Running, Identity, Products.Forked(
                    from installed in Products.Replace(held.Shown, Identity, Products.Acquired(Render(size), static texture => MainLoop.Post(IO.lift(texture.Dispose))).Map(texture => (Content, size, texture)))
                        .Scoped(held.Scope.Resources)
                    from redrawn in IO.lift(() => Optional(view).Iter(static shown => shown.Redraw()))
                    select unit)
                .Map(_ => (Content, size)))
                .Map(static _ => unit);

    [SupportedOSPlatform("macos")]
    private Unit Presented(IMTLRenderCommandEncoder encoder, ViewportPresenter presenter, MetalFrame frame, IMTLTexture texture, RectangleF region) {
        encoder.SetViewport(new MTLViewport(region.X, region.Y, region.Width, region.Height, 0d, 1d));
        return presenter.Draw(encoder, new PresentTarget(frame.ColorFormats.First, frame.ColorFormats.Second, frame.DepthFormat, frame.StencilFormat, frame.SampleCount, Blend: true), texture,
            halfPlane: Side.Map(static line => new HalfPlane(line, LineSide.Left))).IfFail(static error => Session.Failed(error));
    }
}
