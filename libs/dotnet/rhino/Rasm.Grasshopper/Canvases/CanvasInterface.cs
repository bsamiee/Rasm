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
using Wacton.Unicolour;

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
        => from node in IO.lift(static () => SettingsNode.Current)
           let fallback = new SessionLayout(new Key.Named(Interface.Tools.Head.Map(static tool => tool.Name).IfNone(typeof(TState).Name)))
           select Preference.Stored<SessionLayout>(node, new Key.Named(typeof(TState).FullName ?? typeof(TState).Name))
               .Map(stored => Pinned(stored.IfNone(fallback)), static layout => Some(Pinned(layout)))
               .State;

    private static SessionLayout Pinned(SessionLayout layout) => layout with { Panel = PanelState.Undocked };
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CanvasPaneHost(PaneHost docked, Canvas canvas, Func<Document, HashMap<Key, Guid>> targets) : IPaneHost {

    // --- [STATE]

    private enum Motion { Still, Projected, Settling }

    private sealed record Framed(int Order) {
        public Option<PaneChange.Moved> Placement { get; init; }
        public Option<Painting> Painting { get; init; }
        public Option<(Bitmap Image, bool Flipped)> Raster { get; init; }
        public RectangleF Bounds { get; init; }

        public void Draw(Graphics graphics) {
            _ = (from moved in Placement
                 from raster in Raster
                 let clip = SKRect.Intersect(moved.Frame, moved.Clip)
                 where !clip.IsEmpty && !Bounds.IsEmpty
                 let horizontal = (clip.Left - moved.Frame.Left) / moved.Frame.Width
                 let vertical = (clip.Top - moved.Frame.Top) / moved.Frame.Height
                 let width = clip.Width / moved.Frame.Width
                 let height = clip.Height / moved.Frame.Height
                 let bitmap = raster.Image
                 let source = new RectangleF(horizontal * bitmap.Width, (raster.Flipped ? 1f - vertical - height : vertical) * bitmap.Height,
                     width * bitmap.Width, height * bitmap.Height)
                 let target = new RectangleF(Bounds.Left + horizontal * Bounds.Width, Bounds.Top + vertical * Bounds.Height,
                     width * Bounds.Width, height * Bounds.Height)
                 select (bitmap, raster.Flipped, source, target)).Iter(draw => {
                     using IDisposable transform = graphics.SaveTransformState();
                     graphics.TranslateTransform(0f, draw.Flipped ? draw.target.Top + draw.target.Bottom : 0f);
                     graphics.ScaleTransform(1f, draw.Flipped ? -1f : 1f);
                     graphics.DrawImage(draw.bitmap, draw.source, draw.target);
                 });
        }

        public IO<Framed> Painted(float scale)
            => (from moved in Placement
                from painting in Painting
                where !moved.Frame.IsEmpty
                select new Composition(moved.Frame.Size, (painting, SKRect.Create(moved.Frame.Size), moved.Opacity)))
                .Traverse(composition => Products.Acquired(Capture.Image(new SKImageInfo(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul))
                        .Run(composition, scale))
                    .Bind(image => Products.Transfer(
                        () => new Bitmap(image.Width, image.Height, PixelFormat.Format32bppRgba),
                        bitmap => IO.lift(() => {
                            using BitmapData data = bitmap.Lock();
                            SKImageInfo format = new(image.Width, image.Height,
                                (data.TranslateArgbToData(Colors.Red.ToArgb()) & 0xFF) is 0xFF ? SKColorType.Rgba8888 : SKColorType.Bgra8888,
                                data.PremultipliedAlpha ? SKAlphaType.Premul : SKAlphaType.Unpremul);
                            return Fault.Unless(image.ReadPixels(format, data.Data, data.ScanWidth), RhinoReason.Unfinished, format).Map(_ => (bitmap, data.Flipped));
                        }))).Bracket()).As()
                .Map(raster => this with { Raster = raster });
    }

    private static readonly Key s_region = new Key.Named(nameof(Canvas));

    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private HashMap<Key, Framed> _framed;
    private Motion _motion;

    // --- [STAGE]

    public IO<Stage> Stage => docked.Hosted.Stage.Map(Staged);

    public IO<HostAppearance> Appearance => docked.Hosted.Appearance.Map(platform => CanvasAppearance.Of(platform, canvas.Skin));

    private Stage Staged(Stage measured) {
        IMatrix projection = canvas.ContentToControl;
        Option<(Unicolour Darkest, Unicolour Lightest)> beneath = Some(CanvasAppearance.Beneath(canvas.Skin));
        return measured with {
            Moving = _motion is not Motion.Still,
            Targets = Optional(canvas.Document)
                .Map(document => toHashMap(targets(document).AsIterable().Choose(row =>
                    from item in Optional(document.Objects.Find(row.Value))
                    let control = projection.TransformPoint(item.Attributes.Pivot)
                    select (row.Key, new SKPoint(control.X, control.Y)))))
                .IfNone(HashMap<Key, SKPoint>()),
            Regions = measured.Regions.Map(region => region with { Beneath = beneath }).Strict(),
        };
    }

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) {
        IO<bool> Forward(HostSignal signal)
            => signal switch {
                HostSignal.Staged staged => answer(new HostSignal.Staged(Staged(staged.Stage))),
                HostSignal.Appeared appeared => answer(new HostSignal.Appeared(CanvasAppearance.Of(appeared.Appearance, canvas.Skin))),
                HostSignal.Received or HostSignal.Pointed or HostSignal.Ticked or HostSignal.Closed or HostSignal.Animating => answer(signal),
            };
        IO<Unit> restage = Stage.Bind(stage => answer(new HostSignal.Staged(stage))).Map(unit);
        IO<Unit> watches =
            from covered in Covered
            from appeared in CanvasAppearance.Changed.Within(_ => Appearance.Bind(appearance => answer(new HostSignal.Appeared(appearance))).Map(unit))
            from modified in HostEvent.Of<EventHandler, EventArgs>(handler => canvas.DocumentModified += handler, handler => canvas.DocumentModified -= handler,
                static deliver => (_, args) => deliver(args)).Within(_ => restage)
            from projected in HostEvent.Of<ProjectionChangedEventArgs>(handler => canvas.ProjectionChanged += handler, handler => canvas.ProjectionChanged -= handler)
                .Within(_ => IO.lift(() => _motion = Motion.Projected).Bind(_ => restage))
            from settled in MainLoop.Idle.Within(_ => _motion switch {
                Motion.Projected => IO.lift(() => _motion = Motion.Settling).Map(unit),
                Motion.Settling => IO.lift(() => _motion = Motion.Still).Bind(_ => restage),
                Motion.Still => unitIO,
            })
            from painted in CanvasPass.AfterObjects.Within(canvas, (args, _) =>
                toSeq(_framed.Values.OrderBy(static pane => pane.Order)).Iter(pane => pane.Draw(args.Graphics.Content)))
            from recovered in when(OperatingSystem.IsWindows(), Windowed).As()
            select unit;
        return docked.Hosted.Listen(Forward) >> watches.Scoped(Some(_scope));
    }

    private IO<Unit> Windowed
        => (HostEvent.Of<EventArgs>(handler => canvas.SizeChanged += handler, handler => canvas.SizeChanged -= handler).Signal
                + Optional(canvas.ParentWindow).Map(static editor => HostEvent.Of<EventArgs>(handler => editor.SizeChanged += handler, handler => editor.SizeChanged -= handler).Signal
                    + HostEvent.Of<EventArgs>(handler => editor.LocationChanged += handler, handler => editor.LocationChanged -= handler).Signal).IfNone(HostEvent.Empty<Unit>()))
            .Within(_ => Covered, Delivery.Posted);

    private IO<Unit> Covered
        => docked switch {
            PaneHost.AppKit appKit when OperatingSystem.IsMacOS() => Covering(appKit.Host, canvas),
            PaneHost.Raster raster => Optional(canvas.ParentWindow)
                .Map(editor => raster.Host.Cover(editor, HashMap<Key, (Eto.Forms.Window Owner, RectangleF Frame)>((s_region, (editor, canvas.RectangleToScreen(new RectangleF(canvas.Size)))))))
                .IfNone(() => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, nameof(canvas.ParentWindow)))),
            PaneHost.AppKit => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, docked)),
        };

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Covering(AppKitPaneHost host, Canvas canvas) => host.Cover(None, HashMap((s_region, (NSView)canvas.ControlObject)));

    // --- [CHANGES]

    private sealed record Batch(HashMap<Key, Framed> Panes, HashSet<Key> Dirty, Seq<PaneChange> Passed) {
        public Batch Add(Canvas canvas, PanePlane plane, PaneChange change)
            => change switch {
                PaneChange.Opened opened when opened.Plane == PanePlane.Framed => this with {
                    Panes = Panes.Add(opened.Pane, new Framed(toSeq(Panes.Values).Map(static pane => pane.Order + 1).Max(0))),
                    Passed = Passed.Add(opened with { Plane = plane }),
                },
                PaneChange.Moved moved when Panes.ContainsKey(moved.Pane) => this with {
                    Dirty = Panes[moved.Pane].Placement.Exists(last => last.Frame.Size == moved.Frame.Size && last.Opacity.Equals(moved.Opacity))
                        ? Dirty : Dirty.TryAdd(moved.Pane),
                    Panes = Panes.SetItem(moved.Pane, pane => pane with {
                        Placement = Some(moved),
                        Bounds = canvas.Map(new RectangleF(moved.Frame.Left, moved.Frame.Top, moved.Frame.Width, moved.Frame.Height),
                            CoordinateSystem.Control, CoordinateSystem.Content),
                    }),
                    Passed = Passed.Add(moved with { Region = Some(s_region) }),
                },
                PaneChange.Painted painted when Panes.ContainsKey(painted.Pane) => this with {
                    Panes = Panes.SetItem(painted.Pane, pane => pane with { Painting = Some(painted.Painting) }),
                    Dirty = Dirty.TryAdd(painted.Pane),
                },
                PaneChange.Closed closed when Panes.ContainsKey(closed.Pane) => this with {
                    Panes = Panes.Remove(closed.Pane),
                    Dirty = Dirty.Remove(closed.Pane),
                    Passed = Passed.Add(closed),
                },
                PaneChange.Opened or PaneChange.Moved or PaneChange.Painted or PaneChange.Closed or PaneChange.Backed or PaneChange.Touchable
                    or PaneChange.Placed or PaneChange.Spoken or PaneChange.Pointing or PaneChange.Entering or PaneChange.Focused or PaneChange.Lifted
                    or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => this with { Passed = Passed.Add(change) },
            };
    }

    public IO<Unit> Apply(Seq<PaneChange> changes)
        => (from before in IO.lift(() => _framed)
            let plane = docked is PaneHost.AppKit ? PanePlane.Above : PanePlane.Docked
            let batch = changes.Fold(new Batch(before, [], []), (held, change) => held.Add(canvas, plane, change))
            let scale = canvas.ParentWindow?.LogicalPixelSize ?? Eto.Forms.Screen.PrimaryScreen.LogicalPixelSize
            from rendered in batch.Dirty.ToSeq().MapM(key => Products.Acquired(batch.Panes[key].Painted(scale), fresh => IO.lift(() => Release(key, fresh)))
                .Map(fresh => (key, fresh)))
            from applied in docked.Hosted.Apply(batch.Passed)
            from updated in IO.lift(() => {
                _framed = batch.Panes.SetItems(rendered);
                before.AsIterable().Iter(row => Release(row.Key, row.Value));
            })
            from redrawn in when(before != _framed, IO.lift(canvas.ScheduleRedraw)).As()
            select unit).Bracket();

    private Unit Release(Key key, Framed pane)
        => pane.Raster.Filter(image => !_framed.Find(key).Bind(static held => held.Raster)
            .Exists(current => ReferenceEquals(current.Image, image.Image))).Iter(static image => image.Image.Dispose());

    public IO<Unit> Run(bool frames) => docked.Hosted.Run(frames);

    public void Dispose() {
        _scope.Dispose();
        HashMap<Key, Framed> held = _framed;
        _framed = [];
        held.AsIterable().Iter(row => Release(row.Key, row.Value));
    }
}
