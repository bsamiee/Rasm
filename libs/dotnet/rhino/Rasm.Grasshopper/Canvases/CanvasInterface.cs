using System.Runtime.Versioning;
using AppKit;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Interactions;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Editing;
using Rasm.Eto;
using Rasm.Eto.Panes;
using Rasm.Skia.Hosting;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CanvasInterface<TState>(Interface<TState> Interface, Func<Canvas, Document, StateSource<TState>> State) where TState : notnull {
    public Func<Document, HashMap<Key, Guid>> Targets { get; init; } = static _ => [];
    public Option<Key> LayoutKey { get; init; }
    public required TimeProvider Clock { get; init; }

    public CanvasExtension Extension => new CanvasExtension.Attached(Opened);

    private IO<Unit> Opened(Canvas canvas, Document document)
        => from control in Scopes.Acquired(IO.lift(() => new InterfaceControl(Clock)))
           from shaping in Scopes.Acquired(IO.lift(CanvasAppearance.Typography))
           from host in Scopes.Acquired(IO.lift(() => new CanvasPaneHost(control.Host, canvas, document, Targets, shaping)))
           from covered in host.Cover
           from appearance in host.Appearance
           from source in IO.lift(() => Bound(canvas, document, State(canvas, document)))
           from store in Scopes.Acquired(Skia.Editing.Store.Open(source, appearance.Format))
           from layout in Layout
           from session in Scopes.Acquired(Interface.Open(host, store, layout, Clock))
           from watched in host.Watch
           select unit;

    private IO<StateSource<SessionLayout>> Layout
        => IO.lift(() => (
                from key in LayoutKey
                from node in SettingsNode.Current.ToOption()
                select Preference.Stored<SessionLayout>(node, key).Map(stored => Pinned(stored.IfNone(Fallback)), static layout => Some(Pinned(layout))).State)
            .IfNone(() => StateSource.Held(Fallback)));

    private SessionLayout Fallback => Pinned(Interface.InitialLayout);

    private static SessionLayout Pinned(SessionLayout layout) => layout with { Panel = PanelState.Undocked };

    private static StateSource<TState> Bound(Canvas canvas, Document document, StateSource<TState> source) {
        IO<Unit> active = IO.lift(() => Fault.Unless(ReferenceEquals(canvas.Document, document), RhinoReason.Mismatched, document.Identity));
        return source.Through(boundary => boundary with {
            Read = (active >> boundary.Read).OnMainThread,
            Write = commit => (active >> boundary.Write(commit)).OnMainThread,
        }) with {
            Settlement = source.Settlement with { Accept = (active >> source.Settlement.Accept).OnMainThread },
        };
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CanvasPaneHost(PaneHost docked, Canvas canvas, Document document, Func<Document, HashMap<Key, Guid>> targets, Shaping shaping) : IPaneHost {
    private static readonly Key s_region = new Key.Named(nameof(Canvas));
    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private readonly Ref<Option<Owned<Unit>>> _motion = Ref(Option<Owned<Unit>>.None);
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private bool OwnsDocument => ReferenceEquals(canvas.Document, document);
    private bool Interacting => canvas.FocusObject is PanInteraction or ZoomInteraction;
    private bool Moving => _motion.Value.IsSome || Interacting;

    public IO<Stage> Stage => docked.Hosted.Stage.Map(Staged);

    public IO<HostAppearance> Appearance => docked.Hosted.Appearance.Map(Appeared);

    private HostAppearance Appeared(HostAppearance platform) => CanvasAppearance.Of(platform with { Shaping = shaping }, canvas.Skin);

    private Stage Staged(Stage measured) {
        IMatrix projection = canvas.ContentToControl;
        Option<ToneField> beneath = CanvasAppearance.Beneath(canvas.Skin);
        Option<StageRegion> viewport = measured.Regions.Find(static region => region.Key == s_region);
        bool shown = OwnsDocument && canvas.Visible && canvas.ParentWindow is not { Visible: false } and not { WindowState: WindowState.Minimized };
        return measured with {
            Activity = shown ? measured.Activity : Activity.Hidden,
            Moving = shown && Moving,
            Targets = shown ? viewport.Map(region => toHashMap(targets(document).AsIterable().Choose(row =>
                from item in Optional(document.Objects.Find(row.Value))
                let control = projection.TransformPoint(item.Attributes.Pivot)
                let point = region.Frame.Location + new SKPoint(control.X, control.Y)
                where region.Frame.Contains(point)
                select (row.Key, point)))).IfNone(measured.Targets) : [],
            Regions = measured.Regions.Map(region => region with { Beneath = beneath }).Strict(),
        };
    }

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => { _answer = answer; });

    internal IO<Unit> Watch
        => from prior in IO.lift(static () => Ref(Option<Stage>.None))
           let measure = fun((Stage next) => when(OwnsDocument && prior.Value != Some(next),
               prior.Exchange(_ => Some(next)).Bind(last => _answer(new HostSignal.Staged(next)).Map(unit)
                   .Catch(error => prior.Exchange(current => current == Some(next) ? last : current).Bind(_ => IO.fail<Unit>(error))).As())).As())
           let restage = Stage.Bind(measure)
           let settle = IO.lift(() => Interacting).Bind(held => unless(held, Scopes.Clear(_motion)
               >> IO.lift(() => prior.Value.Exists(stage => stage.Moving != Moving)).Bind(changed => when(changed, restage).As())).As())
           let moved = IO.lift(() => _motion.Value.IsNone)
               .Bind(resting => when(resting, Scopes.Replace(_motion, MainLoop.Idle.Within(_ => settle)).Scoped(Some(_scope))).As()) >> restage
           from forwarded in docked.Hosted.Listen(signal => signal switch {
               HostSignal.Staged staged => IO.lift(() => Staged(staged.Stage)).Bind(measure).Map(static _ => false),
               HostSignal.Appeared appeared => OwnsDocument ? _answer(new HostSignal.Appeared(Appeared(appeared.Appearance))) : IO.pure(value: false),
               HostSignal.Received or HostSignal.Pointed or HostSignal.Ticked or HostSignal.Closed or HostSignal.Animating => OwnsDocument ? _answer(signal) : IO.pure(value: false),
           })
           from watched in (
               from appeared in CanvasAppearance.Watch(canvas).Within(_ => when(OwnsDocument,
                   Appearance.Bind(appearance => _answer(new HostSignal.Appeared(appearance))).Map(unit) >> restage).As())
               from modified in CanvasEvents.ModelChanged(canvas, document).PerTurn().Within(_ => restage)
               from settled in Scopes.Released(Scopes.Clear(_motion))
               from projected in HostEvent.Of<ProjectionChangedEventArgs>(handler => canvas.ProjectionChanged += handler, handler => canvas.ProjectionChanged -= handler)
                   .Within(_ => moved)
               from resized in when(docked is PaneHost.Raster, Windowed).As()
               select unit).Scoped(Some(_scope))
           from measured in restage
           select unit;

    private IO<Unit> Windowed
        => (HostEvent.Of<EventArgs>(handler => canvas.SizeChanged += handler, handler => canvas.SizeChanged -= handler).Signal()
            + HostEvent.Of<EventArgs>(handler => canvas.Shown += handler, handler => canvas.Shown -= handler).Signal()
            + Optional(canvas.ParentWindow).Map(static editor => HostEvent.Of<EventArgs>(handler => editor.SizeChanged += handler, handler => editor.SizeChanged -= handler).Signal()
                + HostEvent.Of<EventArgs>(handler => editor.LocationChanged += handler, handler => editor.LocationChanged -= handler).Signal()
                + HostEvent.Of<EventArgs>(handler => editor.LogicalPixelSizeChanged += handler, handler => editor.LogicalPixelSizeChanged -= handler).Signal()
                + HostEvent.Of<EventArgs>(handler => editor.WindowStateChanged += handler, handler => editor.WindowStateChanged -= handler).Signal())
                .IfNone(HostEvent.Empty<Unit>())).PerTurn().Within(_ => Cover);

    public IO<Unit> Cover => docked switch {
        PaneHost.AppKit appKit when OperatingSystem.IsMacOS() => Covering(appKit.Host, canvas),
        PaneHost.Raster raster => Optional(canvas.ParentWindow)
            .Map(editor => raster.Host.Cover(editor, HashMap((s_region, (editor, canvas.RectangleToScreen(new RectangleF(canvas.Size)))))))
            .IfNone(() => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, nameof(canvas.ParentWindow)))),
        PaneHost.AppKit => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, docked)),
    };

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Covering(AppKitPaneHost host, Canvas canvas)
        => IO.lift(() => Conversions.Cast<NSView>(canvas.ControlObject)).Bind(view => host.Cover(None, HashMap((s_region, view))));

    public IO<Unit> Apply(Seq<PaneChange> changes)
        => IO.lift(() => OwnsDocument ? changes.Map(static change => change switch {
            PaneChange.Opened opened when opened.Plane == PanePlane.Framed => opened with { Plane = PanePlane.Above },
            PaneChange.Moved moved => moved with { Region = Some(s_region) },
            _ => change,
        }) : changes.Filter(static change => change is PaneChange.Closed)).Bind(docked.Hosted.Apply).OnMainThread;

    public IO<Unit> Run(bool frames) => docked.Hosted.Run(frames);

    public void Dispose() => _scope.Dispose();
}
