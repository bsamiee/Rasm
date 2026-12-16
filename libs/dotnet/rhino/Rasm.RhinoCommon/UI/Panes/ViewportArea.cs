using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using ObjCRuntime;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.UI.Editing;
using Rasm.UI.Eto;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.UI;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class ViewportArea : IDisposable {

    // --- [STATE]

    private sealed record Held(HashMap<Key, (RhinoView View, Option<nint> Content)> Views) {
        internal HashMap<Key, (Unicolour Darkest, Unicolour Lightest)> Beneath { get; init; }
        internal Seq<StageRegion> Regions { get; init; }
        internal bool Moving { get; init; }
        internal Option<EnvIO> Owned { get; init; }
    }

    private enum GET_ANCESTOR_FLAGS : uint {
        GA_ROOT = 2,
    }

    private static readonly (Unicolour Darkest, Unicolour Lightest) s_unread = (RhinoAppearance.Tone(System.Drawing.Color.Black), RhinoAppearance.Tone(System.Drawing.Color.White));

    private readonly RhinoDoc _doc;
    private readonly PaneHost _host;
    private readonly Func<RhinoView, bool> _viewports;
    private readonly IO<HashMap<Key, Point3d>> _targets;
    private readonly Func<HostSignal, IO<bool>> _sent;
    private readonly EnvIO _watched = EnvIO.New(token: CancellationToken.None);
    private readonly Atom<Held> _held = Atom(new Held(HashMap<Key, (RhinoView View, Option<nint> Content)>()));

    private ViewportArea(RhinoDoc doc, PaneHost host, Func<RhinoView, bool> viewports, IO<HashMap<Key, Point3d>> targets, Func<HostSignal, IO<bool>> sent) {
        (_doc, _host, _viewports, _targets, _sent) = (doc, host, viewports, targets, sent);
        Frames = new FramedPanes(doc, viewports, targets, sent);
    }

    internal FramedPanes Frames { get; }

    // --- [LIFETIME]

    internal static IO<ViewportArea> Open(RhinoDoc doc, PaneHost host, Func<RhinoView, bool> viewports, IO<HashMap<Key, Point3d>> targets, Func<HostSignal, IO<bool>> sent)
        => from area in IO.lift(() => new ViewportArea(doc, host, viewports, targets, sent))
           from covered in area.Covered
           from watched in IO.lift(() => area.Watches.Run(area._watched))
           select area;

    public void Dispose() => (_held.Value.Owned.Map(static held => (IDisposable)held).ToSeq() + Seq<IDisposable>(_watched, Frames)).Iter(static held => held.Dispose());

    // --- [STAGE]

    internal IO<Stage> Staged(Stage measured)
        => from held in _held.ValueIO
           from active in IO.lift(() => Optional(_doc.Views.ActiveView).Bind(Of))
           from targets in _targets
           let axes = AxesSide
           let regions = toSeq(measured.Regions.OrderByDescending(region => active == Some(region.Key))).Map(region => region with {
               Occupied = region.Occupied + Occupied(held, region, axes),
               Beneath = Some(held.Beneath.Find(region.Key).IfNone(s_unread)),
           }).Strict()
           from kept in _held.SwapIO(prior => prior with { Regions = regions })
           select measured with {
               Regions = regions,
               Moving = held.Moving,
               Targets = active.Bind(key => held.Views.Find(key).Bind(view => regions.Find(region => region.Key == key).Map(region => (view.View, Region: region))))
                   .Map(seat => targets.Map(target => At(seat.View, seat.Region, seat.View.ActiveViewport.WorldToClient(target))))
                   .IfNone(HashMap<Key, SKPoint>()),
           };

    internal Option<(RhinoView View, StageRegion Region)> Region(Key key) {
        Held held = _held.Value;
        return held.Views.Find(key).Bind(view => held.Regions.Find(region => region.Key == key).Map(region => (view.View, region)));
    }

    internal Option<Key> Of(RhinoView view) => Some<Key>(new Key.Ordinal(view.RuntimeSerialNumber)).Filter(_held.Value.Views.ContainsKey);

    internal static SKPoint At(RhinoView view, StageRegion region, Point2d client)
        => view.ClientRectangle.Width switch {
            > 0 and var width => new SKPoint(region.Frame.Left + (float)client.X * region.Frame.Width / width, region.Frame.Top + (float)client.Y * region.Frame.Width / width),
            _ => region.Frame.Location,
        };

    // --- [COVERS]

    private IO<Unit> Covered
        => from views in IO.lift(() => toSeq(_doc.Views.GetViewList(ViewTypeFilter.All)).Filter(_viewports)
               .Map(view => (Key: (Key)new Key.Ordinal(view.RuntimeSerialNumber), Seat: (View: view, Content: Content(view))))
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
        => from scope in IO.lift(static () => EnvIO.New(token: CancellationToken.None))
           from prior in _held.ValueIO
           from kept in _held.SwapIO(held => held with { Owned = Some(scope) })
           from released in IO.lift(() => prior.Owned.Iter(static held => held.Dispose()))
           from watched in IO.lift(() => Monoid.combine(toSeq(owners.DistinctBy(static owner => owner.NativeHandle)).Map(static owner =>
                   HostEvent.Of<EventArgs>(handler => owner.LocationChanged += handler, handler => owner.LocationChanged -= handler).Signal
                   + HostEvent.Of<EventArgs>(handler => owner.SizeChanged += handler, handler => owner.SizeChanged -= handler).Signal))
               .Within(_ => Covered, Delivery.Posted)
               .Run(scope))
           select unit;

    private IO<Unit> Watches
        => from viewed in (Viewed(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler)
                   + Viewed(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler)
                   + Viewed(static handler => RhinoView.Modified += handler, static handler => RhinoView.Modified -= handler))
               .Within(_ => Covered, Delivery.Posted)
           from activated in Viewed(static handler => RhinoView.SetActive += handler, static handler => RhinoView.SetActive -= handler).Within(_ => Restaged, Delivery.Posted)
           from shaded in HostEvent.Of<DisplayModeChangedEventArgs>(static handler => DisplayPipeline.DisplayModeChanged += handler, static handler => DisplayPipeline.DisplayModeChanged -= handler)
               .Choose(args => Optional(args.Viewport).Bind(viewport => Optional(viewport.ParentView)).Bind(view => Of(view).Map(key => (Key: key, View: view))))
               .Within(seat => IO.lift(() => Shades(seat.View)).Bind(shades => _held.SwapIO(prior => prior with { Beneath = prior.Beneath.AddOrUpdate(seat.Key, shades) })).Bind(_ => Restaged))
           from drawn in HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.DrawForeground += handler, static handler => DisplayPipeline.DrawForeground -= handler)
               .Choose(args => Optional(args.Viewport.ParentView).Bind(Of))
               .Choose(_ => Some(_held.Value.Views.Exists(static (_, seat) => seat.View.InDynamicViewChange)).Filter(moving => moving != _held.Value.Moving))
               .Within(moving => _held.SwapIO(prior => prior with { Moving = moving }).Bind(_ => Restaged))
           select unit;

    private IO<Unit> Restaged => _host.Hosted.Stage.Bind(Staged).Bind(stage => _sent(new HostSignal.Staged(stage))).Map(static _ => unit);

    private HostEvent<RhinoView> Viewed(Action<EventHandler<ViewEventArgs>> add, Action<EventHandler<ViewEventArgs>> remove)
        => HostEvent.Of(add, remove).Choose(args => Optional(args.View).Filter(view => view.Document?.RuntimeSerialNumber == _doc.RuntimeSerialNumber));

    // --- [READS]

    private static unsafe Option<nint> Content(RhinoView view)
        => Native.Value<nint>(view, content => HostNative.rasm_rhino_view_content_read(view.RuntimeSerialNumber, (void**)content)).ToOption();

    private static unsafe Option<float> AxesSide
        => Native.Value<rasm_rhino_world_axes_icon>(nameof(AxesSide), static icon => HostNative.rasm_rhino_world_axes_icon_read(icon)).ToOption()
            .Map(static icon => 2f * icon.axis_length + 4f * icon.label_radius);

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Covering(AppKitPaneHost host, HashMap<Key, (RhinoView View, Option<nint> Content)> views)
        => host.Cover(
            toSeq(views.Values).Filter(static seat => !seat.View.Floating).Choose(static seat => seat.Content.Bind(Viewed)).Choose(static view => Optional(view.Window)).Head,
            toHashMap(views.AsIterable().Choose(static seat => seat.Value.Content.Bind(Viewed).Map(content => (seat.Key, content)))));

    [SupportedOSPlatform("windows")]
    private static Eto.Forms.Window Root(Eto.Forms.Window main, RhinoView view)
        => GetAncestor(view.Handle, GET_ANCESTOR_FLAGS.GA_ROOT) switch {
            var root when root == main.NativeHandle => main,
            var root => Optional(Rhino.UI.Runtime.PlatformServiceProvider.Service).Bind(service => Optional(service.GetEtoWindow(root))).IfNone(main),
        };

    [LibraryImport("user32")]
    [SupportedOSPlatform("windows")]
    private static partial nint GetAncestor(nint hwnd, GET_ANCESTOR_FLAGS gaFlags);

    [SupportedOSPlatform("macos")]
    private static Option<NSView> Viewed(nint content) => Optional(Runtime.GetNSObject<NSView>(content, owns: false));

    private static Seq<SKRect> Occupied(Held held, StageRegion region, Option<float> axes)
        => held.Views.Find(region.Key).ToSeq().Bind(seat => OperatingSystem.IsMacOS() switch {
            true => seat.Content.Bind(Viewed).ToSeq().Bind(view => Subviews(view, region.Frame)),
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
        => toSeq(view.Subviews)
            .Map(subview => view.ConvertRectFromView(subview.Bounds, subview))
            .Map(rect => SKRect.Create(
                frame.Left + (float)rect.X,
                frame.Top + (float)(view.IsFlipped switch {
                    true => rect.Y,
                    false => view.Bounds.Height - rect.Bottom,
                }),
                (float)rect.Width,
                (float)rect.Height));

    private static (Unicolour Darkest, Unicolour Lightest) Shades(RhinoView view) {
        DisplayPipelineAttributes mode = view.ActiveViewport.DisplayMode.DisplayAttributes;
        mode.GetFill(out System.Drawing.Color topLeft, out System.Drawing.Color bottomLeft, out System.Drawing.Color topRight, out System.Drawing.Color bottomRight);
        Seq<Unicolour> ranked = toSeq(((mode.FillMode is DisplayPipelineAttributes.FrameBufferFillMode.SolidColor or DisplayPipelineAttributes.FrameBufferFillMode.Gradient2Color
                    or DisplayPipelineAttributes.FrameBufferFillMode.Gradient4Color) switch {
                        true => Seq(topLeft, bottomLeft, topRight, bottomRight),
                        false => Seq(AppearanceSettings.ViewportBackgroundColor),
                    })
            .Add(mode.ObjectColor)
            .Map(RhinoAppearance.Tone)
            .OrderBy(static shade => shade.RelativeLuminance));
        return (ranked[0], ranked[ranked.Count - 1]);
    }

    private static Eto.Drawing.RectangleF Logical(System.Drawing.Rectangle device) {
        Eto.Drawing.RectangleF screened = new(device.X, device.Y, device.Width, device.Height);
        return screened / Eto.Forms.Screen.FromRectangle(screened).LogicalPixelSize;
    }
}
