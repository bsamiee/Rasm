using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Eto;
using Rasm.Eto.Panes;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed partial class ViewportArea : IDisposable {
    private sealed record Seat(RhinoView View, Option<nint> Content) {
        internal (float Darkest, float Lightest) Tones { get; init; } = Shades(View);

        internal Option<CameraSample> Camera(HashMap<uint, CameraSample> pictures)
            => pictures.Find(View.RuntimeSerialNumber).Filter(sample => sample.Viewport == View.ActiveViewportID);
    }

    private sealed record Held {
        internal HashMap<Key, Seat> Views { get; init; }
        internal Seq<BoundingBox> Subjects { get; init; }
        internal bool Moving { get; init; }
        internal bool Holding { get; init; }
    }

    private enum GET_ANCESTOR_FLAGS : uint {
        GA_ROOT = 2,
    }

    private readonly RhinoDoc _doc;
    private readonly PaneHost _host;
    private readonly Func<RhinoView, bool> _viewports;
    private readonly IO<HashMap<Key, Point3d>> _targets;
    private readonly IO<Seq<BoundingBox>> _subjects;
    private readonly Ref<HashMap<uint, CameraSample>> _pictures;
    private readonly Func<HostSignal, IO<bool>> _sent;
    private readonly EnvIO _watched = EnvIO.New(token: CancellationToken.None);
    private readonly Ref<Option<Owned<Seq<Window>>>> _windows = Ref(Option<Owned<Seq<Window>>>.None);
    private readonly Atom<Held> _held = Atom(new Held());
    private readonly Atom<(HashMap<Key, StageRegion> Regions, HashMap<Key, (Point3d World, SKPoint Screen)> Targets)> _layout =
        Atom((HashMap<Key, StageRegion>(), HashMap<Key, (Point3d World, SKPoint Screen)>()));

    private ViewportArea(RhinoDoc doc, PaneHost host, Func<RhinoView, bool> viewports, IO<HashMap<Key, Point3d>> targets, IO<Seq<BoundingBox>> subjects,
        Ref<HashMap<uint, CameraSample>> pictures, Func<HostSignal, IO<bool>> sent) {
        (_doc, _host, _viewports, _targets, _subjects, _pictures, _sent) = (doc, host, viewports, targets, subjects, pictures, sent);
        Frames = new FramedPanes(doc, viewports, sent, Target, _watched);
    }

    internal FramedPanes Frames { get; }

    // --- [LIFECYCLE]

    internal static IO<ViewportArea> Open(RhinoDoc doc, PaneHost host, Func<RhinoView, bool> viewports, IO<HashMap<Key, Point3d>> targets, IO<Seq<BoundingBox>> subjects,
        Ref<HashMap<uint, CameraSample>> pictures, Func<HostSignal, IO<bool>> sent)
        => Scopes.Transfer(() => new ViewportArea(doc, host, viewports, targets, subjects, pictures, sent),
            area => (area.Watches >> area.Covered >> area.Aimed).Scoped(Some(area._watched)).Map(_ => area));

    public void Dispose() => _watched.Dispose();

    // --- [STAGE]

    internal IO<Stage> Staged(Stage measured)
        => from held in _held.ValueIO
           from active in IO.lift(() => Optional(_doc.Views.ActiveView).Bind(Of))
           from targets in _targets
           from pictures in _pictures.ValueIO
           let axes = AxesSide
           let regions = measured.Regions.Map(region => region with {
               Occupied = region.Occupied + Occupied(held, region, axes),
               Subjects = region.Subjects + Placed(held, region),
               Beneath = Some(Beneath(held, pictures, region)),
           }).Strict()
           let indexed = toHashMap(regions.Map(static region => (region.Key, region)))
           let projected = active.Bind(key => held.Views.Find(key).Bind(seat => indexed.Find(key)
               .Map(region => targets.Map(target => (World: target, Screen: At(seat.View, region, seat.View.ActiveViewport.WorldToClient(target))))))).IfNone([])
           from kept in _layout.SwapIO(_ => (indexed, projected))
           select measured with { Regions = regions, ActiveRegion = active, Moving = held.Moving, Holding = held.Holding, Targets = projected.Map(static target => target.Screen) };

    internal IO<Unit> Aimed
        => from subjects in _subjects
           from held in _held.ValueIO
           from staged in when(held.Subjects != subjects, _held.SwapIO(prior => prior with { Subjects = subjects }).Bind(_ => Restaged)).As()
           select unit;

    private static Seq<SKRect> Placed(Held held, StageRegion region)
        => held.Views.Find(region.Key).ToSeq()
            .Bind(seat => held.Subjects.Filter(box => seat.View.ActiveViewport.IsVisible(box)).Map(box => SKRect.Intersect(region.Frame, Placed(seat.View, region, box))))
            .Filter(static frame => frame.Width > 0f || frame.Height > 0f).Strict();

    private static SKRect Placed(RhinoView view, StageRegion region, BoundingBox box) {
        RhinoViewport viewport = view.ActiveViewport;
        Seq<Point3d> corners = toSeq(box.GetCorners()).Strict();
        Seq<SKPoint> client = corners.Map(corner => At(view, region, viewport.WorldToClient(corner))).Strict();
        return viewport.IsPerspectiveProjection && corners.Exists(corner => (corner - viewport.CameraLocation) * viewport.CameraDirection <= 0d)
            ? region.Frame
            : new SKRect(client.Min(static at => at.X), client.Min(static at => at.Y), client.Max(static at => at.X), client.Max(static at => at.Y));
    }

    private static ToneField Beneath(Held held, HashMap<uint, CameraSample> pictures, StageRegion region) {
        Option<Seat> seat = held.Views.Find(region.Key);
        (float Darkest, float Lightest) shades = seat.Map(static found => found.Tones).IfNone((0f, 1f));
        return seat.Bind(found => found.Camera(pictures)).Bind(static sample => sample.Tones)
            .Match<ToneField>(
                Some: grid => grid with { Bounds = SKRect.Create(grid.Bounds.Location + region.Frame.Location, grid.Bounds.Size), Outside = Some(shades) },
                None: () => new ToneField.Uniform(shades.Darkest, shades.Lightest));
    }

    private static unsafe Option<float> AxesSide
        => Native.Value<rhino_world_axes_icon>(nameof(AxesSide), static icon => HostNative.rhino_world_axes_icon_read(icon)).ToOption()
            .Map(static icon => 2f * icon.axis_length + 4f * icon.label_radius);

    private static Seq<SKRect> Occupied(Held held, StageRegion region, Option<float> axes)
        => held.Views.Find(region.Key).ToSeq().Bind(seat => (OperatingSystem.IsMacOS() ? Subviews(seat, region.Frame) : [])
            + axes.Filter(_ => seat.View.ActiveViewport.WorldAxesVisible).Map(side => LowerLeft(seat.View, region, side)).ToSeq());

    private static SKRect LowerLeft(RhinoView view, StageRegion region, float side) {
        int bottom = view.ClientRectangle.Height;
        SKPoint near = At(view, region, new Point2d(0d, bottom - side));
        SKPoint far = At(view, region, new Point2d(side, bottom));
        return new SKRect(near.X, near.Y, far.X, far.Y);
    }

    [SupportedOSPlatform("macos")]
    private static Seq<SKRect> Subviews(Seat seat, SKRect frame)
        => seat.Content.Bind(Viewports.Viewed).ToSeq().Bind(view => toSeq(view.Subviews).Filter(static subview => !subview.Hidden)
            .Map(subview => view.ConvertRectFromView(subview.Bounds, subview))
            .Map(rect => SKRect.Create(
                frame.Left + (float)rect.X,
                frame.Top + (float)(view.IsFlipped ? rect.Y : view.Bounds.Height - rect.Bottom),
                (float)rect.Width,
                (float)rect.Height)));

    private static (float Darkest, float Lightest) Shades(RhinoView view) {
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
        return colors.Distinct()
            .Map(static color => (float)RhinoTheme.ToUnicolour(color).RelativeLuminance)
            .Fold((Darkest: 1f, Lightest: 0f), static (range, tone) => (float.Min(range.Darkest, tone), float.Max(range.Lightest, tone)));
    }

    [SupportedOSPlatform("macos")]
    private Option<(SKImage Image, SKRect Frame)> Backdrop(Key region, SKRect pane, GraphiteDevice device)
        => from seat in _held.Value.Views.Find(region)
           from view in Region(region)
           from sample in seat.Camera(_pictures.Value)
           from surface in sample.Surface
           let frame = SKRect.Create(view.Frame.Left + surface.Frame.Left * view.Frame.Width, view.Frame.Top + surface.Frame.Top * view.Frame.Height,
               surface.Frame.Width * view.Frame.Width, surface.Frame.Height * view.Frame.Height)
           where frame.IntersectsWith(pane)
           from image in MetalImages.Backdrop(surface.Texture, surface.ColorSpace, device)
           select (image, frame);

    internal Option<StageRegion> Region(Key key) => _layout.Value.Regions.Find(key);

    internal Option<StageRegion> Region(RhinoView view) => Region(new Key.Ordinal(view.RuntimeSerialNumber));

    internal Option<(Point3d World, SKPoint Screen)> Target(Key key) => _layout.Value.Targets.Find(key);

    private Option<Key> Of(RhinoView view) => Some<Key>(new Key.Ordinal(view.RuntimeSerialNumber)).Filter(_held.Value.Views.ContainsKey);

    internal static SKPoint At(RhinoView view, StageRegion region, Point2d client)
        => view.ClientRectangle switch {
            { Width: > 0, Height: > 0 } size => new SKPoint(region.Frame.Left + (float)client.X * region.Frame.Width / size.Width,
                region.Frame.Top + (float)client.Y * region.Frame.Height / size.Height),
            _ => region.Frame.Location,
        };

    // --- [CAPTURES]

    internal IO<Unit> Captured(IO<Mount> mounted)
        => new ViewConduit {
            DrawForeground = [new(args => ignore(Session.Run(Painted(mounted, args))))],
            Binding = new ConduitBinding(_doc, new ViewportSet.Every(ViewTypeFilter.All, Details: false)),
        }.Enable(new Redraw.Silent());

    private IO<Unit> Painted(IO<Mount> mounted, DrawEventArgs args)
        => (args.Display.IsInViewCapture || args.Display.IsPrinting)
            ? Optional(args.Viewport?.ParentView).Filter(_viewports).Bind(Region)
                .Filter(static region => region.Frame.Width > 0f)
                .Traverse(region => Draw(mounted, args.Display, region)).As().Map(unit)
            : unitIO;

    private IO<Unit> Draw(IO<Mount> mounted, DisplayPipeline display, StageRegion region) {
        (float span, SKPoint corner) = display.IsInTiledDraw(out System.Drawing.Size full, out System.Drawing.Rectangle tile)
            ? (full.Width, new SKPoint(tile.X, tile.Y))
            : (display.FrameSize.Width, SKPoint.Empty);
        float scale = span / region.Frame.Width;
        SKRect window = SKRect.Create(display.FrameSize.Width, display.FrameSize.Height);
        return from mount in mounted
               let panes = mount.Panes.Filter(static pane => pane.Captured && pane.Opacity > 0f && !pane.Frame.IsEmpty).Strict()
               let framed = panes.Exists(static pane => pane.Plane == PanePlane.Framed)
               from printed in framed && OperatingSystem.IsMacOS() ? Printed(display) : IO.pure(framed && display.IsPrinting)
               from drawn in panes.Filter(pane => (pane.Plane == PanePlane.Above && mount.Stage.Detached(pane.Region) == region.Window)
                       || (pane.Plane == PanePlane.Framed && printed))
                   .Map(pane => (Pane: pane, Frame: SKRect.Create(
                       (pane.Frame.Left - region.Frame.Left) * scale - corner.X,
                       (pane.Frame.Top - region.Frame.Top) * scale - corner.Y,
                       pane.Frame.Width * scale, pane.Frame.Height * scale)))
                   .Filter(placed => placed.Frame.IntersectsWith(window))
                   .MapM(placed => Placed(display, placed.Pane, placed.Frame, scale))
               select unit;
    }

    [SupportedOSPlatform("macos")]
    private IO<bool> Printed(DisplayPipeline display) => MetalFrame.Read(display, _doc.ModelAbsoluteTolerance).Map(static frame => frame.Printing);

    private static IO<Unit> Placed(DisplayPipeline display, MountedPane pane, SKRect frame, float scale) {
        SKRect clip = SKRect.Create(pane.Clip.Location - pane.Frame.Location, pane.Clip.Size);
        SKRectI pixels = SKRectI.Ceiling(frame, outwards: true);
        return use(FramedPanes.Rastered(pane.Painting, pane.Frame.Size, clip, pane.Opacity, scale))
            .Bind(bitmap => IO.lift(() => display.DrawBitmap(bitmap, pixels.Left, pixels.Top, pixels.Width, pixels.Height)))
            .Bracket();
    }

    // --- [COVERS]

    private IO<Unit> Covered
        => from held in IO.lift(() => toHashMap(toSeq(_doc.Views.GetViewList(ViewTypeFilter.All)).Filter(_viewports)
               .Map(static view => (Key: (Key)new Key.Ordinal(view.RuntimeSerialNumber), Seat: new Seat(view, Viewports.Content(view))))))
           from kept in _held.SwapIO(prior => prior with { Views = held, Moving = held.Exists(static (_, seat) => seat.View.InDynamicViewChange) })
           from covered in _host switch {
               PaneHost.AppKit appKit when OperatingSystem.IsMacOS() => Covering(appKit.Host, held),
               PaneHost.Raster raster => Owning(raster.Host, held),
               PaneHost.AppKit => unitIO,
           }
           select unit;

    private IO<Unit> Owning(RasterPaneHost host, HashMap<Key, Seat> views)
        => from main in IO.lift(() => RhinoEtoApp.MainWindowForDocument(_doc))
           let regions = views.Map(seat => (Owner: OperatingSystem.IsWindows() && seat.View.Floating ? Root(main, seat.View) : main, Frame: Logical(seat.View.ScreenRectangle)))
           from watched in when(OperatingSystem.IsWindows(), Windowed(toSeq(regions.Values).Map(static region => region.Owner).Add(main))).As()
           from covered in host.Cover(main, regions)
           select unit;

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Covering(AppKitPaneHost host, HashMap<Key, Seat> views)
        => host.Cover(
            toSeq(views.Values).Filter(static seat => !seat.View.Floating).Choose(static seat => seat.Content.Bind(Viewports.Viewed))
                .Choose(static view => Optional(view.Window)).Head,
            toHashMap(views.AsIterable().Choose(static seat => seat.Value.Content.Bind(Viewports.Viewed).Map(content => (seat.Key, content)))));

    [SupportedOSPlatform("windows")]
    private static Window Root(Window main, RhinoView view)
        => GetAncestor(view.Handle, GET_ANCESTOR_FLAGS.GA_ROOT) switch {
            var root when root == main.NativeHandle => main,
            var root => Optional(Rhino.UI.Runtime.PlatformServiceProvider.Service).Bind(service => Optional(service.GetEtoWindow(root))).IfNone(main),
        };

    [LibraryImport("user32")]
    [SupportedOSPlatform("windows")]
    private static partial nint GetAncestor(nint hwnd, GET_ANCESTOR_FLAGS gaFlags);

    internal static RectangleF Logical(System.Drawing.Rectangle device) {
        RectangleF screened = new(device.X, device.Y, device.Width, device.Height);
        return screened / Screen.FromRectangle(screened).LogicalPixelSize;
    }

    private IO<Unit> Windowed(Seq<Window> owners) {
        Seq<Window> windows = toSeq(owners.DistinctBy(static owner => owner.NativeHandle)).Strict();
        return _windows.Value.Exists(current => current.Value == windows) ? unitIO
            : Scopes.Replace(_windows, Monoid.combine(windows.Map(static owner =>
                    HostEvent.Of<EventArgs>(handler => owner.LocationChanged += handler, handler => owner.LocationChanged -= handler).Signal()
                    + HostEvent.Of<EventArgs>(handler => owner.SizeChanged += handler, handler => owner.SizeChanged -= handler).Signal()))
                .PerTurn().Within(_ => Covered).Map(_ => windows)).Scoped(_watched).Map(unit);
    }

    private IO<Unit> Watches
        => from viewed in (Viewed(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler).Signal()
                   + Viewed(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler).Signal()
                   + Viewed(static handler => RhinoView.SetActive += handler, static handler => RhinoView.SetActive -= handler).Signal()
                   + DocumentEvents.ViewsReady.In(_doc).Signal()
                   + DocumentEvents.Activated.In(_doc).Signal()
                   + Viewports.Framed(_doc).Signal())
               .PerTurn().Within(_ => Covered)
           from updated in HostEvent.Of(_pictures).Signal().PerTurn().Within(_ => Restaged >> (_host switch {
               PaneHost.AppKit appKit when OperatingSystem.IsMacOS() => appKit.Host.Backdrops(Backdrop),
               PaneHost.AppKit or PaneHost.Raster => unitIO,
           }))
           from shaded in (RhinoAppearance.Changed + HostEvent.Of<DisplayModeChangedEventArgs>(
                   static handler => DisplayPipeline.DisplayModeChanged += handler, static handler => DisplayPipeline.DisplayModeChanged -= handler, mainThread: true)
               .Choose(args => Optional(args.Viewport?.ParentView).Bind(Of)).Signal())
               .PerTurn().Within(_ => _held.ValueIO.Map(static held => held.Views.Map(static seat => seat with { Tones = Shades(seat.View) }))
                   .Bind(seats => _held.SwapIO(prior => prior with { Views = seats })).Bind(_ => Restaged))
           from drawn in HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.DrawForeground += handler, static handler => DisplayPipeline.DrawForeground -= handler, mainThread: true)
               .Choose(args => Optional(args.Viewport?.ParentView).Bind(Of))
               .Choose(_ => Some(_held.Value.Views.Exists(static (_, seat) => seat.View.InDynamicViewChange)).Filter(moving => moving != _held.Value.Moving))
               .Within(moving => _held.SwapIO(prior => prior with { Moving = moving }).Bind(_ => Restaged))
           from holding in ShownWidget.Holding(_doc).Within(holding => _held.SwapIO(prior => prior with { Holding = holding }).Bind(_ => Restaged))
           select unit;

    private IO<Unit> Restaged => _host.Hosted.Stage.Bind(Staged).Bind(stage => _sent(new HostSignal.Staged(stage))).Map(static _ => unit);

    private HostEvent<RhinoView> Viewed(Action<EventHandler<ViewEventArgs>> add, Action<EventHandler<ViewEventArgs>> remove)
        => HostEvent.Of(add, remove).Choose(args => Optional(args.View).Filter(view => view.Document?.RuntimeSerialNumber == _doc.RuntimeSerialNumber));
}
