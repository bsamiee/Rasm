using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Eto;
using Eto.Forms;
using Foundation;
using Metal;
using Rasm.Traversals;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Eto.Input;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Rendering;
using Rasm.UI.Typography;
using SkiaSharp;
using UniformTypeIdentifiers;

[assembly: ExportInitializer(typeof(AppKitInitializer), PlatformID = "macOS")]

namespace Rasm.UI.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class AppKitPaneHost : IPaneHost {

    // --- [STATE]

    private sealed record Overlay(NSWindow Window, AppKitHostView View, HashMap<Key, NSView> Views, EnvIO Watched);

    private readonly TimeProvider _clock;
    private readonly AppKitHostView _docked;
    private readonly IDisposable _appearing;
    private readonly NSObject _monitored;
    private readonly NSObject _resigned;
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private HashMap<Key, (AppKitPaneView View, PanePlane Plane, int Order, Option<Key> Region)> _panes;
    private HashMap<(PaintDevice Device, bool Extended), Painter> _painters;
    private HashMap<Key, (NSPanel Panel, AppKitHostView View)> _floated;
    private Seq<Overlay> _overlays;
    private Option<NSWindow> _origin;
    private Option<NSResponder> _rested;
    private Option<KeyName> _chorded;
    private Option<AppKitPaneView> _scrolling;
    private Option<Key> _focused;
    private Option<Key> _entering;
    private CursorShape _cursor = CursorShape.Default;
    private double _ticked;
    private bool _disposed;

    public AppKitPaneHost(TimeProvider clock) {
        _clock = clock;
        _docked = new AppKitHostView(this);
        Docked = new NativeControlHost(_docked);
        _appearing = AppKitAppearance.Watch(IO.lift(Appeared)).Run();
        _resigned = NSNotificationCenter.DefaultCenter.AddObserver(NSApplication.DidResignActiveNotification, _ => Released(KeyModifiers.None));
        _monitored = NSEvent.AddLocalMonitorForEventsMatchingMask(NSEventMask.KeyUp | NSEventMask.FlagsChanged, monitored => {
            Released(AppKitPaneView.Modifiers(monitored.ModifierFlags));
            return monitored;
        });
    }

    public Func<Key, Option<AccessibilityNode>, IO<Control>> Native { get; init; } = static (_, _) => IO.pure<Control>(new Panel());

    public Control Docked { get; }

    public Shaping Shaping { get; } = new();

    internal AppKitTransfer Transfer { get; } = new();

    internal NSCursor Pointer
        => _cursor.Map(
            @default: NSCursor.ArrowCursor, pointer: NSCursor.PointingHandCursor, text: NSCursor.IBeamCursor, crosshair: NSCursor.CrosshairCursor, move: NSCursor.OpenHandCursor,
            grab: NSCursor.OpenHandCursor, grabbing: NSCursor.ClosedHandCursor, columnResize: NSCursor.ColumnResizeCursor, rowResize: NSCursor.RowResizeCursor,
            notAllowed: NSCursor.OperationNotAllowedCursor);

    private Option<Overlay> Origin => _overlays.Find(overlay => _origin.Exists(window => overlay.Window.Equals(window))) || _overlays.Head;

    private AppKitHostView Staging => Origin.Map(static held => held.View).IfNone(_docked);

    private Option<Key> Keyboard => _entering || _focused || toSeq(_panes.AsIterable().OrderByDescending(static held => held.Value.Order)).Head.Map(static held => held.Key);

    private Seq<AppKitHostView> Seats => toSeq(_floated.Values).Map(static held => held.View) + _overlays.Map(static held => held.View) + Seq(_docked);

    private Painter Painting(PaintDevice device, bool extended)
        => _painters.Find((device, extended)).IfNone(() => {
            (_, _, SKColorType color, SKColorSpace space) = AppKitPaneView.Formatted(extended);
            Painter made = new(device, new SKImageInfo(0, 0, color, SKAlphaType.Premul, space), new SKSurfaceProperties(SKPixelGeometry.Unknown));
            HashMap<(PaintDevice Device, bool Extended), Painter> lost = _painters.Filter((key, _) => (key.Device, device) is (PaintDevice.Graphite, PaintDevice.Graphite) && key.Device != device);
            lost.Iter(static (_, painter) => painter.Dispose());
            _painters = _painters.RemoveRange(lost.Keys).Add((device, extended), made);
            return made;
        });

    // --- [STAGE]

    public IO<Stage> Stage => IO.lift(Measured);

    public IO<HostAppearance> Appearance => IO.lift(() => Staging).Bind(seat => AppKitAppearance.Read(seat, Shaping));

    public IO<Unit> Cover(Option<NSWindow> origin, HashMap<Key, NSView> views)
        => IO.lift(() => {
            _origin = origin;
            return Regrouped(views);
        });

    internal Unit Staged()
        => _overlays.Exists(static held => held.Views.Exists((_, view) => !held.Window.Equals(view.Window))) switch {
            true => Regrouped(toHashMap(_overlays.Bind(static held => toSeq(held.Views.AsIterable())))),
            false => Placed(),
        };

    private Unit Regrouped(HashMap<Key, NSView> views) {
        Seq<Overlay> prior = _overlays;
        prior.Iter(static held => held.Watched.Dispose());
        _overlays = toSeq(views.AsIterable().Choose(static view => Optional(view.Value.Window).Map(window => (Window: window, view.Key, View: view.Value))).GroupBy(static held => held.Window))
            .Map(group => Watched(new Overlay(
                group.Key,
                prior.Find(held => held.Window.Equals(group.Key)).Map(static held => held.View).IfNone(() => new AppKitHostView(this)),
                toHashMap(group.Select(static held => (held.Key, held.View))),
                EnvIO.New(token: CancellationToken.None))))
            .Strict();
        _overlays.Iter(static held => Optional(held.Window.ContentView).Filter(content => !toSeq(content.Subviews).Last.Exists(top => ReferenceEquals(top, held.View)))
            .Iter(content => content.AddSubview(held.View)));
        Stacked();
        prior.Filter(held => !_overlays.Exists(next => ReferenceEquals(next.View, held.View))).Iter(static gone => {
            gone.View.RemoveFromSuperview();
            gone.View.Dispose();
        });
        return Placed();
    }

    private Overlay Watched(Overlay overlay) {
        ignore(toSeq(overlay.Views.Values).Traverse(view => IO.lift(() => ignore(view.PostsFrameChangedNotifications = true))
                .Bind(_ => use(() => NSNotificationCenter.DefaultCenter.AddObserver(NSView.FrameChangedNotification, _ => Staged(), view)))).As()
            .Bind(_ => Seq(NSWindow.DidMoveNotification, NSWindow.DidResizeNotification)
                .Traverse(name => use(() => NSNotificationCenter.DefaultCenter.AddObserver(name, _ => Staged(), overlay.Window))).As())
            .Run(overlay.Watched));
        return overlay;
    }

    private Unit Placed() {
        _overlays.Iter(static held => Optional(held.View.Superview).Iter(content => held.View.Frame = held.Views.Values
            .Where(static view => Optional(view.Window).IsSome)
            .Select(view => content.ConvertRectFromView(view.Bounds, view))
            .Aggregate(CGRect.Empty, static (union, frame) => union.IsEmpty ? frame : CGRect.Union(union, frame))));
        _panes.Iter((key, held) => ignore(Laid(key, held.View)));
        ignore(Presented());
        return ignore(Sent(new HostSignal.Staged(Measured())));
    }

    internal Unit Appeared() => ignore(AppKitAppearance.Read(Staging, Shaping).Bind(read => IO.lift(() => Sent(new HostSignal.Appeared(read)))).RunSafe());

    private Stage Measured() {
        AppKitHostView staging = Staging;
        CGRect bounds = staging.Bounds;
        return new Stage(
            SKRect.Create((float)bounds.Width, (float)bounds.Height),
            Optional(staging.Window).Map(static window => (float)window.BackingScaleFactor).IfNone(static () => (float)NSScreen.MainScreen.BackingScaleFactor)) {
            Panel = Origin.Bind(_ => PaneHost.Edged(Flat(bounds), Flat(Across(_docked, _docked.Bounds, staging)))),
            Regions = _overlays.Bind(held => toSeq(held.Views.AsIterable())
                .Filter(static view => Optional(view.Value.Window).IsSome)
                .Map(view => new StageRegion(view.Key, Flat(Across(view.Value, view.Value.Bounds, staging))) {
                    Window = Some(held.View).Filter(cover => !ReferenceEquals(cover, staging)).Map(cover => Flat(Across(cover, cover.Bounds, staging))),
                })).Strict(),
            Window = Docked.Parent is Window,
            Activity = staging.Activity,
        };
    }

    private static SKRect Flat(CGRect rect) => SKRect.Create((float)rect.X, (float)rect.Y, (float)rect.Width, (float)rect.Height);

    private static CGRect Across(NSView origin, CGRect rect, NSView destination)
        => (from source in Optional(origin.Window)
            from target in Optional(destination.Window)
            where !ReferenceEquals(source, target)
            select destination.ConvertRectFromView(target.ConvertRectFromScreen(source.ConvertRectToScreen(origin.ConvertRectToView(rect, aView: null))), aView: null))
           .IfNone(() => destination.ConvertRectFromView(rect, origin));

    private AppKitHostView Housed(Option<Key> region)
        => region.Bind(key => _overlays.Find(held => held.Views.ContainsKey(key))).Map(static held => held.View).IfNone(() => Staging);

    private Option<AppKitHostView> Seat(Key pane) => _panes.Find(pane).Map(held => Seated(pane, held.Plane, held.Region));

    private AppKitHostView Seated(Key key, PanePlane plane, Option<Key> region)
        => plane.Switch(
            (Host: this, Key: key, Region: region),
            docked: static state => state.Host._docked,
            above: static state => state.Host.Housed(state.Region),
            window: static state => state.Host._floated.Find(state.Key).Map(static held => held.View).IfNone(state.Host._docked),
            framed: static state => state.Host._docked);

    private Unit Stacked()
        => Seats.Iter(seat => {
            Seq<AppKitPaneView> seated = toSeq(_panes.AsIterable().OrderBy(static held => held.Value.Order)).Filter(held => ReferenceEquals(Seated(held.Key, held.Value.Plane, held.Value.Region), seat)).Map(static held => held.Value.View);
            seat.Content.Subviews = [.. seated.Bind(static pane => pane.Layers)];
            seat.Spaced(seated.Map(static pane => pane.Spacing).Max(0f));
        });

    private Unit Laid(Key key, AppKitPaneView pane) {
        AppKitHostView staging = Staging;
        SKRect area = pane.Area;
        CGRect rect = new(area.Left, area.Top, area.Width, area.Height);
        _floated.Find(key).Iter(held => Optional(staging.Window).Iter(window => held.Panel.SetFrame(window.ConvertRectToScreen(staging.ConvertRectToView(rect, aView: null)), display: true)));
        return (from seat in Optional(pane.Root.Superview)
                from window in Optional(seat.Window)
                select pane.Laid(Across(staging, rect, seat), (float)window.BackingScaleFactor)).IfNone(unit);
    }

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => ignore(_answer = answer));

    public IO<Unit> Run(bool frames) => IO.lift(() => Seats.Iter(seat => ignore(seat.Running(frames))));

    internal bool Sent(HostSignal signal) => _answer(signal).RunSafe().IfFail(alternative: false);

    internal Unit Ticked(double target) {
        bool fresh = target > _ticked;
        _ticked = double.Max(_ticked, target);
        return fresh switch {
            true => ignore(Sent(new HostSignal.Ticked(NodaTime.Duration.FromTimeSpan(_clock.GetElapsedTime(0L)) + NodaTime.Duration.FromSeconds(target - CAAnimation.CurrentMediaTime())))),
            false => unit,
        };
    }

    internal bool Chorded(AppKitHostView seat, NSEvent theEvent) {
        Option<KeyName> taken = from pane in Keyboard
                                from keyed in AppKitPaneView.Keyed(theEvent)
                                where Seat(pane).Exists(held => ReferenceEquals(held, seat)) && Sent(new HostSignal.Received(pane, new InputEvent.Pressed(keyed.Key) { Modifiers = keyed.Modifiers, Repeated = theEvent.IsARepeat }))
                                select keyed.Key;
        _chorded = taken || _chorded;
        return taken.IsSome;
    }

    internal NSView? Scrolled(NSEvent current, Func<NSView?> tested)
        => (current.Type, current.Phase, current.MomentumPhase) switch {
            (NSEventType.ScrollWheel, NSEventPhase.Began or NSEventPhase.MayBegin, _) => Unlatched(tested),
            (NSEventType.ScrollWheel, NSEventPhase.None, NSEventPhase.None) => tested(),
            (NSEventType.ScrollWheel, _, _) => _scrolling.Map(static NSView (pane) => pane).ValueUnsafe(),
            _ => tested(),
        };

    internal bool Latched(AppKitPaneView pane, NSEvent current, bool taken) {
        _scrolling = (taken, current.Phase) switch {
            (true, NSEventPhase.Began or NSEventPhase.MayBegin) => pane,
            _ => _scrolling,
        };
        return taken;
    }

    private NSView? Unlatched(Func<NSView?> tested) {
        _scrolling = None;
        return tested();
    }

    internal Option<NSResponder> Covered(AppKitPaneView pane, NSEvent theEvent) {
        CGPoint windowed = theEvent.Type switch {
            NSEventType.KeyDown or NSEventType.KeyUp or NSEventType.FlagsChanged => pane.ConvertPointToView(new CGPoint(pane.Bounds.X + pane.Bounds.Width / 2, pane.Bounds.Y + pane.Bounds.Height / 2), aView: null),
            _ => theEvent.LocationInWindow,
        };
        return (_floated.Exists(held => pane.IsDescendantOf(held.Value.View)), _overlays.Find(held => pane.IsDescendantOf(held.View))) switch {
            (true, _) => None,
            (false, { IsSome: true } covered) => covered.Bind(held => toSeq(held.Views.Values).Find(view => view.Bounds.Contains(view.ConvertPointFromView(windowed, aView: null)))).Map(static NSResponder (view) => view),
            (false, _) => Optional(_docked.Superview).Map(static NSResponder (view) => view),
        };
    }

    private Unit Released(KeyModifiers modifiers) {
        Option<KeyName> held = _chorded;
        _chorded = None;
        return held.Iter(key => Keyboard.Iter(pane => ignore(Sent(new HostSignal.Received(pane, new InputEvent.Released(key) { Modifiers = modifiers })))));
    }

    // --- [CHANGES]

    public IO<Unit> Apply(Seq<PaneChange> changes)
        => IO.lift(() => {
            CATransaction.Begin();
            CATransaction.DisableActions = true;
        }).Bind(_ => changes.Traverse(Applied).As().Bind(_ => IO.lift(Presented)).Ensuring(IO.lift(CATransaction.Commit)));

    private IO<Unit> Applied(PaneChange change)
        => change switch {
            PaneChange.Opened opened => IO.lift(() => Opened(opened)),
            PaneChange.Moved moved => IO.lift(() => _panes.Find(moved.Pane).ToFin(Fault.Of(UIReason.Missing, moved.Pane)))
                .Bind(held => IO.lift(() => ignore(_panes = _panes.SetItem(moved.Pane, held with { Region = moved.Region })))
                    .Bind(_ => when(held.Region != moved.Region, IO.lift(Stacked)).As())
                    .Bind(_ => IO.lift(() => {
                        held.View.Moved(moved.Frame, moved.Clip, moved.Opacity);
                        return Laid(moved.Pane, held.View);
                    }))),
            PaneChange.Painted painted => Changed(painted.Pane, pane => {
                pane.Painted(painted.Painting);
                return Laid(painted.Pane, pane);
            }),
            PaneChange.Backed backed => Changed(backed.Pane, pane => {
                pane.Backed(backed.Shapes);
                Stacked();
                return Laid(backed.Pane, pane);
            }),
            PaneChange.Touchable touchable => Changed(touchable.Pane, pane => pane.Touched(touchable.Shapes)),
            PaneChange.Spoken spoken => Changed(spoken.Pane, pane => pane.Spoke(spoken.Tree, spoken.Notices)),
            PaneChange.Placed placed => IO.lift(() => _panes.Find(placed.Pane).ToFin(Fault.Of(UIReason.Missing, placed.Pane))).Bind(held => held.View.Placed(placed)),
            PaneChange.Pointing pointing => IO.lift(() => {
                _cursor = pointing.Cursor;
                Pointer.Set();
            }),
            PaneChange.Entering entering => IO.lift(() => {
                Option<Key> prior = _entering;
                _entering = entering.Session.Map(static session => session.Pane);
                prior.Filter(key => _entering != Some(key)).Bind(key => _panes.Find(key)).Iter(static held => ignore(held.View.Entered(None)));
                entering.Session.Iter(session => _panes.Find(session.Pane).Iter(held => ignore(held.View.Entered(session))));
                return Responding();
            }),
            PaneChange.Lifted lifted => Changed(lifted.Pane, pane => pane.Lifted(lifted, Transfer, lifted.Preview.Bind(preview => Pictured(preview)))),
            PaneChange.Focused focused => IO.lift(() => {
                _focused = focused.Pane;
                _panes.Iter((key, held) => held.View.Focused = focused.Pane == Some(key));
                return Responding();
            }),
            PaneChange.Closed closed => IO.lift(() => _panes.Find(closed.Pane).ToFin(Fault.Of(UIReason.Missing, closed.Pane)).Map(held => {
                _panes = _panes.Remove(closed.Pane);
                (_focused, _entering, _scrolling) = (_focused.Filter(key => key != closed.Pane), _entering.Filter(key => key != closed.Pane), _scrolling.Filter(pane => !ReferenceEquals(pane, held.View)));
                Stacked();
                _floated.Find(closed.Pane).Iter(static floated => {
                    Optional(floated.Panel.ParentWindow).Iter(parent => parent.RemoveChildWindow(floated.Panel));
                    floated.Panel.Close();
                    floated.View.Dispose();
                    floated.Panel.Dispose();
                });
                _floated = _floated.Remove(closed.Pane);
                return held.View;
            })).Bind(static pane => pane.Released.Bind(_ => IO.lift(() => Freed(pane)))),
            PaneChange.Copied copied => IO.lift(() => Transfer.Written(NSPasteboard.GeneralPasteboard, copied.Transfer)),
            PaneChange.Pasting pasting => IO.lift(() => _docked.BeginInvokeOnMainThread(() =>
                Transfer.Read(NSPasteboard.GeneralPasteboard).Iter(transfer => ignore(Sent(new HostSignal.Received(pasting.Pane, new InputEvent.Pasted(transfer))))))),
            PaneChange.Browsing browsing => Changed(browsing.Pane, pane => Browsed(pane, browsing)),
        };

    private IO<Unit> Changed(Key key, Func<AppKitPaneView, Unit> change) => IO.lift(() => _panes.Find(key).ToFin(Fault.Of(UIReason.Missing, key)).Map(held => change(held.View)));

    private Fin<Unit> Opened(PaneChange.Opened opened)
        => opened.Plane.Switch(
            (Host: this, Opened: opened),
            docked: static state => state.Host.Kept(state.Opened),
            above: static state => state.Host.Kept(state.Opened),
            window: static state => Optional(state.Host.Staging.Window).ToFin(Fault.Of(UIReason.Refused, state.Opened.Pane)).Bind(parent => {
                NSPanel panel = new(CGRect.Empty, NSWindowStyle.NonactivatingPanel, NSBackingStore.Buffered, deferCreation: true) {
                    IsOpaque = false, BackgroundColor = NSColor.Clear, HasShadow = false,
                };
                panel.ReleaseWhenClosed(value: false);
                AppKitHostView seat = new(state.Host);
                panel.ContentView = seat;
                parent.AddChildWindow(panel, NSWindowOrderingMode.Above);
                state.Host._floated = state.Host._floated.AddOrUpdate(state.Opened.Pane, (panel, seat));
                return state.Host.Kept(state.Opened);
            }),
            framed: static Fin<Unit> (state) => Fault.Of(UIReason.Refused, state.Opened.Plane));

    private Fin<Unit> Kept(PaneChange.Opened opened) {
        AppKitPaneView pane = new(this, opened.Pane);
        pane.RegisterForDraggedTypes(Transfer.Kinds);
        _panes = _panes.AddOrUpdate(opened.Pane, (pane, opened.Plane, toSeq(_panes.Values).Map(static held => held.Order + 1).Max(0), Option<Key>.None));
        return Stacked();
    }

    private Unit Responding()
        => (_entering || _focused).Bind(_panes.Find).Match(
            Some: held => Optional(held.View.Window).Iter(window => {
                _rested = _rested || Optional(window.FirstResponder).Filter(static responder => responder is not AppKitPaneView);
                ignore(window.MakeFirstResponder(held.View));
            }),
            None: () => {
                Option<NSResponder> rested = _rested;
                _rested = None;
                return Seats.Choose(static seat => Optional(seat.Window)).Filter(static window => window.FirstResponder is AppKitPaneView)
                    .Iter(window => ignore(window.MakeFirstResponder(rested.Filter(responder => responder is not NSView view || ReferenceEquals(view.Window, window)).ValueUnsafe())));
            });

    private Unit Browsed(AppKitPaneView pane, PaneChange.Browsing asked) {
        NSSavePanel panel = asked.Rules.Choice.Switch(
            open: static () => new NSOpenPanel { CanChooseFiles = true, CanChooseDirectories = false },
            save: static () => new NSSavePanel(),
            folder: static () => new NSOpenPanel { CanChooseFiles = false, CanChooseDirectories = true });
        panel.AllowedContentTypes = [.. asked.Rules.Kinds.Bind(static kind => kind.Extensions).Choose(static extension => Optional(UTType.CreateFromExtension(extension)))];
        asked.Current.Iter(current => {
            panel.DirectoryUrl = NSUrl.FromFilename(Path.GetDirectoryName(current) ?? current);
            panel.NameFieldStringValue = Path.GetFileName(current);
        });
        return Optional(pane.Window).Match(
            Some: window => panel.BeginSheet(window, result => ignore(Sent(new HostSignal.Received(asked.Pane, new InputEvent.Picked(asked.Field, (long)result switch {
                (long)NSModalResponse.OK => Optional(panel.Url.Path),
                _ => None,
            }))))),
            None: () => ignore(Sent(new HostSignal.Received(asked.Pane, new InputEvent.Picked(asked.Field, None)))));
    }

    // --- [DRAWING]

    private Fin<Unit> Presented()
        => toSeq(_panes.Values).Filter(static held => held.View.Stale).Strict() switch {
            { IsEmpty: true } => unit,
            var stale => from device in GraphiteDevice.Shared
                         let graphite = new PaintDevice.Graphite(device.Recorder)
                         let frames = stale.Choose(held => held.View.Framed(extended => Painting(graphite, extended))).Strict()
                         from drawn in device.Draw(frames.Map(static frame => frame.Target))
                         from buffer in Optional(device.Queue.CommandBuffer()).ToFin(Fault.Of(UIReason.Refused, device.Device.Name))
                         select Shown(buffer, frames),
        };

    private static Unit Shown(IMTLCommandBuffer buffer, Seq<(AppKitPaneView Pane, ICAMetalDrawable Drawable, GraphiteTarget Target)> frames) {
        Seq<(AppKitPaneView Pane, ICAMetalDrawable Drawable, GraphiteTarget Target)> synced = frames.Filter(static frame => frame.Pane.Shifted);
        frames.Filter(static frame => !frame.Pane.Shifted).Iter(frame => buffer.PresentDrawable(frame.Drawable));
        buffer.AddCompletedHandler(_ => frames.Iter(static frame => frame.Drawable.Dispose()));
        buffer.Commit();
        synced.Head.Iter(_ => buffer.WaitUntilScheduled());
        synced.Iter(static frame => frame.Drawable.Present());
        return frames.Iter(static frame => ignore(frame.Pane.Shown()));
    }

    private Option<NSImage> Pictured(Painting preview) {
        float scale = Optional(Staging.Window).Map(static window => (float)window.BackingScaleFactor).IfNone(static () => (float)NSScreen.MainScreen.BackingScaleFactor);
        (_, _, SKColorType color, SKColorSpace space) = AppKitPaneView.Formatted(preview.Extended);
        using SKSurface? surface = SKSurface.Create(new SKImageInfo((int)float.Ceiling(preview.Bounds.Width * scale), (int)float.Ceiling(preview.Bounds.Height * scale), color, SKAlphaType.Premul, space));
        return Optional(surface).Map(held => {
            held.Canvas.Scale(scale);
            held.Canvas.Translate(-preview.Bounds.Left, -preview.Bounds.Top);
            ignore(Painting(new PaintDevice.Raster(), preview.Extended).Draw(held.Canvas, preview, []).RunSafe());
            using SKImage image = held.Snapshot();
            using SKData encoded = image.Encode(SKEncodedImageFormat.Png, 100);
            return new NSImage(NSData.FromArray(encoded.ToArray())) { Size = new CGSize(preview.Bounds.Width, preview.Bounds.Height) };
        });
    }

    private static Unit Freed(AppKitPaneView pane)
        => GraphiteDevice.Shared.ToOption().Bind(static device => Optional(device.Queue.CommandBuffer())).Match(
            Some: buffer => {
                buffer.AddCompletedHandler(_ => pane.BeginInvokeOnMainThread(pane.Dispose));
                buffer.Commit();
                return unit;
            },
            None: () => {
                pane.Dispose();
                return unit;
            });

    // --- [RELEASE]

    public void Dispose()
        => ignore(when(!_disposed, toSeq(_panes.Values).Traverse(static held => held.View.Released).As().Bind(_ => IO.lift(() => {
            _disposed = true;
            _answer = static _ => IO.pure(value: false);
            NSEvent.RemoveMonitor(_monitored);
            _resigned.Dispose();
            _appearing.Dispose();
            _overlays.Iter(static held => {
                held.Watched.Dispose();
                held.View.RemoveFromSuperview();
                held.View.Dispose();
            });
            _panes.Iter(static (_, held) => held.View.Dispose());
            _floated.Iter(static (_, held) => {
                held.Panel.Close();
                held.View.Dispose();
                held.Panel.Dispose();
            });
            (_panes, _floated, _overlays, _origin) = ([], [], [], None);
            _painters.Iter(static (_, painter) => painter.Dispose());
            _painters = [];
            Transfer.Dispose();
            Shaping.Dispose();
            Docked.Dispose();
            _docked.Dispose();
        }))).As().RunSafe());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class AppKitInitializer : IPlatformInitializer, IPaneHostHandler {
    public void Initialize(Platform platform) => platform.Add<IPaneHostHandler>(static () => new AppKitInitializer());

    PaneHost IPaneHostHandler.Made(TimeProvider clock, Func<Key, Accessible, IO<Control>> native)
        => new PaneHost.AppKit(new AppKitPaneHost(clock) { Native = (key, node) => native(key, node.Map(static held => held.Spoken).IfNone(Accessible.Derived)) });
}
