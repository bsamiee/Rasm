using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Eto;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class ViewportArea : IDisposable {

    // --- [STATE]

    private sealed record Held {
        internal HashMap<Key, (RhinoView View, Option<nint> Content)> Views { get; init; }
        internal HashMap<Key, (float Darkest, float Lightest)> Beneath { get; init; }
        internal HashMap<Key, StageRegion> Regions { get; init; }
        internal HashMap<Key, (Point3d World, SKPoint Screen)> Targets { get; init; }
        internal bool Moving { get; init; }
    }

    private enum GET_ANCESTOR_FLAGS : uint {
        GA_ROOT = 2,
    }

    private readonly RhinoDoc _doc;
    private readonly PaneHost _host;
    private readonly Func<RhinoView, bool> _viewports;
    private readonly IO<HashMap<Key, Point3d>> _targets;
    private readonly Atom<HashMap<uint, CameraSample>> _pictures;
    private readonly Func<HostSignal, IO<bool>> _sent;
    private readonly EnvIO _watched = EnvIO.New(token: CancellationToken.None);
    private readonly Ref<Option<Owned<Unit>>> _windows = Ref(Option<Owned<Unit>>.None);
    private readonly Atom<Held> _held = Atom(new Held());

    private ViewportArea(RhinoDoc doc, PaneHost host, Func<RhinoView, bool> viewports, IO<HashMap<Key, Point3d>> targets,
        Atom<HashMap<uint, CameraSample>> pictures, Func<HostSignal, IO<bool>> sent) {
        (_doc, _host, _viewports, _targets, _pictures, _sent) = (doc, host, viewports, targets, pictures, sent);
        Frames = new FramedPanes(doc, viewports, sent, Target);
    }

    internal FramedPanes Frames { get; }

    // --- [LIFETIME]

    internal static IO<ViewportArea> Open(RhinoDoc doc, PaneHost host, Func<RhinoView, bool> viewports, IO<HashMap<Key, Point3d>> targets,
        Atom<HashMap<uint, CameraSample>> pictures, Func<HostSignal, IO<bool>> sent)
        => Scopes.Transfer(() => new ViewportArea(doc, host, viewports, targets, pictures, sent),
            area => (area.Watches >> area.Covered).Scoped(Some(area._watched)).Map(_ => area));

    public void Dispose() {
        _watched.Dispose();
        Frames.Dispose();
    }

    // --- [STAGE]

    internal IO<Stage> Staged(Stage measured)
        => from active in IO.lift(() => Optional(_doc.Views.ActiveView).Bind(Of))
           from targets in _targets
           from pictures in _pictures.ValueIO
           let axes = AxesSide
           let ordered = toSeq(measured.Regions.OrderByDescending(region => active == Some(region.Key))).Strict()
           from held in _held.SwapIO(prior => Placed(prior, ordered, active, targets, pictures, axes))
           select measured with {
               Regions = ordered.Choose(region => held.Regions.Find(region.Key)).Strict(),
               Moving = held.Moving,
               Targets = held.Targets.Map(static target => target.Screen),
           };

    private static Held Placed(Held prior, Seq<StageRegion> ordered, Option<Key> active, HashMap<Key, Point3d> targets,
        HashMap<uint, CameraSample> pictures, Option<float> axes) {
        HashMap<Key, StageRegion> indexed = toHashMap(ordered.Map(region => (region.Key, region with {
            Occupied = region.Occupied + Occupied(prior, region, axes),
            Beneath = Some(Beneath(prior, pictures, region)),
        })));
        return prior with {
            Regions = indexed,
            Targets = active.Bind(key => prior.Views.Find(key).Bind(seat => indexed.Find(key)
                .Map(region => targets.Map(target => (World: target, Screen: At(seat.View, region, seat.View.ActiveViewport.WorldToClient(target))))))).IfNone([]),
        };
    }

    private static ToneField Beneath(Held held, HashMap<uint, CameraSample> pictures, StageRegion region) {
        (float Darkest, float Lightest) shades = held.Beneath.Find(region.Key).IfNone((0f, 1f));
        return held.Views.Find(region.Key).Bind(seat => pictures.Find(seat.View.RuntimeSerialNumber)).Bind(static sample => sample.Tones)
            .Match<ToneField>(
                Some: grid => grid with { Bounds = SKRect.Create(grid.Bounds.Location + region.Frame.Location, grid.Bounds.Size), Outside = Some(shades) },
                None: () => new ToneField.Uniform(shades.Darkest, shades.Lightest));
    }

    [SupportedOSPlatform("macos")]
    private Option<(SKImage Image, SKRect Frame)> Backdrop(Key region, SKRect pane, GraphiteDevice device)
        => from seat in _held.Value.Views.Find(region)
           from view in Region(region)
           from sample in _pictures.Value.Find(seat.View.RuntimeSerialNumber)
           from surface in sample.Surface
           let frame = SKRect.Create(view.Frame.Left + surface.Frame.Left * view.Frame.Width, view.Frame.Top + surface.Frame.Top * view.Frame.Height,
               surface.Frame.Width * view.Frame.Width, surface.Frame.Height * view.Frame.Height)
           where frame.IntersectsWith(pane)
           from image in MetalImages.Backdrop(surface.Texture, surface.ColorSpace, device)
           select (image, frame);

    internal Option<StageRegion> Region(Key key) => _held.Value.Regions.Find(key);

    internal Option<StageRegion> Region(RhinoView view) => Region(new Key.Ordinal(view.RuntimeSerialNumber));

    internal Option<(Point3d World, SKPoint Screen)> Target(Key key) => _held.Value.Targets.Find(key);

    private Option<Key> Of(RhinoView view) => Some<Key>(new Key.Ordinal(view.RuntimeSerialNumber)).Filter(_held.Value.Views.ContainsKey);

    internal static SKPoint At(RhinoView view, StageRegion region, Point2d client)
        => view.ClientRectangle switch {
            { Width: > 0, Height: > 0 } size => new SKPoint(region.Frame.Left + (float)client.X * region.Frame.Width / size.Width,
                region.Frame.Top + (float)client.Y * region.Frame.Height / size.Height),
            _ => region.Frame.Location,
        };

    // --- [CAPTURES]

    internal IO<Unit> Captured(IO<Mount> mounted)
        => new ViewConduit(new ConduitChannel.Drawn(FrameStage.Foreground, args => ignore(Session.Run(Painted(mounted, args))))) {
            Binding = new ConduitBinding.Bound(_doc, [new ViewportSet.Every(ViewTypeFilter.All, Details: false)]),
        }.Enable(new Redraw.Silent());

    private IO<Unit> Painted(IO<Mount> mounted, DrawEventArgs args)
        => (args.Display.IsInViewCapture || args.Display.IsPrinting)
            ? Optional(args.Viewport.ParentView).Filter(_viewports).Bind(Region)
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
    private IO<bool> Printed(DisplayPipeline display) => MetalFrame.Read(display, _doc.ModelAbsoluteTolerance).Map(static frame => frame.Print.IsSome).Bracket();

    private static IO<Unit> Placed(DisplayPipeline display, MountedPane pane, SKRect frame, float scale) {
        SKRect clip = SKRect.Create(pane.Clip.Location - pane.Frame.Location, pane.Clip.Size);
        SKRectI pixels = SKRectI.Ceiling(frame, outwards: true);
        return use(FramedPanes.Rastered(pane.Painting, pane.Frame.Size, clip, pane.Opacity, scale))
            .Bind(bitmap => IO.lift(() => display.DrawBitmap(bitmap, pixels.Left, pixels.Top, pixels.Width, pixels.Height)))
            .Bracket();
    }

    // --- [COVERS]

    private IO<Unit> Covered
        => from views in IO.lift(() => toSeq(_doc.Views.GetViewList(ViewTypeFilter.All)).Filter(_viewports)
               .Map(view => (Key: (Key)new Key.Ordinal(view.RuntimeSerialNumber), Seat: (View: view, Content: Viewports.Content(view))))
               .Strict())
           let held = toHashMap(views)
           let beneath = held.Map(static seat => Shades(seat.View))
           let moving = views.Exists(static seat => seat.Seat.View.InDynamicViewChange)
           from kept in _held.SwapIO(prior => prior with { Views = held, Beneath = beneath, Moving = moving })
           from covered in _host switch {
               PaneHost.AppKit appKit when OperatingSystem.IsMacOS() => Covering(appKit.Host, held),
               PaneHost.Raster raster => Owning(raster.Host, held),
               PaneHost.AppKit => unitIO,
           }
           select unit;

    private IO<Unit> Owning(RasterPaneHost host, HashMap<Key, (RhinoView View, Option<nint> Content)> views)
        => from main in IO.lift(() => RhinoEtoApp.MainWindowForDocument(_doc))
           let regions = views.Map(seat => (Owner: OperatingSystem.IsWindows() && seat.View.Floating ? Root(main, seat.View) : main, Frame: Logical(seat.View.ScreenRectangle)))
           from watched in when(OperatingSystem.IsWindows(), Windowed(toSeq(regions.Values).Map(static region => region.Owner).Add(main))).As()
           from covered in host.Cover(main, regions)
           select unit;

    private IO<Unit> Windowed(Seq<Eto.Forms.Window> owners)
        => Scopes.Replace(_windows, Monoid.combine(toSeq(owners.DistinctBy(static owner => owner.NativeHandle)).Map(static owner =>
                HostEvent.Of<EventArgs>(handler => owner.LocationChanged += handler, handler => owner.LocationChanged -= handler).Signal()
                + HostEvent.Of<EventArgs>(handler => owner.SizeChanged += handler, handler => owner.SizeChanged -= handler).Signal()))
            .PerTurn().Within(_ => Covered)).Scoped(Some(_watched)).Map(unit);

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
                   static handler => DisplayPipeline.DisplayModeChanged += handler, static handler => DisplayPipeline.DisplayModeChanged -= handler)
               .Choose(args => Optional(args.Viewport?.ParentView).Bind(Of)).Signal())
               .PerTurn().Within(_ => _held.ValueIO.Map(static held => held.Views.Map(static seat => Shades(seat.View)))
                   .Bind(shades => _held.SwapIO(prior => prior with { Beneath = shades })).Bind(_ => Restaged))
           from drawn in HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.DrawForeground += handler, static handler => DisplayPipeline.DrawForeground -= handler)
               .Choose(args => Optional(args.Viewport.ParentView).Bind(Of))
               .Choose(_ => Some(_held.Value.Views.Exists(static (_, seat) => seat.View.InDynamicViewChange)).Filter(moving => moving != _held.Value.Moving))
               .Within(moving => _held.SwapIO(prior => prior with { Moving = moving }).Bind(_ => Restaged))
           select unit;

    private IO<Unit> Restaged => _host.Hosted.Stage.Bind(Staged).Bind(stage => _sent(new HostSignal.Staged(stage))).Map(static _ => unit);

    private HostEvent<RhinoView> Viewed(Action<EventHandler<ViewEventArgs>> add, Action<EventHandler<ViewEventArgs>> remove)
        => HostEvent.Of(add, remove).Choose(args => Optional(args.View).Filter(view => view.Document?.RuntimeSerialNumber == _doc.RuntimeSerialNumber));

    // --- [READS]

    private static unsafe Option<float> AxesSide
        => Native.Value<rhino_world_axes_icon>(nameof(AxesSide), static icon => HostNative.rhino_world_axes_icon_read(icon)).ToOption()
            .Map(static icon => 2f * icon.axis_length + 4f * icon.label_radius);

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Covering(AppKitPaneHost host, HashMap<Key, (RhinoView View, Option<nint> Content)> views)
        => host.Cover(
            toSeq(views.Values).Filter(static seat => !seat.View.Floating).Choose(static seat => seat.Content.Bind(Viewports.Viewed))
                .Choose(static view => Optional(view.Window)).Head,
            toHashMap(views.AsIterable().Choose(static seat => seat.Value.Content.Bind(Viewports.Viewed).Map(content => (seat.Key, content)))));

    [SupportedOSPlatform("windows")]
    private static Eto.Forms.Window Root(Eto.Forms.Window main, RhinoView view)
        => GetAncestor(view.Handle, GET_ANCESTOR_FLAGS.GA_ROOT) switch {
            var root when root == main.NativeHandle => main,
            var root => Optional(Rhino.UI.Runtime.PlatformServiceProvider.Service).Bind(service => Optional(service.GetEtoWindow(root))).IfNone(main),
        };

    [LibraryImport("user32")]
    [SupportedOSPlatform("windows")]
    private static partial nint GetAncestor(nint hwnd, GET_ANCESTOR_FLAGS gaFlags);

    private static Seq<SKRect> Occupied(Held held, StageRegion region, Option<float> axes)
        => held.Views.Find(region.Key).ToSeq().Bind(seat => OperatingSystem.IsMacOS() switch {
            true => seat.Content.Bind(Viewports.Viewed).ToSeq().Bind(view => Subviews(view, region.Frame)),
            false => [],
        }
            + axes.Filter(_ => seat.View.ActiveViewport.WorldAxesVisible).Map(side => LowerLeft(seat.View, region, side)).ToSeq());

    private static SKRect LowerLeft(RhinoView view, StageRegion region, float side) {
        int bottom = view.ClientRectangle.Height;
        SKPoint near = At(view, region, new Point2d(0d, bottom - side));
        SKPoint far = At(view, region, new Point2d(side, bottom));
        return new SKRect(near.X, near.Y, far.X, far.Y);
    }

    [SupportedOSPlatform("macos")]
    private static Seq<SKRect> Subviews(NSView view, SKRect frame)
        => toSeq(view.Subviews).Filter(static subview => !subview.Hidden)
            .Map(subview => view.ConvertRectFromView(subview.Bounds, subview))
            .Map(rect => SKRect.Create(
                frame.Left + (float)rect.X,
                frame.Top + (float)(view.IsFlipped switch {
                    true => rect.Y,
                    false => view.Bounds.Height - rect.Bottom,
                }),
                (float)rect.Width,
                (float)rect.Height));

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

    internal static Eto.Drawing.RectangleF Logical(System.Drawing.Rectangle device) {
        Eto.Drawing.RectangleF screened = new(device.X, device.Y, device.Width, device.Height);
        return screened / Eto.Forms.Screen.FromRectangle(screened).LogicalPixelSize;
    }
}
