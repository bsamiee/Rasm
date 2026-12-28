using System.ComponentModel;
using System.Drawing;
using System.Drawing.Imaging;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Display.Viewport;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum OverlayFeatures {
    None = (int)rhino_overlay_features_flags.none,
    Points = (int)rhino_overlay_features_flags.points,
    Lights = (int)rhino_overlay_features_flags.lights,
    MeshWires = (int)rhino_overlay_features_flags.mesh_wires,
    Isocurves = (int)rhino_overlay_features_flags.isocurves,
    Edges = (int)rhino_overlay_features_flags.edges,
    Text = (int)rhino_overlay_features_flags.text,
    Curves = (int)rhino_overlay_features_flags.curves,
    Annotations = (int)rhino_overlay_features_flags.annotations,
    SubDWires = (int)rhino_overlay_features_flags.subd_wires,
    SectionFill = (int)rhino_overlay_features_flags.section_fill,
    SectionBoundary = (int)rhino_overlay_features_flags.section_boundary,
}

[Description("What a viewport shows of its document: the state of the model, the objects visible in that view and the planes that cut it")]
public sealed record ViewportScene(uint Document, Guid Viewport, DocumentStamp Model, HashSet<Guid> Objects, HashMap<Guid, uint> Clipping) {
    public static IO<ViewportScene> Of(RhinoDoc doc, ViewportTarget target) => DocumentStamp.Of(doc).Bind(model => Shown(doc, target, model));

    [Description("Fails once the viewport shows something else. The mark follows the model from before the scene was read, and spares reading all of it again")]
    public IO<Unit> Unchanged(RhinoDoc doc, DocumentMark mark)
        => mark.Stamp.Bind(model => Shown(doc, Viewport, model))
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

[Description("Views as pictures: as they are shown, or from cameras, in a mode and at a size of their own. It goes to a picture file or a film, and on a Mac to a reader of its layers")]
public sealed record ViewportCapture(ViewportSet Views) {
    private static readonly NodaTime.Duration s_pause = NodaTime.Duration.FromMilliseconds(50);

    [Description("Each view is taken from every camera in turn, at the camera's size")]
    public Seq<CameraView> Cameras { get; init; }

    public Option<Size> Pixels { get; init; }

    [Description("Dots per inch written to a picture file, which give it its size on paper")]
    public Option<double> Density { get; init; }

    [Description("Mode of the picture. A renderer runs on its own pipeline and leaves the view in its current mode")]
    public Option<Guid> Mode { get; init; }

    [Description("Draws an edited mode with any camera. Outside native capture the draft is registered in memory only until the picture is taken. An owner names the plug-in whose mode is edited")]
    public Option<(DisplayModeDefinition Definition, Option<Guid> Owner)> Style { get; init; }

    [Description("Edits of the mode's attributes for this picture alone")]
    public Seq<Step<DisplayPipelineAttributes>> Steps { get; init; }

    [Description("Leaves out what lies behind the model, so the picture is clear there")]
    public bool Transparent { get; init; }

    [Description("Draws lines, points and text wider in a picture larger than the view, and finer in a smaller one")]
    public bool ScaleScreenItems { get; init; } = true;

    [Description("Passes of a renderer, its own number without one")]
    public Option<int> Samples { get; init; }

    [Description("What plug-ins draw over the model. A renderer's picture always has it")]
    public bool IncludesPlugInDrawing { get; init; } = true;

    public PictureTiles Tiles { get; init; } = new(4_096);

    [Description("What the viewport must still show, read once and given to each capture that has to agree with the others, in another mode or from another camera")]
    public Option<ViewportScene> Scene { get; init; }

    // --- [READING]

    [Description("One view from one camera, drawn in one piece")]
    [SupportedOSPlatform("macos")]
    public IO<T> Whole<T>(RhinoDoc doc, Func<ViewTile, IO<T>> read)
        => (this with { Tiles = new PictureTiles(int.MaxValue) }).Read(doc, read).Bind(parts => IO.lift(Fault.Unless(parts.Count is 1, RhinoReason.Mismatched, parts.Count).Map(_ => parts[0])));

    [Description("Reads each picture tile by tile, in rows from the top. Rhino answers its other documents between two tiles and while a renderer works on one, and an edit of what the viewport shows ends the capture")]
    [SupportedOSPlatform("macos")]
    public IO<Seq<T>> Read<T>(RhinoDoc doc, Func<ViewTile, IO<T>> read)
        => Viewports.Resolve(doc, Views).Map(static rows => rows.Map(static row => row.Id).Strict()).Bind(views => views.MapM(view => Drawn(doc, view, read))).Map(static parts => parts.Flatten().Strict()).Bracket();

    [Description("Lines of the model from a camera of its own, alone or laid over a picture of the camera's size in RGBA. A viewport gives them its own layers and clipping")]
    [SupportedOSPlatform("macos")]
    public static IO<T> Lines<T>(RhinoDoc doc, CameraView camera, Guid mode, OverlayFeatures features, Func<PixelView, T> read,
        Option<ReadOnlyMemory2D<byte>> over = default, Option<Guid> viewport = default)
        => (from sized in IO.lift(Fault.Unless(over.ForAll(picture => picture.Height == camera.Pixels.Height && picture.Width == (long)camera.Pixels.Width * sizeof(uint)),
                RhinoReason.Mismatched, camera.Pixels))
            from view in use(IO.lift(() => camera.In(doc.ModelUnits).Info()))
            from placed in IO.lift(() => viewport.Iter(id => view.Viewport.Id = id))
            from drawn in IO.lift(() => ViewTile.Laid(camera.Pixels, view, new rhino_view_capture {
                layer = rhino_view_layer.lines, features = (rhino_overlay_features_flags)features, mode = mode, document = doc.RuntimeSerialNumber,
            }, over, read))
            select drawn).Bracket().OnMainThread;

    private IO<(Seq<CameraView> Cameras, Guid Mode, bool Renders)> Shown(RhinoDoc doc, Guid view)
        => from stated in Viewports.With(doc, view, row => IO.lift(() =>
               from mode in (Mode || Style.Map(static style => style.Definition.Base) || Viewports.Mode(row.Viewport)).ToFin(Fault.Of(RhinoReason.Missing, row.Id))
               from cameras in Cameras.IsEmpty ? CameraView.Of(row.Viewport, doc).Map(static own => Seq(own)) : Fin.Succ(Cameras.Map(camera => camera.In(Viewports.Units(doc, row.Viewport))).Strict())
               from sized in cameras.Traverse(camera => Pixels.Map(size => camera.Sized(size)).IfNone(camera)).As()
               select (Cameras: sized, Mode: mode)))
           from renders in DisplayModes.With(stated.Mode, static mode => IO.lift(() => DisplayModes.HostsRenderer(mode)))
           select (stated.Cameras, stated.Mode, renders);

    [SupportedOSPlatform("macos")]
    private IO<Seq<T>> Drawn<T>(RhinoDoc doc, Guid view, Func<ViewTile, IO<T>> read)
        => (from sampled in IO.lift(Fault.Unless(Samples.ForAll(static count => count > 0), RhinoReason.OutOfRange, Samples))
            from shown in Shown(doc, view)
            from parts in IO.lift(shown.Cameras.Traverse(camera => Tiles.Of(camera.Pixels).Map(tiles => tiles.Map(part => (Camera: camera, Part: part)).Strict())).As()).Map(static rows => rows.Flatten().Strict())
            let lasting = shown.Renders || parts.Count > 1
            from kept in lasting || Scene.IsSome ? Marked(doc, view).Map(Some) : IO.pure(Option<(DocumentMark Mark, ViewportScene Scene)>.None)
            let pause = kept.Filter(_ => shown.Renders).Map(held => IO.yieldFor(s_pause.ToTimeSpan())
                >> held.Mark.Stamp.Bind(model => IO.lift(Fault.Unless(model == held.Scene.Model, RhinoReason.Mismatched, (held.Scene.Document, held.Scene.Viewport)))))
            let settled = kept.Filter(_ => lasting).Map(held => MainLoop.Turn >> held.Scene.Unchanged(doc, held.Mark)).IfNone(unitIO)
            from taken in Styled(shown.Mode, draft => parts.MapM(row => Viewports.With(doc, view, port => Taken(doc, port, shown.Mode, draft, row.Camera, row.Part, pause, read))
                .Bind(value => settled.Map(_ => value))))
            select taken).Bracket();

    private IO<(DocumentMark Mark, ViewportScene Scene)> Marked(RhinoDoc doc, Guid view)
        => from mark in DocumentMark.Since(doc)
           from scene in mark.Stamp.Bind(model => ViewportScene.Shown(doc, view, model))
           from agreed in IO.lift(Fault.Unless(Scene.ForAll(held => held == scene), RhinoReason.Mismatched, view))
           select (mark, scene);

    private Seq<Step<DisplayPipelineAttributes>> Edits
        => Transparent ? Steps.Add(Step.Set(static (DisplayPipelineAttributes style) => style.FillMode, DisplayPipelineAttributes.FrameBufferFillMode.Transparent)) : Steps;

    private IO<T> Styled<T>(Guid mode, Func<DisplayModeDescription?, IO<T>> read, Option<int> samples = default) {
        (DisplayModeDefinition definition, Option<Guid> owner) = Style.IfNone(() => (new DisplayModeDefinition(nameof(ViewportCapture), mode) { AsRegistered = true }, None));
        Seq<Step<DisplayPipelineAttributes>> edits = Edits + samples.Map(static count => Step.Set(static (DisplayPipelineAttributes style) => style.RealtimeRenderPasses, count)).ToSeq();
        return Style.IsNone && edits.IsEmpty ? read(null) : DisplayModes.Preview(definition with {
            Steps = definition.Steps.Add(Step.Write<DisplayModeDescription>(draft => EditStage.InPlace<DisplayPipelineAttributes>().Apply(draft.DisplayAttributes, edits).Map(unit))),
        }, read, owner);
    }

    [SupportedOSPlatform("macos")]
    private IO<T> Taken<T>(
        RhinoDoc doc, ViewportRef port, Guid mode, DisplayModeDescription? draft, CameraView whole, PictureTile part, Option<IO<Unit>> pause, Func<ViewTile, IO<T>> read)
        => (from camera in IO.lift(() => whole.Cropped(part.Area))
            from drawn in IO.lift(() => whole.Cropped(part.Drawn))
            from view in use(() => new ViewInfo(port.Viewport))
            from posed in IO.lift(() => drawn.Write(view))
            let request = new rhino_view_capture {
                viewport = port.Id, mode = mode, document = doc.RuntimeSerialNumber, samples = Samples.IfNone(0), conduits = IncludesPlugInDrawing || pause.IsSome,
                screen_scale = ScaleScreenItems ? Enlarged(whole.Pixels, port.Viewport.Size) : 1f,
            }
            from render in pause.Traverse(wait => Once(ViewTile.Render(part.Area, view, request, draft)).Map(started => (Started: started, Pause: wait))).As()
            from value in read(new ViewTile(whole.Pixels, camera, part, view, draft, request, render))
            select value).Bracket();

    private static float Enlarged(Size picture, Size shown)
        => ((float)picture.Width / shown.Width, (float)picture.Height / shown.Height) switch {
            ( > 1f and var across, > 1f and var down) => float.Min(across, down),
            ( < 1f and var across, < 1f and var down) => float.Max(across, down),
            _ => 1f,
        };

    private static IO<IO<rhino_handle>> Once(IO<rhino_handle> start)
        => from scope in IO.env
           from held in IO.lift(static () => Atom(Option<rhino_handle>.None))
           select held.ValueIO.Bind(found => found.Match(
               Some: IO.pure,
               None: () => start.Scoped(Some(scope)).Bind(render => held.SwapIO(_ => Some(render)).Map(_ => render))));

    // --- [PICTURES]

    internal IO<Seq<IO<(Bitmap Bitmap, Option<double> Density)>>> Pictures(RhinoDoc doc)
        => (from rows in Viewports.Resolve(doc, Views)
            from pictures in toSeq(rows.DistinctBy(static row => row.View.RuntimeSerialNumber)).Strict().MapM(row => Shown(doc, row.Id).Map(shown => shown.Cameras.Map(camera =>
                use(Native.Available && row.View is not RhinoPageView ? Joined(doc, row.Id, camera) : Hosted(row, shown.Mode, camera)).Map(bitmap => (Bitmap: bitmap, Density))).Strict()))
            select pictures.Flatten().Strict()).OnMainThread;

    [SupportedOSPlatform("macos")]
    private IO<Bitmap> Joined(RhinoDoc doc, ViewportTarget view, CameraView camera)
        => Scopes.Transfer(() => new Bitmap(camera.Pixels.Width, camera.Pixels.Height, PixelFormat.Format32bppArgb), picture =>
            (this with { Views = view, Cameras = [camera], Pixels = None }).Read(doc, tile => tile.Picture((pixels, _) => pixels.Write(picture, tile.Area.Location)).Bind(static written => IO.lift(written)))
                .Map(_ => picture));

    private IO<Bitmap> Hosted(ViewportRef row, Guid mode, CameraView camera)
        => (from possible in IO.lift(Fault.Unless(IncludesPlugInDrawing, RhinoReason.Unsupported, nameof(IncludesPlugInDrawing)))
            from sampled in IO.lift(Fault.Unless(Samples.ForAll(static count => count > 0), RhinoReason.OutOfRange, Samples))
            from picture in Styled(mode, draft =>
                from id in draft is null ? IO.pure(mode) : Scopes.Acquired(IO.lift(() => {
                    draft.InMenu = false;
                    return Conversions.Present(DisplayModeDescription.AddDisplayMode(draft)).ToFin(Fault.Of(RhinoReason.Declined, mode));
                }), ModeStore.Delete)
                from viewport in use(() => new RhinoViewport(row.Viewport) { LockedProjection = false })
                from shown in DisplayModes.Select(viewport, id)
                from posed in IO.lift(() => camera.Write(viewport))
                from settings in use(() => new ViewCaptureSettings(row.View, camera.Pixels, PagePrint.PointsPerInch) {
                    DrawBackground = !Transparent, DrawGrid = viewport.ConstructionGridVisible, DrawAxis = viewport.ConstructionAxesVisible,
                    ApplyDisplayModeThicknessScales = true, UsePrintWidths = false,
                })
                from bound in IO.lift(() => {
                    settings.SetViewport(viewport);
                    settings.Document = row.View.Document;
                    PagePrint.ScaleItems(settings, ScaleScreenItems ? Enlarged(camera.Pixels, row.Viewport.Size) : 1d);
                })
                from bitmap in Calls.Of(() => ViewCapture.CaptureToBitmap(settings))
                select bitmap, Samples)
            select picture).Bracket().OnMainThread;
}

[Description("A part of a view as it is captured. Each layer lies where the part does in the whole picture")]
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
    public unsafe IO<T> Depth<T>(LengthUnit unit, Func<ReadOnlySpan2D<float>, T> read)
        => Drawn<T>(_request with { layer = rhino_view_layer.depth }, image => image.distances is null
            ? Fault.Of(RhinoReason.Missing, Area)
            : read(Measured(image.distances, (float)LengthUnit.Scale(Camera.Unit, in unit))));

    private unsafe ReadOnlySpan2D<float> Measured(float* distances, float scale) {
        float[] depths = GC.AllocateUninitializedArray<float>(_part.Drawn.Width * _part.Drawn.Height);
        for (int index = 0; index < depths.Length; index++)
            depths[index] = distances[index] * scale;
        return new ReadOnlySpan2D<float>(depths, _part.Drawn.Height, _part.Drawn.Width).Slice(Area.Y - _part.Drawn.Y, Area.X - _part.Drawn.X, Area.Height, Area.Width);
    }

    private IO<T> Drawn<T>(rhino_view_capture request, Func<rhino_view_image, Fin<T>> read) => IO.lift(() => Image(Area, _view, request, read, _draft)).OnMainThread;

    private IO<T> Rendered<T>(rhino_view_layer layer, Func<rhino_view_image, Fin<T>> read)
        => _render.Match(
            Some: render => render.Started.Bind(started => Finished(Area, started, layer, read)
                    .Bind(found => found.IsSome ? IO.pure(found) : render.Pause.Map(_ => found)).RepeatUntil(static found => found.IsSome))
                .Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, Area)))),
            None: () => Drawn(_request with { layer = layer }, read));

    private static Option<int> Taken(rhino_view_image image) => Conversions.Present(image.samples > 0, image.samples);

    private Fin<T> Kept<T>(rhino_view_image image, Func<PixelView, T> read)
        => PixelView.Read(image.pixels, drawn => read(drawn.Cropped(new Rectangle(Area.X - _part.Drawn.X, Area.Y - _part.Drawn.Y, Area.Width, Area.Height))));

    // --- [HOST]

    private static unsafe Fin<T> Image<T>(object subject, ViewInfo view, rhino_view_capture request, Func<rhino_view_image, Fin<T>> read, DisplayModeDescription? draft = null)
        => Native.Rows<rhino_view_image, Fin<T>>(subject, read, rows => {
            rhino_view_capture capture = Stated(view, request, draft);
            return DisplayNative.rhino_view_capture_read(&capture, *rows);
        }, view, draft).Bind(images => images.Head.ToFin(Fault.Of(RhinoReason.Missing, subject))).Bind(identity);

    internal static unsafe IO<rhino_handle> Render(object subject, ViewInfo view, rhino_view_capture request, DisplayModeDescription? draft)
        => Native.Acquire(subject, (session, render) => {
            rhino_view_capture capture = Stated(view, request, draft);
            return DisplayNative.rhino_view_render_start(session, &capture, render);
        });

    private static unsafe IO<Option<T>> Finished<T>(object subject, rhino_handle render, rhino_view_layer layer, Func<rhino_view_image, Fin<T>> read)
        => (from images in use(() => RowReceiver.Of(subject, read))
            from called in Native.Call<byte>(subject, (session, _) => DisplayNative.rhino_view_render_read(session, render, layer, images.Rows)).Try().Run().As()
            from found in IO.lift(images.Take(called).Found)
            from value in IO.lift(found.Traverse(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, subject)).Bind(identity)).As())
            select value).Bracket();

    internal static unsafe Fin<T> Laid<T>(Size size, ViewInfo view, rhino_view_capture request, Option<ReadOnlyMemory2D<byte>> over, Func<PixelView, T> read) {
        byte[] copied = GC.AllocateUninitializedArray<byte>(over.Match(Some: static picture => (int)picture.Length, None: static () => 0));
        over.Iter(picture => picture.Span.CopyTo(copied));
        fixed (byte* data = copied) {
            rhino_pixels picture = new() {
                data = data, length = (nuint)copied.Length, stride = (nuint)(size.Width * sizeof(uint)), region = new Rectangle(System.Drawing.Point.Empty, size),
                format = rhino_pixel_format.rgba8, pixel_size = sizeof(uint),
            };
            return Image(size, view, request with { lines_over = over.IsSome ? &picture : null }, image => PixelView.Read(image.pixels, read));
        }
    }

    private static unsafe rhino_view_capture Stated(ViewInfo view, rhino_view_capture request, DisplayModeDescription? draft)
        => request with { view = Viewed(view), description = draft is null ? null : (DisplayAttrsMgrListDesc*)draft.NonConstPointer() };

    private static unsafe rhino_render_view Viewed(ViewInfo view)
        => new() {
            viewport = (ON_Viewport*)Interop.NativeNonConstPointer(view.Viewport),
            blur = (rhino_focal_blur)view.FocalBlurMode,
            blur_distance = view.FocalBlurDistance,
            blur_aperture = view.FocalBlurAperture,
            blur_jitter = view.FocalBlurJitter,
            blur_samples = view.FocalBlurSampleCount,
        };
}
