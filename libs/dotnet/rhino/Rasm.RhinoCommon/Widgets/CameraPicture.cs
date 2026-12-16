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
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public closed record PictureTexture(IMTLTexture Texture) {
    public sealed record Borrowed(IMTLTexture Texture) : PictureTexture(Texture);

    public sealed record Owned(IMTLTexture Texture) : PictureTexture(Texture), IDisposable {
        public void Dispose() => Texture.Dispose();
    }
}

public sealed record CameraPicture(CameraView Camera, object Identity, Func<Size, IO<PictureTexture>> Render) : Primitive {
    public Option<UnitLine> Side { get; init; }

    // --- [SHOWING]

    internal static IO<Unit> Shown(Atom<Seq<CameraPicture>> pictures, RhinoDoc document)
        => OperatingSystem.IsMacOS()
            ? Drawn(pictures, document)
            : pictures.ValueIO.Bind(held => held.IsEmpty ? unitIO : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, typeof(CameraPicture))));

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Drawn(Atom<Seq<CameraPicture>> pictures, RhinoDoc document)
        => from scope in IO.env
           from tolerances in Tolerances.Read(document)
           from textures in atomIO(HashMap<object, (Size Size, PictureTexture Texture)>())
           from running in atomIO(HashMap<object, (Size Size, ForkIO<Unit> Run)>())
           from presenters in atomIO(HashMap<nint, ViewportPresenter>())
           from released in Products.Released(IO.lift(() => toSeq(presenters.Value.Values).Iter(static presenter => presenter.Dispose())) >> IO.lift(() => Released(toSeq(textures.Value.Values).Map(static shown => shown.Texture))))
           let held = (Pictures: pictures, Textures: textures, Running: running, Presenters: presenters, Document: document, Tolerances: tolerances, Scope: scope)
           from enabled in new Conduit(
                   new ConduitChannel.Drawn(FrameStage.Overlay, args => Painted(args, held, overlay: true)),
                   new ConduitChannel.Drawn(FrameStage.Foreground, args => Painted(args, held, overlay: false)))
               .Enable(new Redraw.Overlays())
           from trimmed in HostEvent.Of(pictures).Within(shown => running.ValueIO
               .Map(runs => toSeq(runs).Filter(run => !shown.Exists(picture => picture.Identity.Equals(run.Key))))
               .Bind(stale => stale.Traverse(static run => run.Value.Run.Cancel).As().Bind(_ => running.SwapIO(runs => runs.RemoveRange(stale.Map(static run => run.Key)))))
               .Map(static _ => unit))
           select unit;

    [SupportedOSPlatform("macos")]
    private static void Painted(
        DrawEventArgs args,
        (Atom<Seq<CameraPicture>> Pictures, Atom<HashMap<object, (Size Size, PictureTexture Texture)>> Textures, Atom<HashMap<object, (Size Size, ForkIO<Unit> Run)>> Running,
            Atom<HashMap<nint, ViewportPresenter>> Presenters, RhinoDoc Document, Tolerances Tolerances, EnvIO Scope) held,
        bool overlay)
        => ignore(args.Viewport.ParentView?.Document?.RuntimeSerialNumber == held.Document.RuntimeSerialNumber
            ? Session.Run((
                from frame in MetalFrame.Read(args.Display, held.Tolerances.Absolute)
                from drawn in overlay || frame.Print.IsSome
                    ? held.Pictures.Value.Filter(picture => picture.Stands(args.Viewport, held.Tolerances)).Traverse(picture => picture.Placed(args, frame, held)).As().Map(static _ => unit)
                    : unitIO
                select drawn).Scoped(Some(held.Scope)))
            : unit);

    // --- [PLACEMENT]

    private bool Stands(RhinoViewport viewport, Tolerances tolerances)
        => (Camera.Pose.Lens, viewport.IsParallelProjection) switch {
            (CameraLens.Parallel, true) => (Camera.Pose.Target - Camera.Pose.Frame.Origin).IsParallelTo(viewport.CameraDirection, tolerances.Angle) is 1,
            (CameraLens.Perspective or CameraLens.TwoPoint, false) => Camera.Pose.Frame.Origin.DistanceTo(viewport.CameraLocation) <= tolerances.Absolute
                && (Camera.Pose.Target - Camera.Pose.Frame.Origin).IsParallelTo(viewport.CameraDirection, tolerances.Angle) is 1,
            _ => false,
        };

    [SupportedOSPlatform("macos")]
    private IO<Unit> Placed(
        DrawEventArgs args,
        MetalFrame frame,
        (Atom<Seq<CameraPicture>> Pictures, Atom<HashMap<object, (Size Size, PictureTexture Texture)>> Textures, Atom<HashMap<object, (Size Size, ForkIO<Unit> Run)>> Running,
            Atom<HashMap<nint, ViewportPresenter>> Presenters, RhinoDoc Document, Tolerances Tolerances, EnvIO Scope) held)
        => Region(args).Match(
            Some: region => from started in Started(Size.Round(region.Size), args.Viewport.ParentView, held)
                            from presented in (from encoder in frame.Encoder
                                               from device in frame.Device
                                               from shown in held.Textures.Value.Find(Identity) || toSeq(held.Textures.Value).Filter(row => !held.Pictures.Value.Exists(picture => picture.Identity.Equals(row.Key))).Map(static row => row.Value).Last
                                               select IO.lift(() => Presented(encoder, Presenter(held.Presenters, device), frame, shown.Texture.Texture, region))).IfNone(unitIO)
                            select presented,
            None: static () => unitIO);

    private Option<RectangleF> Region(DrawEventArgs args)
        => toSeq(Camera.Sheet.ToPolyline()).Map(corner => args.Viewport.WorldToClient(corner)).Map(point => new PointF((float)(point.X * args.Display.DpiScale), (float)(point.Y * args.Display.DpiScale))) switch {
            { IsEmpty: false } corners => Some(RectangleF.FromLTRB(corners.Min(static point => point.X), corners.Min(static point => point.Y), corners.Max(static point => point.X), corners.Max(static point => point.Y)))
                .Filter(static area => area.Width >= 1f && area.Height >= 1f),
            _ => None,
        };

    [SupportedOSPlatform("macos")]
    private static ViewportPresenter Presenter(Atom<HashMap<nint, ViewportPresenter>> presenters, IMTLDevice device)
        => presenters.Swap(held => held.ContainsKey(device.Handle) ? held : held.Add(device.Handle, new ViewportPresenter(device)))[device.Handle];

    [SupportedOSPlatform("macos")]
    private IO<Unit> Started(
        Size size,
        RhinoView? view,
        (Atom<Seq<CameraPicture>> Pictures, Atom<HashMap<object, (Size Size, PictureTexture Texture)>> Textures, Atom<HashMap<object, (Size Size, ForkIO<Unit> Run)>> Running,
            Atom<HashMap<nint, ViewportPresenter>> Presenters, RhinoDoc Document, Tolerances Tolerances, EnvIO Scope) held)
        => held.Running.Value.Find(Identity).Exists(run => run.Size == size) || held.Textures.Value.Find(Identity).Exists(shown => shown.Size == size)
            ? unitIO
            : from prior in held.Running.ValueIO.Map(runs => runs.Find(Identity))
              from cancelled in prior.Traverse(static run => run.Run.Cancel).As()
              from run in Products.Forked(Render(size).Bind(texture => Arrived(texture, size, held.Textures, held.Pictures)).Bind(_ => IO.lift(() => Optional(view).Iter(static shown => shown.Redraw())))).Scoped(Some(held.Scope))
              from tracked in held.Running.SwapIO(runs => runs.AddOrUpdate(Identity, (size, run)))
              select unit;

    [SupportedOSPlatform("macos")]
    private IO<Unit> Arrived(PictureTexture texture, Size size, Atom<HashMap<object, (Size Size, PictureTexture Texture)>> textures, Atom<Seq<CameraPicture>> pictures)
        => from made in textures.ValueIO
           let dropped = toSeq(made).Filter(row => row.Key.Equals(Identity) || !pictures.Value.Exists(picture => picture.Identity.Equals(row.Key))).Map(static row => row.Value.Texture)
           from swapped in textures.SwapIO(held => toHashMap(toSeq(held).Filter(row => !row.Key.Equals(Identity) && pictures.Value.Exists(picture => picture.Identity.Equals(row.Key)))).AddOrUpdate(Identity, (size, texture)))
           from disposed in IO.lift(() => Released(dropped))
           select unit;

    private static Unit Released(Seq<PictureTexture> textures)
        => textures.Choose(static texture => texture switch {
            PictureTexture.Owned owned => Some(owned),
            PictureTexture.Borrowed => Option<PictureTexture.Owned>.None,
        }).Iter(static owned => owned.Dispose());

    [SupportedOSPlatform("macos")]
    private Unit Presented(IMTLRenderCommandEncoder encoder, ViewportPresenter presenter, MetalFrame frame, IMTLTexture texture, RectangleF region) {
        encoder.SetViewport(new MTLViewport(region.X, region.Y, region.Width, region.Height, 0d, 1d));
        return presenter.Draw(encoder, new PresentTarget(frame.ColorFormats.First, frame.ColorFormats.Second, frame.DepthFormat, frame.StencilFormat, frame.SampleCount, Blend: true), texture,
            halfPlane: Side.Map(static line => new HalfPlane(line, LineSide.Left))).IfFail(static error => Session.Failed(error));
    }
}
