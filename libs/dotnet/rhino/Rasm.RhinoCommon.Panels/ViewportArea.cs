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

internal sealed class ViewportArea : IDisposable {
    private sealed record ViewState(RhinoView View) {
        internal Key Key { get; } = new Key.Ordinal(View.RuntimeSerialNumber);
        internal Option<nint> Handle { get; } = OperatingSystem.IsMacOS() ? Viewports.Content(View) : Some(View.Handle);
        internal LuminanceRange Shades { get; init; } = Shaded(View);

        internal Option<CameraSample> Camera(HashMap<uint, CameraSample> pictures)
            => pictures.Find(View.RuntimeSerialNumber).Filter(sample => sample.Viewport == View.ActiveViewportID);
    }

    private sealed record Held {
        internal HashMap<Key, ViewState> Views { get; init; }
        internal HashMap<Key, (LuminanceRange Shades, Option<CameraSample> Camera)> Underlays { get; init; }
        internal Seq<BoundingBox> Subjects { get; init; }
        internal Seq<BoundingBox> MovingSelection { get; init; }
        internal bool Moving { get; init; }
        internal bool Holding { get; init; }
    }

    private sealed record Placement {
        internal HashMap<Key, StageRegion> Regions { get; init; }
        internal HashMap<Key, (Point3d World, SKPoint Screen)> Targets { get; init; }
        internal Option<Key> Active { get; init; }
    }

    private readonly RhinoDoc _doc;
    private readonly OverlayHost _host;
    private readonly Func<RhinoView, bool> _viewports;
    private readonly IO<HashMap<Key, Point3d>> _targets;
    private readonly IO<Seq<BoundingBox>> _subjects;
    private readonly Ref<HashMap<uint, CameraSample>> _pictures;
    private readonly EnvIO _watched = EnvIO.New(token: CancellationToken.None);
    private readonly Atom<Held> _held = Atom(new Held());
    private readonly Atom<Placement> _placed = Atom(new Placement());
    private bool _composing;
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);

    private ViewportArea(RhinoDoc doc, OverlayHost host, Func<RhinoView, bool> viewports, IO<HashMap<Key, Point3d>> targets, IO<Seq<BoundingBox>> subjects,
        Ref<HashMap<uint, CameraSample>> pictures) {
        (_doc, _host, _viewports, _targets, _subjects, _pictures) = (doc, host, viewports, targets, subjects, pictures);
        Frames = new FramedPanes(doc, viewports, Sent, key => _placed.Value.Targets.Find(key));
    }

    internal FramedPanes Frames { get; }

    internal Option<Key> Active => _placed.Value.Active;

    // --- [LIFECYCLE]

    internal static IO<ViewportArea> Open(RhinoDoc doc, OverlayHost host, Func<RhinoView, bool> viewports, IO<HashMap<Key, Point3d>> targets, IO<Seq<BoundingBox>> subjects,
        Ref<HashMap<uint, CameraSample>> pictures)
        => Scopes.Transfer(() => new ViewportArea(doc, host, viewports, targets, subjects, pictures),
            static area => (area.Watches >> area.Covered >> area.Aimed).Scoped(Some(area._watched)).Map(_ => area));

    private IO<Unit> Watches
        => from viewed in (Viewports.Topology.In(_doc).Signal() + DocumentEvents.ViewsReady.In(_doc).Signal()
                   + Viewports.Framed(_doc).Distinct(static view => view.RuntimeSerialNumber, static view => view.Floating).Signal())
               .PerTurn().Within(_ => Covered)
           from selected in (DocumentEvents.SelectionChanged.In(_doc).Signal() + DocumentEvents.ObjectsTransformed.In(_doc).Signal()).PerTurn().Within(_ => Aimed)
           from faced in (Viewports.Activated.In(_doc).Signal() + Viewports.DetailChanged.In(_doc).Signal() + DocumentEvents.Activated.In(_doc).Signal()
                   + Viewports.ProjectionChanged.In(_doc).Choose(args => Optional(args.Viewport?.ParentView).Filter(view => !view.InDynamicViewChange).Bind(Of)).Signal())
               .PerTurn().Within(_ => Restaged)
           from pictured in HostEvent.Of(_pictures).Signal().PerTurn().Within(_ => Underlaid)
           from shaded in (RhinoAppearance.Changed + Viewports.ModeSwitched.In(_doc).Signal() + DisplayModes.Changed.Signal()).PerTurn().Within(_ =>
               _held.SwapIO(static prior => prior with { Views = prior.Views.Map(static state => state with { Shades = Shaded(state.View) }) }).Bind(_ => Underlaid))
           let drawing = HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.DrawForeground += handler, static handler => DisplayPipeline.DrawForeground -= handler)
               .Choose(args => Optional(args.Viewport?.ParentView).Bind(Of))
           from dragged in drawing.Choose(_ => Some(Selected(moving: true)).Filter(boxes => boxes != _held.Value.MovingSelection))
               .PerTurn().Within(boxes => _held.SwapIO(prior => prior with { MovingSelection = boxes }).Bind(_ => Restaged))
           from moving in drawing
               .Choose(_ => Some(_held.Value.Views.Exists(static (_, state) => state.View.InDynamicViewChange)).Filter(moves => moves != _held.Value.Moving))
               .Within(moves => _held.SwapIO(prior => prior with { Moving = moves }).Bind(_ => Restaged))
           from holding in ShownWidget.Holding(_doc).Within(holds => _held.SwapIO(prior => prior with { Holding = holds }).Bind(_ => Restaged))
           select unit;

    // --- [SIGNALS]

    internal IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => ignore(_answer = answer));

    private IO<bool> Sent(HostSignal signal) => _answer(signal);

    private IO<Unit> Restaged => _host.Stage.Bind(Staged).Bind(stage => Sent(stage)).Map(static _ => unit);

    internal IO<Unit> Aimed
        => from stated in _subjects
           let subjects = stated.IsEmpty ? Selected(moving: false) : stated
           from held in _held.ValueIO
           from staged in when(held.Subjects != subjects, _held.SwapIO(prior => prior with { Subjects = subjects }).Bind(_ => Restaged)).As()
           select unit;

    private Seq<BoundingBox> Selected(bool moving)
        => Conversions.Rows(_doc.Objects.GetSelectedObjects(false, false)).Choose(item =>
            item.HasDynamicTransform && item.GetDynamicTransform(out Transform moved) ? Conversions.Present(item.Geometry.GetBoundingBox(moved))
                : moving ? None : Conversions.Present(item.Geometry.GetBoundingBox(accurate: false))).Strict();

    // --- [COVERS]

    private IO<Unit> Covered
        => from views in IO.lift(() => toSeq(_doc.Views.GetViewList(ViewTypeFilter.All)).Filter(_viewports).Map(static view => new ViewState(view)).Strict())
           from held in _held.SwapIO(prior => prior with {
               Views = toHashMap(views.Map(static state => (state.Key, state))),
               Moving = views.Exists(static state => state.View.InDynamicViewChange),
           })
           from covered in _host.Cover(toSeq(views.OrderBy(static state => state.View.Floating))
               .Choose(static state => state.Handle.Map(handle => new CoveredView(state.Key, handle))).Strict())
           from underlaid in Underlaid
           select unit;

    private IO<Unit> Underlaid
        => from held in _held.ValueIO
           from pictures in _pictures.ValueIO
           let next = held.Views.Map(state => (state.Shades, Camera: state.Camera(pictures)))
           from kept in _held.SwapIO(prior => prior with { Underlays = next })
           from laid in toSeq(held.Views.Values).IterM(state => next.Find(state.Key).Filter(under => held.Underlays.Find(state.Key) != Some(under))
               .Traverse(under => Laid(state, under.Shades, under.Camera)).As().Map(static _ => unit))
           select unit;

    private IO<Unit> Laid(ViewState state, LuminanceRange shades, Option<CameraSample> camera)
        => IO.lift(() => new Underlay(
                Some(camera.Bind(static sample => sample.Tones).Match<ToneField>(Some: grid => grid with { Outside = Some(shades) }, None: () => new ToneField.Uniform(shades))),
                OperatingSystem.IsMacOS() ? Pictured(state, camera) : None))
            .Transferring(underlay => _host.Beneath(state.Key, underlay), static underlay => IO.lift(underlay.Dispose));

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
                _ => [AppearanceSettings.ViewportBackgroundColor],
            };
            return fill.Add(mode.ObjectColor);
        }).IfNone(static () => Seq(AppearanceSettings.ViewportBackgroundColor));
        return LuminanceRange.Covering(colors.Distinct().Map(static color => RhinoTheme.ToUnicolour(color).RelativeLuminance)).IfNone(LuminanceRange.Full);
    }

    // --- [STAGE]

    internal IO<Stage> Staged(Stage measured)
        => from held in _held.ValueIO
           from active in IO.lift(() => Optional(_doc.Views.ActiveView).Bind(Of))
           from targets in _targets
           let axes = Appearance.WorldAxesIconSize.ToOption()
           let regions = measured.Regions.Map(region => held.Views.Find(region.Key).Map(state => region with {
               Occupied = region.Occupied + Occupied(state, region, axes),
               Subjects = region.Subjects + Placed(held.MovingSelection.IsEmpty ? held.Subjects : held.MovingSelection, state.View, region),
               Available = state.View is RhinoPageView { PageIsActive: false } page ? Some(Detail(page, region)) : region.Available,
           }).IfNone(region)).Strict()
           let indexed = toHashMap(regions.Map(static region => (region.Key, region)))
           let projected = (from key in active
                            from state in held.Views.Find(key)
                            from region in indexed.Find(key)
                            select targets.Map(target => (World: target, Screen: At(state.View, region, state.View.ActiveViewport.WorldToClient(target))))).IfNone([])
           from placed in _placed.SwapIO(_ => new Placement { Regions = indexed, Targets = projected, Active = active })
           select measured with { Regions = regions, ActiveRegion = active, Moving = held.Moving, Holding = held.Holding, Targets = projected.Map(static target => target.Screen) };

    private static SKRect Detail(RhinoPageView page, StageRegion region) {
        System.Drawing.Rectangle bounds = page.ActiveViewport.Bounds;
        SKPoint start = At(page, region, new Point2d(bounds.Left, bounds.Top));
        SKPoint end = At(page, region, new Point2d(bounds.Right, bounds.Bottom));
        return SKRect.Intersect(region.Frame, new SKRect(start.X, start.Y, end.X, end.Y));
    }

    private static Seq<SKRect> Placed(Seq<BoundingBox> subjects, RhinoView view, StageRegion region)
        => subjects.Filter(box => view.ActiveViewport.IsVisible(box)).Map(box => SKRect.Intersect(region.Frame, Placed(view, region, box)))
            .Filter(static frame => frame.Width > 0f || frame.Height > 0f).Strict();

    private static SKRect Placed(RhinoView view, StageRegion region, BoundingBox box) {
        RhinoViewport viewport = view.ActiveViewport;
        Seq<Point3d> corners = toSeq(box.GetCorners()).Strict();
        Seq<SKPoint> client = corners.Map(corner => At(view, region, viewport.WorldToClient(corner))).Strict();
        return viewport.IsPerspectiveProjection && corners.Exists(corner => (corner - viewport.CameraLocation) * viewport.CameraDirection <= 0d)
            ? region.Frame
            : new SKRect(client.Min(static at => at.X), client.Min(static at => at.Y), client.Max(static at => at.X), client.Max(static at => at.Y));
    }

    private static Seq<SKRect> Occupied(ViewState state, StageRegion region, Option<float> axes)
        => (OperatingSystem.IsMacOS() ? Subviews(state, region.Frame) : [])
            + axes.Filter(_ => state.View.ActiveViewport.WorldAxesVisible).Map(side => LowerLeft(state.View, region, side)).ToSeq();

    private static SKRect LowerLeft(RhinoView view, StageRegion region, float side) {
        int bottom = view.ClientRectangle.Height;
        SKPoint near = At(view, region, new Point2d(0d, bottom - side));
        SKPoint far = At(view, region, new Point2d(side, bottom));
        return new SKRect(near.X, near.Y, far.X, far.Y);
    }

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

    internal Option<StageRegion> Region(RhinoView view) => Region(new Key.Ordinal(view.RuntimeSerialNumber));

    internal Option<SKRect> Window(Option<Key> region) => region.Bind(Region).Bind(static held => held.Window);

    private Option<StageRegion> Region(Key key) => _placed.Value.Regions.Find(key);

    private Option<Key> Of(RhinoView view) => Some<Key>(new Key.Ordinal(view.RuntimeSerialNumber)).Filter(_held.Value.Views.ContainsKey);

    internal static SKPoint At(RhinoView view, StageRegion region, Point2d client)
        => view.ClientRectangle switch {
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
        => new ViewConduit(_doc) {
            Graphics = Atom(Seq<Graphic>(new Graphic.Custom(static () => BoundingBox.Empty, display => ignore(Session.Run(Captured(presented, display)))) { Stage = GraphicStage.Foreground })),
            Views = [new ViewportSet.Every(ViewTypeFilter.All, Details: false)],
        }.Enable(new Redraw.Silent());

    private IO<Unit> Captured(IO<Presentation> presented, DisplayPipeline display)
        => !_composing && (display.IsInViewCapture || display.IsPrinting)
            ? Optional(display.Viewport?.ParentView).Filter(_viewports).Bind(Region)
                .Filter(static region => region.Frame.Width > 0f)
                .Traverse(region => presented.Bind(shown =>
                    Drawn(display, region, shown.Panes.Filter(static pane => pane.Captured && pane.Visible && !pane.Frame.IsEmpty).Strict()))).As().Map(static _ => unit)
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
    private IO<bool> Printed(DisplayPipeline display) => MetalFrame.Read(display, _doc.ModelAbsoluteTolerance).Map(static frame => frame.Printing);

    // --- [CLEANUP]

    public void Dispose() {
        _watched.Dispose();
        Frames.Dispose();
    }
}
