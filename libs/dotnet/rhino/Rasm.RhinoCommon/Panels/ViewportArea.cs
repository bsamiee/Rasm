using System.Runtime.Versioning;
using Rasm.Editing;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.AppKit;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ViewportArea(RhinoDoc document, OverlayHost host, Func<RhinoView, bool> viewports, IO<HashMap<Key, Point3d>> readTargets,
    IO<Seq<BoundingBox>> readSubjects, Ref<HashMap<uint, CameraSample>> pictures) : IDisposable {
    private sealed record ViewState(RhinoView View) {
        internal Key Key { get; } = new Key.Ordinal(View.RuntimeSerialNumber);
        internal Option<nint> Handle { get; } = OperatingSystem.IsMacOS() ? Viewports.Content(View) : Some(View.Handle);

        internal Option<CameraSample> Camera(HashMap<uint, CameraSample> pictures)
            => pictures.Find(View.RuntimeSerialNumber).Filter(sample => sample.Viewport == View.ActiveViewportID);
    }

    private sealed record Held(HashMap<Key, ViewState> Views = default, Seq<BoundingBox> Subjects = default, Seq<BoundingBox> MovingSelection = default,
        bool Moving = false, bool Holding = false);

    private sealed record Placement(HashMap<Key, StageRegion> Regions, HashMap<Key, (Point3d World, SKPoint Screen)> Targets, Option<Key> Active);

    private readonly EnvIO _watched = EnvIO.New(token: CancellationToken.None);
    private readonly Atom<Held> _held = Atom(new Held());

    private readonly Ref<HashMap<Key, (LuminanceRange Shades, Option<CameraSample> Camera)>> _underlays =
        Ref(HashMap<Key, (LuminanceRange, Option<CameraSample>)>());

    private readonly Atom<Placement> _placed = Atom(new Placement([], [], None));
    private readonly Option<HostSession> _owner = Session.Current.ToOption();

    private bool _composing;
    private FramedPanes? _frames;
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);

    internal FramedPanes Frames => _frames ??= new FramedPanes(document, viewports, signal => _answer(signal), () => _placed.Value.Targets, _owner);

    internal Option<Key> Active => _placed.Value.Active;

    // --- [LIFECYCLE]

    internal static IO<ViewportArea> Open(RhinoDoc doc, OverlayHost host, Func<RhinoView, bool> viewports, IO<HashMap<Key, Point3d>> targets, IO<Seq<BoundingBox>> subjects,
        Ref<HashMap<uint, CameraSample>> pictures)
        => Scopes.Transfer(() => new ViewportArea(doc, host, viewports, targets, subjects, pictures),
            static area => (area.Watches >> area.Covered >> area.Aimed).Scoped(Some(area._watched)).Map(_ => area));

    private IO<Unit> Watches
        => from keys in OperatingSystem.IsWindows() && host is EtoPaneHost eto
               ? CoveredWindows.Keys(window => WidgetShortcuts.Accepts(document) && document.Views.ActiveView is { } view
                   && view.Handle == window && Of(view).IsSome, eto.Keyed)
               : unitIO
           from viewed in (Viewports.Topology.In(document).Signal() + DocumentEvents.ViewsReady.In(document).Signal()
                   + Viewports.Framed(document).Distinct(static view => view.RuntimeSerialNumber, static view => view.Floating).Signal())
               .Signal(perTurn: true).Within(_ => Covered)
           from selected in (DocumentEvents.SelectionChanged.In(document).Signal() + DocumentEvents.ObjectsTransformed.In(document).Signal()).Signal(perTurn: true).Within(_ => Aimed)
           from faced in (Viewports.Activated.In(document).Signal() + Viewports.DetailChanged.In(document).Signal() + DocumentEvents.Activated.In(document).Signal()
                   + Viewports.ProjectionChanged.In(document).Choose(args => Optional(args.Viewport?.ParentView).Filter(view => !view.InDynamicViewChange).Bind(Of)).Signal())
               .Signal(perTurn: true).Within(_ => Restaged)
           from pictured in (HostEvent.Of(pictures).Signal() + RhinoAppearance.Changed + Viewports.ModeSwitched.In(document).Signal() + DisplayModes.Changed.Signal())
               .Signal(perTurn: true).Within(_ => Underlaid)
           let drawing = HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.DrawForeground += handler, static handler => DisplayPipeline.DrawForeground -= handler)
               .Choose(args => Optional(args.Viewport?.ParentView).Bind(Of))
           from dragged in drawing.Choose(_ => Some(Selected(moving: true)))
               .PerTurn(Seq<BoundingBox>(), static (_, latest) => latest)
               .Choose(boxes => Conversions.Present(boxes != _held.Value.MovingSelection, boxes))
               .Within(boxes => _held.SwapIO(prior => prior with { MovingSelection = boxes }).Bind(_ => Restaged))
           from moving in drawing
               .Choose(_ => Some(_held.Value.Views.Exists(static (_, state) => state.View.InDynamicViewChange)).Filter(moves => moves != _held.Value.Moving))
               .Within(moves => _held.SwapIO(prior => prior with { Moving = moves }).Bind(_ => Restaged))
           from holding in ShownWidget.Holding(document).Within(holds => _held.SwapIO(prior => prior with { Holding = holds }).Bind(_ => Restaged))
           select unit;

    // --- [SIGNALS]

    internal IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => ignore(_answer = answer));

    private IO<Unit> Restaged => host.Stage.Bind(Staged).Bind(stage => _answer(stage)).Map(unit);

    internal IO<Unit> Aimed
        => from stated in readSubjects
           let subjects = stated.IsEmpty ? Selected(moving: false) : stated
           from _ in _held.SwapIO(prior => prior with { Subjects = subjects })
           from staged in Restaged
           select unit;

    private Seq<BoundingBox> Selected(bool moving)
        => Conversions.Rows(document.Objects.GetSelectedObjects(includeLights: false, includeGrips: false)).Choose(item =>
            item.HasDynamicTransform && item.GetDynamicTransform(out Transform moved) ? Conversions.Present(item.Geometry.GetBoundingBox(moved))
                : moving ? None : Conversions.Present(item.Geometry.GetBoundingBox(accurate: false))).Strict();

    // --- [COVERS]

    private IO<Unit> Covered
        => from views in IO.lift(() => toSeq(document.Views.GetViewList(ViewTypeFilter.All)).Filter(viewports).Map(static view => new ViewState(view)).Strict())
           from _ in _held.SwapIO(prior => prior with {
               Views = toHashMap(views.Map(static state => (state.Key, state))),
               Moving = views.Exists(static state => state.View.InDynamicViewChange),
           })
           from covered in host.Cover(toSeq(views.OrderBy(static state => state.View.Floating))
               .Choose(static state => state.Handle.Map(handle => new CoveredView(state.Key, handle))).Strict())
           from underlaid in Underlaid
           select unit;

    private IO<Unit> Underlaid
        => from held in _held.ValueIO
           from current in pictures.ValueIO
           let next = held.Views.Map(state => (Shades: Shaded(state.View), Camera: state.Camera(current)))
           from prior in _underlays.Exchange(_ => next)
           from laid in toSeq(held.Views.Values).IterM(state => next.Find(state.Key).Filter(under => prior.Find(state.Key) != Some(under))
               .Traverse(under => Laid(state, under.Shades, under.Camera)).As().Map(unit))
           select unit;

    private IO<Unit> Laid(ViewState state, LuminanceRange shades, Option<CameraSample> camera)
        => IO.lift(() => new Underlay(
                Some(camera.Bind(static sample => sample.Tones).Match<ToneField>(Some: grid => grid with { Outside = Some(shades) }, None: () => new ToneField.Uniform(shades))),
                OperatingSystem.IsMacOS() ? Pictured(state, camera) : None))
            .Transferring(underlay => host.Beneath(state.Key, underlay), static underlay => IO.lift(underlay.Dispose));

    [SupportedOSPlatform("macos")]
    private static Option<(ImageSource Source, SKRect Frame)> Pictured(ViewState state, Option<CameraSample> camera)
        => from sample in camera
           from surface in sample.Surface
           from view in state.Handle.Bind(Viewports.Viewed)
           let frame = surface.Frame
           let size = new SKSize((float)view.Bounds.Width, (float)view.Bounds.Height)
           from held in surface.Picture.Retain()
           from source in MetalImages.Backed(held.Texture, held, surface.ColorSpace).ToOption()
           select (Source: source, Frame: SKRect.Create(frame.Left * size.Width, frame.Top * size.Height, frame.Width * size.Width, frame.Height * size.Height));

    private static LuminanceRange Shaded(RhinoView view) {
        using DisplayModeDescription? display = view.ActiveViewport.DisplayMode;
        Seq<System.Drawing.Color> colors = Optional(display).Map(static held => {
            DisplayPipelineAttributes mode = held.DisplayAttributes;
            mode.GetFill(out System.Drawing.Color topLeft, out System.Drawing.Color bottomLeft, out System.Drawing.Color topRight, out System.Drawing.Color bottomRight);
            Seq<System.Drawing.Color> fill = mode.FillMode switch {
                DisplayPipelineAttributes.FrameBufferFillMode.SolidColor => [topLeft],
                DisplayPipelineAttributes.FrameBufferFillMode.Gradient2Color => [topLeft, bottomLeft],
                DisplayPipelineAttributes.FrameBufferFillMode.Gradient4Color => [topLeft, bottomLeft, topRight, bottomRight],
                DisplayPipelineAttributes.FrameBufferFillMode.DefaultColor => [AppearanceSettings.ViewportBackgroundColor],
                DisplayPipelineAttributes.FrameBufferFillMode.Bitmap or DisplayPipelineAttributes.FrameBufferFillMode.Renderer
                    or DisplayPipelineAttributes.FrameBufferFillMode.Transparent => [],
            };
            return fill.IsEmpty ? fill : fill.Add(mode.ObjectColor);
        }).IfNone(static () => Seq(AppearanceSettings.ViewportBackgroundColor));
        return LuminanceRange.Covering(colors.Distinct().Map(static color => RhinoTheme.ToUnicolour(color).RelativeLuminance)).IfNone(LuminanceRange.Full);
    }

    // --- [STAGE]

    internal IO<Stage> Staged(Stage measured)
        => from held in _held.ValueIO
           from active in IO.lift(() => Optional(document.Views.ActiveView).Bind(Of))
           from targets in readTargets
           let axes = Appearance.WorldAxesIconSize.ToOption()
           let regions = measured.Regions.Map(region => held.Views.Find(region.Key).Map(state => region with {
               Occupied = region.Occupied + Occupied(state, region, axes),
               Subjects = region.Subjects + Placed(held.MovingSelection.IsEmpty ? held.Subjects : held.MovingSelection, state.View, region),
               Available = state.View is RhinoPageView { PageIsActive: false } page
                   ? Some(SKRect.Intersect(region.Frame, At(page, region, page.ActiveViewport.Bounds))) : region.Available,
           }).IfNone(region)).Strict()
           let indexed = toHashMap(regions.Map(static region => (region.Key, region)))
           let projected = (from key in active
                            where !targets.IsEmpty
                            from state in held.Views.Find(key)
                            from region in indexed.Find(key)
                            let client = state.View.ClientRectangle
                            from screen in Viewports.ScreenTransform(state.View.ActiveViewport)
                            select toHashMap(toSeq(targets.AsIterable()).Choose(row => Viewports.ClientPoint(screen, row.Value)
                                .Map(point => (row.Key, (World: row.Value, Screen: At(client, region, point))))))).IfNone([])
           from placed in _placed.SwapIO(_ => new Placement(indexed, projected, active))
           select measured with { Regions = regions, ActiveRegion = active, Moving = held.Moving, Holding = held.Holding, Targets = projected.Map(static target => target.Screen) };

    private static Seq<SKRect> Placed(Seq<BoundingBox> subjects, RhinoView view, StageRegion region) {
        if (subjects.IsEmpty) return [];
        RhinoViewport viewport = view.ActiveViewport;
        System.Drawing.Rectangle client = view.ClientRectangle;
        return Viewports.ScreenTransform(viewport).Match(Some: Project, None: () => Seq(region.Frame));

        Seq<SKRect> Project(Transform screen) {
            Option<Plane> camera = viewport.IsPerspectiveProjection ? Some(new Plane(viewport.CameraLocation, viewport.CameraDirection)) : None;
            return subjects.Filter(viewport.IsVisible).Map(box => camera.Exists(plane => plane.DistanceTo(box, out double near, out _) && near <= 0d)
                || !box.Transform(screen)
                ? region.Frame
                : SKRect.Intersect(region.Frame, At(client, region, new Point2d(box.Min), new Point2d(box.Max))))
                .Filter(static frame => frame.Width > 0f || frame.Height > 0f).Strict();
        }
    }

    private static Seq<SKRect> Occupied(ViewState state, StageRegion region, Option<float> axes)
        => (OperatingSystem.IsMacOS() ? Subviews(state, region.Frame) : [])
            + axes.Filter(_ => state.View.ActiveViewport.WorldAxesVisible)
                .Map(side => At(state.View, region, new System.Drawing.RectangleF(0f, state.View.ClientRectangle.Height - side, side, side))).ToSeq();

    [SupportedOSPlatform("macos")]
    private static Seq<SKRect> Subviews(ViewState state, SKRect frame)
        => state.Handle.Bind(Viewports.Viewed).ToSeq().Bind(view => toSeq(view.Subviews).Filter(static subview => !subview.Hidden)
            .Map(subview => view.ConvertRectFromView(subview.Bounds, subview))
            .Map(rect => SKRect.Create(
                frame.Left + (float)rect.X,
                frame.Top + (float)(view.IsFlipped ? rect.Y : view.Bounds.Height - rect.Bottom),
                (float)rect.Width,
                (float)rect.Height)));

    // --- [PLACES]

    internal Option<StageRegion> Region(RhinoView view) => _placed.Value.Regions.Find(new Key.Ordinal(view.RuntimeSerialNumber));
    internal Option<SKRect> Window(Option<Key> region) => region.Bind(_placed.Value.Regions.Find).Bind(static held => held.Window);
    private Option<Key> Of(RhinoView view) => Some<Key>(new Key.Ordinal(view.RuntimeSerialNumber)).Filter(_held.Value.Views.ContainsKey);

    private static SKRect At(RhinoView view, StageRegion region, System.Drawing.RectangleF bounds)
        => At(view.ClientRectangle, region, new Point2d(bounds.Left, bounds.Top), new Point2d(bounds.Right, bounds.Bottom));

    private static SKRect At(System.Drawing.Rectangle client, StageRegion region, Point2d from, Point2d to) {
        SKPoint start = At(client, region, from);
        SKPoint end = At(client, region, to);
        return new SKRect(start.X, start.Y, end.X, end.Y);
    }

    internal static SKPoint At(RhinoView view, StageRegion region, Point2d client)
        => At(view.ClientRectangle, region, client);

    private static SKPoint At(System.Drawing.Rectangle bounds, StageRegion region, Point2d client)
        => bounds switch {
            { Width: > 0, Height: > 0 } size => new SKPoint(region.Frame.Left + (float)client.X * region.Frame.Width / size.Width,
                region.Frame.Top + (float)client.Y * region.Frame.Height / size.Height),
            _ => region.Frame.Location,
        };

    // --- [CAPTURES]

    internal Option<System.Drawing.Bitmap> Capture(ViewCaptureSettings settings) {
        _composing = true;
        try {
            return Optional(ViewCapture.CaptureToBitmap(settings));
        } finally {
            _composing = false;
        }
    }

    internal IO<Unit> Captured(IO<Presentation> presented)
        => new ViewConduit(document) {
            Graphics = Atom(Seq<Graphic>(new Graphic.Custom(static () => BoundingBox.Empty, display => Session.Run(Captured(presented, display), owner: _owner)) { Stage = GraphicStage.Foreground })),
            Views = [new ViewportSet.Every(ViewTypeFilter.All, Details: false)],
        }.Enable(new Redraw.Silent());

    private IO<Unit> Captured(IO<Presentation> presented, DisplayPipeline display)
        => !_composing && (display.IsInViewCapture || display.IsPrinting)
            ? Optional(display.Viewport?.ParentView).Filter(viewports).Bind(Region)
                .Filter(static region => region.Frame.Width > 0f)
                .Traverse(region => presented.Bind(shown =>
                    Drawn(display, region, shown.Panes.Filter(static pane => pane.Captured && pane.Visible && !pane.Frame.IsEmpty).Strict()))).As().Map(unit)
            : unitIO;

    private IO<Unit> Drawn(DisplayPipeline display, StageRegion region, Seq<PresentedPane> panes) {
        (float span, SKPoint corner) = display.IsInTiledDraw(out System.Drawing.Size full, out System.Drawing.Rectangle tile)
            ? (full.Width, new SKPoint(tile.X, tile.Y))
            : (display.FrameSize.Width, SKPoint.Empty);
        float scale = span / region.Frame.Width;
        SKRect window = SKRect.Create(display.FrameSize.Width, display.FrameSize.Height);
        bool framed = panes.Exists(static pane => pane.Plane == PanePlane.Framed);
        return panes.IsEmpty ? unitIO
            : (from printed in framed && OperatingSystem.IsMacOS() ? Printed(display) : IO.pure(framed && display.IsPrinting)
               let frame = SKRect.Create(region.Frame.Left + corner.X / scale, region.Frame.Top + corner.Y / scale, window.Width / scale, window.Height / scale)
               from behind in Optional(display.FrameBuffer).Traverse(bitmap => use(() => bitmap).Bind(held => use(BitmapImages.Of(held)))).As()
               from renderer in use(PaneRaster.OpenRenderer)
               from drawn in panes.Filter(pane => (pane.Plane == PanePlane.Above && Window(pane.Region) == region.Window) || (pane.Plane == PanePlane.Framed && printed))
                   .Map(pane => (Pane: pane, Frame: SKRect.Create(
                       (pane.Frame.Left - region.Frame.Left) * scale - corner.X,
                       (pane.Frame.Top - region.Frame.Top) * scale - corner.Y,
                       pane.Frame.Width * scale, pane.Frame.Height * scale)))
                   .Filter(placed => placed.Frame.IntersectsWith(window))
                   .IterM(placed => Drawn(display, renderer, placed.Pane, SKRectI.Ceiling(placed.Frame, outwards: true), scale, behind.Map(image => (image, frame))))
               select drawn).Bracket();
    }

    private static IO<Unit> Drawn(DisplayPipeline display, PaneRenderer renderer, PresentedPane pane, SKRectI pixels, float scale, Option<(SKImage Image, SKRect Frame)> behind)
        => use(PaneRaster.Of(renderer, pane, scale, behind))
            .Bind(raster => IO.lift(() => display.DrawBitmap(raster.Image, pixels.Left, pixels.Top, pixels.Width, pixels.Height)))
            .Bracket();

    [SupportedOSPlatform("macos")]
    private IO<bool> Printed(DisplayPipeline display) => MetalFrame.Read(display, document.ModelAbsoluteTolerance).Map(static frame => frame.Printing);

    // --- [CLEANUP]

    public void Dispose() => Calls.Disposed<IDisposable?>([_watched, _frames]);
}
