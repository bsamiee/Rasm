using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What a viewport shows of its document: the state of the model, the objects visible in that view and the planes that cut it")]
public sealed record ViewportScene(uint Document, Guid Viewport, DocumentStamp Model, HashSet<Guid> Objects, HashMap<Guid, uint> Clipping) {
    public static IO<ViewportScene> Of(RhinoDoc doc, ViewportTarget target) => DocumentStamp.Of(doc).Bind(model => Shown(doc, target, model));

    [Description("Fails once the viewport shows something else. The mark follows the model from before the scene was read, and spares reading all of it again")]
    public IO<Unit> Unchanged(RhinoDoc doc, DocumentMark mark)
        => mark.Stamp.Bind(model => Shown(doc, new ViewportTarget.Id(Viewport), model))
            .Bind(shown => IO.lift(Fault.Unless(shown == this, RhinoReason.Mismatched, (Document, Viewport))));

    internal static IO<ViewportScene> Shown(RhinoDoc doc, ViewportTarget target, DocumentStamp model)
        => Viewports.With(doc, target, row => IO.lift(() => {
            Guid view = row.Viewport.Id;
            HashSet<int> layers = toHashSet(doc.Layers.Where(layer => !layer.IsDeleted && layer.IsVisible && layer.PerViewportIsVisible(view)).Select(static layer => layer.Index));
            ObjectEnumeratorSettings visible = new() {
                SpaceFilter = Viewports.SpaceIn(row.Viewport).Key, ViewportFilter = row.Viewport, NormalObjects = true, LockedObjects = true, ReferenceObjects = true,
            };
            return new ViewportScene(doc.RuntimeSerialNumber, view, model,
                toHashSet(doc.Objects.GetObjectList(visible).Where(item => layers.Contains(item.Attributes.LayerIndex)).Select(static item => item.Id)),
                toHashMap(doc.Objects.FindClippingPlanesForViewport(row.Viewport, includeHidden: true).Select(static clip => (clip.Id, clip.ClippingPlaneGeometry.DataCRC(0u)))));
        }));
}

[SupportedOSPlatform("macos")]
public sealed record ViewportCapture(ViewportTarget Target, CameraView Camera, Guid Mode) {
    private static readonly NodaTime.Duration s_pause = NodaTime.Duration.FromMilliseconds(50);

    [Description("Drawn in place of the mode as it is registered. An owner is the plug-in whose own version of the mode the definition edits")]
    public Option<(DisplayModeDefinition Definition, Option<Guid> Owner)> Style { get; init; }

    public Option<int> Samples { get; init; }
    public bool IncludesPlugInDrawing { get; init; }
    public PictureTiles Tiles { get; init; } = new(4_096);

    [Description("What the viewport must still show, read once and given to each capture that has to agree with the others, in another mode or from another camera")]
    public Option<ViewportScene> Scene { get; init; }

    // --- [READING]

    public IO<T> Whole<T>(RhinoDoc doc, Func<ViewTile, IO<T>> read)
        => (this with { Tiles = new PictureTiles(Camera.Pixels) }).Read(doc, read).Bind(tiles => IO.lift(tiles.Head.ToFin(Fault.Of(RhinoReason.Missing, Target))));

    [Description("Reads the picture tile by tile, in rows from the top. Rhino answers its other documents between two tiles and while a renderer works on one, and an edit of what the viewport shows ends the capture")]
    public IO<Seq<T>> Read<T>(RhinoDoc doc, Func<ViewTile, IO<T>> read)
        => (from tiles in IO.lift(() => Tiles.Of(Camera.Pixels))
            from sampled in IO.lift(Fault.Unless(Samples.ForAll(static count => count > 0), RhinoReason.OutOfRange, Samples))
            from mark in DocumentMark.Since(doc)
            from scene in mark.Stamp.Bind(model => ViewportScene.Shown(doc, Target, model))
            from agreed in IO.lift(Fault.Unless(Scene.ForAll(held => held == scene), RhinoReason.Mismatched, Target))
            let target = new ViewportTarget.Id(scene.Viewport)
            from renders in DisplayModes.With(Mode, static mode => IO.lift(() => DisplayModes.HostsRenderer(mode)))
            let pause = Conversions.Present(renders, IO.yieldFor(s_pause.ToTimeSpan())
                >> mark.Stamp.Bind(model => IO.lift(Fault.Unless(model == scene.Model, RhinoReason.Mismatched, (scene.Document, scene.Viewport)))))
            let settled = unless(tiles.Count is 1 && !renders, MainLoop.Turn >> scene.Unchanged(doc, mark)).As()
            from shown in when(renders, DisplayModes.Of(doc, target).Held(Mode)).As()
            from taken in Styled(draft => tiles.MapM(part => Viewports.With(doc, target, view => Taken(doc, view.Viewport, draft, part, pause, read)).Bind(value => settled.Map(_ => value))))
            select taken).Bracket();

    private IO<T> Styled<T>(Func<DisplayModeDescription?, IO<T>> read)
        => Style.Match(
            Some: style => style.Owner.Match(
                Some: owner => DisplayModes.Preview(owner, style.Definition, read),
                None: () => ModeStore.Preview(Mode, style.Definition, read)),
            None: () => read(null));

    private IO<T> Taken<T>(RhinoDoc doc, RhinoViewport viewport, DisplayModeDescription? draft, PictureTile part, Option<IO<Unit>> pause, Func<ViewTile, IO<T>> read)
        => (from whole in IO.lift(() => Camera.In(Viewports.Units(doc, viewport)))
            from camera in IO.lift(() => whole.Cropped(part.Area))
            from drawn in IO.lift(() => whole.Cropped(part.Drawn))
            from view in use(() => new ViewInfo(viewport))
            from posed in IO.lift(() => drawn.Write(view))
            let request = new rhino_view_capture {
                viewport = viewport.Id, mode = Mode, document = doc.RuntimeSerialNumber, samples = Samples.IfNone(0), conduits = IncludesPlugInDrawing,
            }
            from render in pause.Traverse(wait => Once(Captures.Render(part.Area, view, request, draft)).Map(started => (Started: started, Pause: wait))).As()
            from value in read(new ViewTile(Camera.Pixels, camera, part, view, draft, request, render))
            select value).Bracket();

    private static IO<IO<rhino_handle>> Once(IO<rhino_handle> start)
        => from scope in IO.env
           from held in IO.lift(static () => Atom(Option<rhino_handle>.None))
           select held.ValueIO.Bind(found => found.Match(
               Some: IO.pure,
               None: () => start.Scoped(Some(scope)).Bind(render => held.SwapIO(_ => Some(render)).Map(_ => render))));
}

[SupportedOSPlatform("macos")]
public sealed class ViewTile {
    private readonly PictureTile _part;
    private readonly ViewInfo _view;
    private readonly DisplayModeDescription? _draft;
    private readonly rhino_view_capture _request;
    private readonly Option<(IO<rhino_handle> Started, IO<Unit> Pause)> _render;

    internal ViewTile(Size frame, CameraView camera, PictureTile part, ViewInfo view, DisplayModeDescription? draft, rhino_view_capture request,
        Option<(IO<rhino_handle> Started, IO<Unit> Pause)> render)
        => (FrameSize, Camera, _part, _view, _draft, _request, _render) = (frame, camera, part, view, draft, request, render);

    public Size FrameSize { get; }
    public CameraView Camera { get; }
    public Rectangle Area => _part.Area;

    // --- [LAYERS]

    [Description("The view as a person sees it. The gamma turned light into the codes read, and none is known once Rhino's post effects changed them")]
    public IO<T> Picture<T>(Func<PixelView, (Option<double> Gamma, Option<int> Samples), T> read)
        => Rendered(rhino_view_layer.picture, image => Kept(image, picture => read(picture, (Conversions.Present(!image.post_processed, image.gamma), Taken(image)))));

    [Description("Light the view sends to the camera, linear, multiplied by its alpha and not cut at 1, from a shaded mode and from a renderer alike")]
    public IO<T> Light<T>(Func<ReadOnlySpan2D<Vector4>, Option<int>, T> read)
        => Rendered<T>(rhino_view_layer.light, image => image.pixels.format is rhino_pixel_format.rgba32f
            ? Kept(image, light => read(MemoryMarshal.Cast<byte, Vector4>(light.Bytes)
                .AsSpan2D(0, light.Size.Height, light.Size.Width, light.Stride / light.Format.Bytes - light.Size.Width), Taken(image)))
            : Fault.Of(RhinoReason.Mismatched, image.pixels.format));

    public IO<T> Mask<T>(FrameMask mask, Func<PixelView, T> read) => Drawn(_request with { layer = rhino_view_layer.mask, mask = mask.NativeRequest }, image => Kept(image, read));

    public IO<T> Lines<T>(OverlayFeatures features, Func<PixelView, T> read)
        => Drawn(_request with { layer = rhino_view_layer.lines, features = (rhino_overlay_features_flags)features }, image => Kept(image, read));

    [Description("How far each surface lies in front of the camera, along the direction it looks. Infinite where nothing was hit")]
    public unsafe IO<T> Depth<T>(Func<ReadOnlySpan2D<float>, T> read)
        => Drawn<T>(_request with { layer = rhino_view_layer.depth }, image => image.distances is null
            ? Fault.Of(RhinoReason.Missing, Area)
            : read(new ReadOnlySpan2D<float>(image.distances, _part.Drawn.Height, _part.Drawn.Width, pitch: 0)
                .Slice(Area.Y - _part.Drawn.Y, Area.X - _part.Drawn.X, Area.Height, Area.Width)));

    private IO<T> Drawn<T>(rhino_view_capture request, Func<rhino_view_image, Fin<T>> read) => IO.lift(() => Captures.Image(Area, _view, request, read, _draft)).OnMainThread;

    private IO<T> Rendered<T>(rhino_view_layer layer, Func<rhino_view_image, Fin<T>> read)
        => _render.Match(
            Some: render => render.Started.Bind(started => Captures.Rendered(Area, started, layer, read)
                    .Bind(found => found.IsSome ? IO.pure(found) : render.Pause.Map(_ => found)).RepeatUntil(static found => found.IsSome))
                .Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, Area)))),
            None: () => Drawn(_request with { layer = layer }, read));

    private static Option<int> Taken(rhino_view_image image) => Conversions.Present(image.samples > 0, image.samples);

    private Fin<T> Kept<T>(rhino_view_image image, Func<PixelView, T> read)
        => PixelView.Read(image.pixels, drawn => read(drawn.Cropped(new Rectangle(Area.X - _part.Drawn.X, Area.Y - _part.Drawn.Y, Area.Width, Area.Height))));
}
