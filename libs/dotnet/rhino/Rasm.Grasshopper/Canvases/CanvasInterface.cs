using System.Runtime.Versioning;
using AppKit;
using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Eto;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Rendering;
using SkiaSharp;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CanvasInterface<TState>(Interface<TState> Interface, Func<Canvas, StateSource<TState>> State) where TState : notnull {
    public Func<Document, HashMap<Key, Guid>> Targets { get; init; } = static _ => HashMap<Key, Guid>();
    public required TimeProvider Clock { get; init; }

    // --- [EXTENSION]

    public EditorExtension Extension
        => new EditorExtension.Attached(editor =>
            from scope in IO.env
            from slot in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
            from released in Products.Released(Products.Clear(slot))
            from opened in Products.Replace(slot, Opened(editor.Canvas))
            from reopened in HostEvent.Of<EventHandler, EventArgs>(handler => editor.Canvas.DocumentChanged += handler, handler => editor.Canvas.DocumentChanged -= handler, static deliver => (_, args) => deliver(args))
                .Within(_ => Products.Replace(slot, Opened(editor.Canvas)).Scoped(Some(scope)))
            select unit);

    private IO<Unit> Opened(Canvas canvas)
        => from control in Products.Acquired(IO.lift(() => new InterfaceControl(Clock)))
           from host in Products.Acquired(IO.lift(() => new CanvasPaneHost(control.Host, canvas, Targets)))
           from appearance in host.Appearance
           from store in Products.Acquired(Store.Open(State(canvas), appearance.Format))
           from layout in Layout
           from session in Products.Acquired(InterfaceSession.Open(host, store, layout, Interface, Clock))
           select unit;

    // --- [LAYOUT]

    private IO<StateSource<SessionLayout>> Layout
        => IO.lift(() => {
            SessionLayout fallback = Pinned(new SessionLayout(Interface.Tools.Head.Map(static tool => (Key)new Key.Named(tool.Name)).IfNone(() => new Key.Named(typeof(TState).Name))));
            return SettingsNode.Current
                .Map(node => Preference.Stored<SessionLayout>(node, new Key.Named(Optional(typeof(TState).FullName).IfNone(typeof(TState).Name)))
                    .Map(stored => Pinned(stored.IfNone(fallback)), static layout => Some(Pinned(layout)))
                    .State)
                .IfFail(_ => StateSource.Held(fallback));
        });

    private static SessionLayout Pinned(SessionLayout layout) => layout with { Panel = PanelState.Undocked };
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CanvasPaneHost(PaneHost docked, Canvas canvas, Func<Document, HashMap<Key, Guid>> targets) : IPaneHost {

    // --- [STATE]

    private sealed record Framed(Option<RectangleF> Frame, Option<Bitmap> Raster);

    private static readonly Key s_region = new Key.Named(nameof(Canvas));

    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private readonly Atom<HashMap<Key, Framed>> _framed = Atom(HashMap<Key, Framed>());
    private readonly Atom<(bool Moving, bool Projected)> _motion = Atom((Moving: false, Projected: false));
    private readonly Atom<Func<HostSignal, IO<bool>>> _answer = Atom<Func<HostSignal, IO<bool>>>(static _ => IO.pure(value: false));

    // --- [STAGE]

    public IO<Stage> Stage => docked.Hosted.Stage.Map(Staged);

    public IO<HostAppearance> Appearance => docked.Hosted.Appearance.Bind(platform => CanvasAppearance.Over(platform, canvas));

    private Stage Staged(Stage measured)
        => measured with {
            Moving = _motion.Value.Moving,
            Targets = Optional(canvas.Document)
                .Map(document => toHashMap(targets(document).AsIterable().Choose(row => Optional(document.Objects.Find(row.Value)).Map(item => (row.Key, Pointed(item.Attributes.Pivot))))))
                .IfNone(HashMap<Key, SKPoint>()),
            Regions = measured.Regions.Map(region => region with { Beneath = CanvasAppearance.Beneath(canvas.Skin) }).Strict(),
        };

    private SKPoint Pointed(PointF content) {
        PointF control = canvas.ContentToControl.TransformPoint(content);
        return new SKPoint(control.X, control.Y);
    }

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer)
        => from kept in _answer.SwapIO(_ => answer)
           from registered in docked.Hosted.Listen(Rewritten)
           from watched in Watches.Scoped(Some(_scope))
           select unit;

    private IO<bool> Sent(HostSignal signal) => _answer.ValueIO.Bind(answer => answer(signal));

    private IO<bool> Rewritten(HostSignal signal)
        => signal switch {
            HostSignal.Staged { Stage: var measured } => Sent(new HostSignal.Staged(Staged(measured))),
            HostSignal.Appeared { Appearance: var platform } => CanvasAppearance.Over(platform, canvas).Bind(appeared => Sent(new HostSignal.Appeared(appeared))),
            HostSignal.Received or HostSignal.Pointed or HostSignal.Ticked or HostSignal.Closed or HostSignal.Animating => Sent(signal),
        };

    private IO<Unit> Restaged => Stage.Bind(stage => Sent(new HostSignal.Staged(stage))).Map(static _ => unit);

    private IO<Unit> Watches
        => from covered in Covered
           from appeared in CanvasAppearance.Changed.Within(_ => Appearance.Bind(appearance => Sent(new HostSignal.Appeared(appearance))).Map(static _ => unit))
           from projected in HostEvent.Of<ProjectionChangedEventArgs>(handler => canvas.ProjectionChanged += handler, handler => canvas.ProjectionChanged -= handler)
               .Within(_ => IO.lift(() => _motion.Swap(static _ => (Moving: true, Projected: true))).Bind(_ => Restaged))
           from settled in MainLoop.Idle.Within(_ => IO.lift(() => _motion.Value).Bind(motion => motion switch {
               (true, true) => IO.lift(() => _motion.Swap(static held => held with { Projected = false })).Map(static _ => unit),
               (true, false) => IO.lift(() => _motion.Swap(static _ => (Moving: false, Projected: false))).Bind(_ => Restaged),
               (false, _) => unitIO,
           }))
           from painted in HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintObjects += handler, handler => canvas.AfterPaintObjects -= handler)
               .Within(args => IO.lift(() => toSeq(_framed.Value.Values)
                   .Choose(static framed => from frame in framed.Frame from raster in framed.Raster select (Frame: frame, Raster: raster))
                   .Iter(held => args.Graphics.Content.DrawImage(held.Raster, held.Frame))))
           from recovered in when(OperatingSystem.IsWindows(), Windowed).As()
           select unit;

    private IO<Unit> Windowed
        => (HostEvent.Of<EventArgs>(handler => canvas.SizeChanged += handler, handler => canvas.SizeChanged -= handler).Signal
                + Optional(Editor.Instance).Map(static editor => HostEvent.Of<EventArgs>(handler => editor.SizeChanged += handler, handler => editor.SizeChanged -= handler).Signal
                    + HostEvent.Of<EventArgs>(handler => editor.LocationChanged += handler, handler => editor.LocationChanged -= handler).Signal).IfNone(HostEvent.Empty<Unit>()))
            .Within(_ => Covered, Delivery.Posted);

    private IO<Unit> Covered
        => docked switch {
            PaneHost.AppKit appKit when OperatingSystem.IsMacOS() => Covering(appKit.Host, canvas),
            PaneHost.Raster raster => Optional(Editor.Instance)
                .Map(editor => raster.Host.Cover(editor, HashMap<Key, (Eto.Forms.Window Owner, RectangleF Frame)>((s_region, (editor, canvas.RectangleToScreen(new RectangleF(canvas.Size)))))))
                .IfNone(unitIO),
            PaneHost.AppKit => unitIO,
        };

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Covering(AppKitPaneHost host, Canvas canvas) => host.Cover(None, HashMap((s_region, (NSView)canvas.ControlObject)));

    // --- [CHANGES]

    public IO<Unit> Apply(Seq<PaneChange> changes)
        => changes.MapM(change => change switch {
            PaneChange.Opened { Plane: var plane } => plane == PanePlane.Framed,
            PaneChange.Moved { Pane: var pane } => _framed.Value.ContainsKey(pane),
            PaneChange.Painted { Pane: var pane } => _framed.Value.ContainsKey(pane),
            PaneChange.Closed { Pane: var pane } => _framed.Value.ContainsKey(pane),
            PaneChange.Backed or PaneChange.Touchable or PaneChange.Placed or PaneChange.Spoken or PaneChange.Pointing or PaneChange.Entering
                or PaneChange.Focused or PaneChange.Lifted or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => false,
        } switch {
            true => Tracked(change).Map(static _ => Option<PaneChange>.None),
            false => IO.pure(Some(change)),
        })
            .Bind(passed => docked.Hosted.Apply(passed.Somes().Strict()));

    public IO<Unit> Run(bool frames) => docked.Hosted.Run(frames);

    private IO<Unit> Tracked(PaneChange change)
        => change switch {
            PaneChange.Opened { Pane: var pane } => IO.lift(() => _framed.Swap(held => held.AddOrUpdate(pane, new Framed(None, None)))).Map(static _ => unit),
            PaneChange.Moved { Pane: var pane, Frame: var frame } => IO.lift(() => _framed.Swap(held => held.TrySetItem(pane, framed => framed with {
                Frame = Some(canvas.Map(new RectangleF(frame.Left, frame.Top, frame.Width, frame.Height), CoordinateSystem.Control, CoordinateSystem.Content)),
            }))).Bind(_ => Redrawn),
            PaneChange.Painted { Pane: var pane, Painting: var painting } =>
                from frame in IO.lift(() => _framed.Value.Find(pane).Bind(static framed => framed.Frame))
                from raster in frame.Traverse(held => Rastered(painting, held)).As()
                from kept in IO.lift(() => _framed.Swap(held => held.TrySetItem(pane, framed => Released(framed) with { Raster = raster })))
                from redrawn in Redrawn
                select unit,
            PaneChange.Closed { Pane: var pane } => IO.lift(() => _framed.Value.Find(pane).Iter(static framed => Released(framed)))
                .Bind(_ => IO.lift(() => _framed.Swap(held => held.Remove(pane))))
                .Bind(_ => Redrawn),
            PaneChange.Backed or PaneChange.Touchable or PaneChange.Placed or PaneChange.Spoken or PaneChange.Pointing or PaneChange.Entering
                or PaneChange.Focused or PaneChange.Lifted or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => unitIO,
        };

    private IO<Unit> Redrawn => IO.lift(canvas.ScheduleRedraw);

    private static Framed Released(Framed framed) => framed.Raster.Iter(static raster => raster.Dispose()).Return(framed with { Raster = None });

    private IO<Bitmap> Rastered(Painting painting, RectangleF frame)
        => IO.lift(() => (Scale: canvas.ParentWindow?.LogicalPixelSize ?? Eto.Forms.Screen.PrimaryScreen.LogicalPixelSize, canvas.Projection.Zoom))
            .Bind(held => Products.Transfer(
                () => new Bitmap(int.Max(1, (int)MathF.Ceiling(frame.Width * held.Zoom * held.Scale)), int.Max(1, (int)MathF.Ceiling(frame.Height * held.Zoom * held.Scale)), PixelFormat.Format32bppRgba),
                bitmap => IO.lift(Drawn(painting, bitmap, held.Zoom * held.Scale)).Map(_ => bitmap)));

    private static Fin<Unit> Drawn(Painting painting, Bitmap bitmap, float scale) {
        using BitmapData rows = bitmap.Lock();
        SKImageInfo info = new(bitmap.Width, bitmap.Height, SKColorType.Rgba8888, SKAlphaType.Premul);
        using SKSurface? surface = SKSurface.Create(info, rows.Data, rows.ScanWidth);
        using Painter painter = new(new PaintDevice.Raster(), info, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        return Optional(surface).ToFin(Fault.Of(RhinoReason.Missing, info))
            .Bind(owned => IO.lift(() => owned.Canvas.Scale(scale)).Bind(_ => painter.Draw(owned.Canvas, painting, [])).RunSafe());
    }

    // --- [RELEASE]

    public void Dispose()
        => ignore(IO.lift(() => toSeq(_framed.Value.Values).Iter(static framed => Released(framed)))
            .Bind(_ => IO.lift(() => _framed.Swap(static _ => [])))
            .Bind(_ => IO.lift(_scope.Dispose))
            .RunSafe());
}
