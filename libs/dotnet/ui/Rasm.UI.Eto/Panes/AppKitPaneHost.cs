using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreFoundation;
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

// --- [MODELS] --------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed record KeyGuardContext(NSEvent Event, Option<NSResponder> FirstResponder, bool InOwnedWindow) {
    internal static bool Allowed(KeyGuardContext context) => context.InOwnedWindow && context.FirstResponder.ForAll(static responder => responder is not NSText);
}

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
    private readonly NSObject _updated;
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private Func<Key, SKRect, GraphiteDevice, Option<(SKImage Image, SKRect Frame)>> _underlay = static (_, _, _) => None;
    private HashMap<Key, (AppKitPaneView View, PanePlane Plane, int Order, Option<Key> Region)> _panes;
    private HashMap<(PaintDevice Device, bool Extended), Painter> _painters;
    private HashMap<Key, (NSPanel Panel, AppKitHostView View)> _floated;
    private HashMap<Key, NSView> _views;
    private Seq<Overlay> _overlays;
    private Option<NSWindow> _origin;
    private Option<NSResponder> _rested;
    private HashMap<ushort, (Key Pane, KeyName Key)> _chorded;
    private Option<NSEvent> _passed;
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
        _updated = NSNotificationCenter.DefaultCenter.AddObserver(NSWindow.DidUpdateNotification, notification =>
            Optional(notification.Object as NSWindow).Filter(window => !_disposed && _views.Exists((key, view) =>
                window.Equals(view.Window) && !_overlays.Exists(held => held.Window.Equals(window) && held.Views.ContainsKey(key))))
                .Iter(_ => ignore(Regrouped())));
        _resigned = NSNotificationCenter.DefaultCenter.AddObserver(NSApplication.DidResignActiveNotification, _ => {
            _passed = None;
            ignore(Released(KeyModifiers.None));
        });
        _monitored = NSEvent.AddLocalMonitorForEventsMatchingMask(NSEventMask.KeyDown | NSEventMask.KeyUp | NSEventMask.FlagsChanged, monitored => {
            _passed = None;
            return monitored.Type switch {
                NSEventType.KeyDown when _entering.IsSome && monitored.Window?.FirstResponder is AppKitPaneView => monitored,
                NSEventType.KeyDown when Chorded(monitored) => null!,
                NSEventType.KeyDown => ignore(_passed = monitored).Return(monitored),
                NSEventType.KeyUp => ignore(Released(AppKitPaneView.Modifiers(monitored.ModifierFlags), monitored.KeyCode)).Return(monitored),
                NSEventType.FlagsChanged => ignore(Released(AppKitPaneView.Modifiers(monitored.ModifierFlags))).Return(monitored),
                _ => monitored,
            };
        });
    }

    public Func<KeyGuardContext, bool> InterceptsKey { get; init; } = KeyGuardContext.Allowed;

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

    internal bool Running { get; private set; }

    private Seq<AppKitHostView> Seats => toSeq(_floated.Values).Map(static held => held.View) + _overlays.Map(static held => held.View) + Seq(_docked);

    private Painter Painting(PaintDevice device, bool extended)
        => _painters.Find((device, extended)).IfNone(() => {
            (_, _, SKColorType color, SKColorSpace? space) = AppKitPaneView.Formatted(extended);
            Painter made = new(device, new SKImageInfo(0, 0, color, SKAlphaType.Premul, space), new SKSurfaceProperties(SKPixelGeometry.Unknown));
            HashMap<(PaintDevice Device, bool Extended), Painter> lost = _painters.Filter((key, _) =>
                (key.Device, device) is (PaintDevice.Graphite, PaintDevice.Graphite) && key.Device != device);
            lost.Iter(static (_, painter) => painter.Dispose());
            _painters = _painters.RemoveRange(lost.Keys).Add((device, extended), made);
            return made;
        });

    // --- [STAGE]

    public IO<Stage> Stage => IO.lift(Measured);

    public IO<HostAppearance> Appearance => IO.lift(() => Staging).Bind(seat => AppKitAppearance.Read(seat, Shaping));

    public IO<Unit> Cover(Option<NSWindow> origin, HashMap<Key, NSView> views)
        => IO.lift(() => {
            (_origin, _views) = (origin, views);
            return Regrouped();
        });

    public IO<Unit> Backdrops(Func<Key, SKRect, GraphiteDevice, Option<(SKImage Image, SKRect Frame)>> underlay)
        => IO.lift(() => {
            _underlay = underlay;
            _panes.Iter(static (_, pane) => pane.View.RedrawBackdrop());
            return Presented();
        });

    internal Unit Staged()
        => _views.Exists((key, view) => Optional(view.Window) != _overlays.Find(held => held.Views.ContainsKey(key)).Map(static held => held.Window))
            ? Regrouped()
            : Placed();

    private Unit Regrouped() {
        Seq<Overlay> prior = _overlays;
        _overlays = toSeq(_views.AsIterable().Choose(static view => Optional(view.Value.Window)
            .Map(window => (Window: window, view.Key, View: view.Value))).GroupBy(static held => held.Window))
            .Map(group => {
                HashMap<Key, NSView> members = toHashMap(group.Select(static held => (held.Key, held.View)));
                Option<Overlay> previous = prior.Find(held => held.Window.Equals(group.Key));
                return previous.Filter(held => held.Views.Equals(members)).IfNone(() => Watched(new Overlay(
                    group.Key, previous.Map(static held => held.View).IfNone(() => new AppKitHostView(this)), members, EnvIO.New(token: CancellationToken.None))));
            })
            .Strict();
        prior.Filter(held => !_overlays.Exists(next => ReferenceEquals(next, held))).Iter(static held => held.Watched.Dispose());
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

    private float Scale => (float)(Optional(Staging.Window).Map(static window => window.BackingScaleFactor) || Optional(NSScreen.MainScreen).Map(static screen => screen.BackingScaleFactor)).IfNone(1);

    private Stage Measured() {
        AppKitHostView staging = Staging;
        CGRect bounds = staging.Bounds;
        return new Stage(
            SKRect.Create((float)bounds.Width, (float)bounds.Height),
            Scale) {
            Panel = Origin.Filter(_ => !_docked.IsHiddenOrHasHiddenAncestor)
                .Bind(_ => Across(_docked, _docked.Bounds, staging).Bind(frame => PaneHost.Edged(Flat(bounds), Flat(frame)))),
            Regions = _overlays.Bind(held => toSeq(held.Views.AsIterable())
                .Choose(view => Across(view.Value, view.Value.Bounds, staging).Map(frame => new StageRegion(view.Key, Flat(frame)) {
                    Window = Some(held.View).Filter(cover => !ReferenceEquals(cover, staging)).Bind(cover => Across(cover, cover.Bounds, staging)).Map(Flat),
                }))).Strict(),
            Window = Docked.Parent is Window,
            Activity = staging.Activity,
        };
    }

    private static SKRect Flat(CGRect rect) => SKRect.Create((float)rect.X, (float)rect.Y, (float)rect.Width, (float)rect.Height);

    private static Option<CGRect> Across(NSView origin, CGRect rect, NSView destination)
        => from source in Optional(origin.Window)
           from target in Optional(destination.Window)
           select source.Equals(target)
               ? destination.ConvertRectFromView(rect, origin)
               : destination.ConvertRectFromView(target.ConvertRectFromScreen(source.ConvertRectToScreen(origin.ConvertRectToView(rect, aView: null))), aView: null);

    private AppKitHostView Housed(Option<Key> region) => region.Bind(key => _overlays.Find(held => held.Views.ContainsKey(key))).Map(static held => held.View).IfNone(() => Staging);

    private AppKitHostView Seated(Key key, PanePlane plane, Option<Key> region)
        => plane.Switch(
            (Host: this, Key: key, Region: region),
            docked: static state => state.Host._docked,
            above: static state => state.Host.Housed(state.Region),
            window: static state => state.Host._floated.Find(state.Key).Map(static held => held.View).IfNone(state.Host._docked),
            framed: static state => state.Host._docked);

    private Unit Stacked() {
        ILookup<AppKitHostView, AppKitPaneView> panes = _panes.AsIterable().OrderBy(static held => held.Value.Order)
            .ToLookup(held => Seated(held.Key, held.Value.Plane, held.Value.Region), static held => held.Value.View);
        return Seats.Iter(seat => {
            Seq<AppKitPaneView> seated = toSeq(panes[seat]);
            Seq<NSView> roots = seated.Map(static pane => pane.Root).Strict();
            _ = when(!seat.Content.Subviews.SequenceEqual(roots), IO.lift(() => ignore(seat.Content.Subviews = [.. roots]))).As().Run();
            seat.Spaced(seated.Map(static pane => pane.Spacing).Max(0f));
        });
    }

    private Unit Laid(Key key, AppKitPaneView pane) {
        AppKitHostView staging = Staging;
        SKRect area = pane.Area;
        CGRect rect = new(area.Left, area.Top, area.Width, area.Height);
        _floated.Find(key).Iter(held => Optional(staging.Window)
            .Iter(window => held.Panel.SetFrame(window.ConvertRectToScreen(staging.ConvertRectToView(rect, aView: null)), display: true)));
        return (from seat in Optional(pane.Root.Superview)
                from window in Optional(seat.Window)
                from frame in Across(staging, rect, seat)
                select pane.Laid(frame, (float)window.BackingScaleFactor)).IfNone(unit);
    }

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => ignore(_answer = answer));

    public IO<Unit> Run(bool frames)
        => IO.lift(() => {
            Running = frames;
            return Seats.Iter(static seat => seat.Scheduled());
        });

    internal bool Sent(HostSignal signal) => _answer(signal).RunSafe().IfFail(alternative: false);

    internal Unit Ticked(double target) {
        bool fresh = target > _ticked;
        _ticked = double.Max(_ticked, target);
        return fresh switch {
            true => ignore(Sent(new HostSignal.Ticked(NodaTime.Duration.FromTimeSpan(_clock.GetElapsedTime(0L))
                + NodaTime.Duration.FromSeconds(target - CAAnimation.CurrentMediaTime())))),
            false => unit,
        };
    }

    internal bool Chorded(NSEvent theEvent, Option<AppKitHostView> seat = default) {
        Option<NSWindow> window = Optional(theEvent.Window) || seat.Bind(static view => Optional(view.Window))
            .Filter(held => held.WindowNumber == theEvent.WindowNumber);
        Option<Key> keyboard = _entering || _focused || window.Bind(owner => Optional(_panes.Keys
            .Where(key => owner.Equals(_panes[key].View.Window)).MaxBy(key => _panes[key].Order)));
        Option<(Key Pane, KeyName Key)> taken =
            from pane in keyboard
            from found in _panes.Find(pane)
            let owner = Seated(pane, found.Plane, found.Region)
            where seat.ForAll(view => ReferenceEquals(view, owner)) && _passed.ForAll(prior => !ReferenceEquals(prior, theEvent))
            let owned = window.Exists(held => held.Equals(owner.Window))
            where InterceptsKey(new KeyGuardContext(theEvent, window.Bind(static held => Optional(held.FirstResponder)), owned)) && owned
            from keyed in AppKitPaneView.Keyed(theEvent)
            where Sent(new HostSignal.Received(pane, new InputEvent.Pressed(keyed.Key) { Modifiers = keyed.Modifiers, Repeated = theEvent.IsARepeat }))
            select (pane, keyed.Key);
        taken.Iter(held => _chorded = _chorded.AddOrUpdate(theEvent.KeyCode, held));
        return taken.IsSome;
    }

    internal bool Released(KeyModifiers modifiers, Option<ushort> code = default) {
        HashMap<ushort, (Key Pane, KeyName Key)> released = _chorded.Filter((key, _) => code.ForAll(held => held == key));
        _chorded = _chorded.RemoveRange(released.Keys);
        return toSeq(released.Values).Map(held => {
            Option<Key> recipient = Some(held.Pane).Filter(_panes.ContainsKey) || _entering || _focused || toSeq(_panes.Keys).Head;
            return recipient.Exists(key => Sent(new HostSignal.Received(key, new InputEvent.Released(held.Key) { Modifiers = modifiers })));
        }).Strict().Exists(identity);
    }

    internal NSView? Scrolled(NSEvent current, Func<NSView?> tested)
        => (current.Phase, current.MomentumPhase) switch {
            (NSEventPhase.Began or NSEventPhase.MayBegin, _) => ignore(_scrolling = None).Return(tested()),
            (NSEventPhase.None, NSEventPhase.None) => tested(),
            _ => _scrolling.ValueUnsafe(),
        };

    internal bool Latched(AppKitPaneView pane, NSEvent current, bool taken) {
        _scrolling = (taken, current.Phase) switch {
            (true, NSEventPhase.Began or NSEventPhase.MayBegin) => pane,
            _ => _scrolling,
        };
        return taken;
    }

    internal Option<NSResponder> Covered(AppKitPaneView pane, NSEvent theEvent) {
        CGPoint windowed = theEvent.Type switch {
            NSEventType.KeyDown or NSEventType.KeyUp or NSEventType.FlagsChanged =>
                pane.ConvertPointToView(new CGPoint(pane.Bounds.X + pane.Bounds.Width / 2, pane.Bounds.Y + pane.Bounds.Height / 2), aView: null),
            _ => theEvent.LocationInWindow,
        };
        return (_floated.Exists(held => pane.IsDescendantOf(held.Value.View)), _overlays.Find(held => pane.IsDescendantOf(held.View))) switch {
            (true, _) => None,
            (false, { IsSome: true } covered) => covered.Bind(held => toSeq(held.Views.Values)
                .Find(view => view.Bounds.Contains(view.ConvertPointFromView(windowed, aView: null)))).Map(static NSResponder (view) => view),
            (false, _) => Optional(_docked.Superview).Map(static NSResponder (view) => view),
        };
    }

    // --- [CHANGES]

    public IO<Unit> Apply(Seq<PaneChange> changes)
        => IO.lift(() => {
            CATransaction.Begin();
            CATransaction.DisableActions = true;
        }).Bind(_ => changes.FoldM(unit, (_, change) => Applied(change)).Bind(_ => IO.lift(Presented)).Ensuring(IO.lift(CATransaction.Commit)));

    private Fin<(AppKitPaneView View, PanePlane Plane, int Order, Option<Key> Region)> Found(Key key) => _panes.Find(key).ToFin(Fault.Of(UIReason.Missing, key));

    private IO<Unit> Applied(PaneChange change)
        => change switch {
            PaneChange.Opened opened => IO.lift(() => Opened(opened)),
            PaneChange.Moved moved => IO.lift(() => Found(moved.Pane).Map(held => {
                _panes = _panes.SetItem(moved.Pane, held with { Region = moved.Region });
                ignore(held.Region != moved.Region ? Stacked() : unit);
                held.View.Moved(moved.Frame, moved.Clip, moved.Opacity);
                return Laid(moved.Pane, held.View);
            })),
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
            PaneChange.Placed placed => IO.lift(() => Found(placed.Pane)).Bind(held => held.View.Placed(placed)),
            PaneChange.Pointing pointing => IO.lift(() => {
                _cursor = pointing.Cursor;
                Pointer.Set();
            }),
            PaneChange.Entering entering => Directed(entering.Session.Map(static session => session.Pane), next => {
                _entering.Filter(key => next != Some(key)).Bind(_panes.Find).Iter(static held => ignore(held.View.Entered(None)));
                _entering = next;
                next.Bind(_panes.Find).Iter(held => ignore(held.View.Entered(entering.Session)));
            }),
            PaneChange.Lifted lifted => IO.lift(() => Found(lifted.Pane).Bind(held =>
                lifted.Preview.Traverse(Pictured).As().Bind(preview => held.View.Lifted(lifted, Transfer, preview)))),
            PaneChange.Focused focused => Directed(focused.Pane, next => {
                _focused = next;
                _panes.Iter((key, held) => held.View.Focused = next == Some(key));
            }),
            PaneChange.Closed closed => IO.lift(() => Found(closed.Pane).Map(held => {
                _panes = _panes.Remove(closed.Pane);
                (_focused, _entering, _scrolling) = (_focused.Filter(key => key != closed.Pane),
                    _entering.Filter(key => key != closed.Pane), _scrolling.Filter(pane => !ReferenceEquals(pane, held.View)));
                Responding();
                Stacked();
                _floated.Find(closed.Pane).Iter(static floated => {
                    Optional(floated.Panel.ParentWindow).Iter(parent => parent.RemoveChildWindow(floated.Panel));
                    floated.Panel.Close();
                    floated.View.Dispose();
                    floated.Panel.Dispose();
                });
                _floated = _floated.Remove(closed.Pane);
                return held.View;
            })).Bind(static pane => pane.Released.Ensuring(IO.lift(pane.Relinquish))),
            PaneChange.Copied copied => IO.lift(() => Transfer.Written(NSPasteboard.GeneralPasteboard, copied.Transfer)),
            PaneChange.Pasting pasting => Changed(pasting.Pane, _ => {
                _docked.BeginInvokeOnMainThread(() => _panes.Find(pasting.Pane).Bind(_ => Transfer.Read(NSPasteboard.GeneralPasteboard))
                    .Iter(transfer => ignore(Sent(new HostSignal.Received(pasting.Pane, new InputEvent.Pasted(transfer))))));
                return unit;
            }),
            PaneChange.Browsing browsing => Changed(browsing.Pane, pane => Browsed(pane, browsing)),
        };

    private IO<Unit> Changed(Key key, Func<AppKitPaneView, Unit> change) => IO.lift(() => Found(key).Map(held => change(held.View)));

    private IO<Unit> Directed(Option<Key> pane, Action<Option<Key>> direct)
        => IO.lift(() => pane.Traverse(Found).As().Map(_ => {
            direct(pane);
            return Responding();
        }));

    private Fin<Unit> Opened(PaneChange.Opened opened)
        => Fault.Unless(!_panes.ContainsKey(opened.Pane), UIReason.Repeated, opened.Pane).Bind(_ => opened.Plane.Switch(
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
            framed: static Fin<Unit> (state) => Fault.Of(UIReason.Refused, state.Opened.Plane)));

    private Fin<Unit> Kept(PaneChange.Opened opened) {
        AppKitPaneView pane = new(this, opened.Pane);
        pane.RegisterForDraggedTypes(Transfer.Kinds);
        _panes = _panes.Add(opened.Pane, (pane, opened.Plane, toSeq(_panes.Values).Map(static held => held.Order + 1).Max(0), Option<Key>.None));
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
                    .Iter(window => ignore(window.MakeFirstResponder(
                        rested.Filter(responder => responder is not NSView view || ReferenceEquals(view.Window, window)).ValueUnsafe())));
            });

    private Unit Browsed(AppKitPaneView pane, PaneChange.Browsing asked) {
        NSSavePanel panel = asked.Rules.Choice.Switch(
            open: static () => new NSOpenPanel { CanChooseFiles = true, CanChooseDirectories = false },
            save: static () => new NSSavePanel(),
            folder: static () => new NSOpenPanel { CanChooseFiles = false, CanChooseDirectories = true });
        Seq<UTType> types = asked.Rules.Kinds.Bind(static kind => kind.Extensions).Choose(static extension => Optional(UTType.CreateFromExtension(extension))).Strict();
        types.Head.Iter(_ => panel.AllowedContentTypes = [.. types]);
        asked.Current.Iter(current => {
            panel.DirectoryUrl = NSUrl.FromFilename(Path.GetDirectoryName(current) ?? current);
            panel.NameFieldStringValue = Path.GetFileName(current);
        });
        void Picked(Option<string> path) {
            using (panel) {
                _panes.Find(asked.Pane).Filter(held => ReferenceEquals(held.View, pane))
                    .Iter(_ => ignore(Sent(new HostSignal.Received(asked.Pane, new InputEvent.Picked(asked.Field, path)))));
            }
        }

        return Optional(pane.Window).Match(
            Some: window => panel.BeginSheet(window, result => Picked((long)result switch {
                (long)NSModalResponse.OK => Optional(panel.Url).Bind(static url => Optional(url.Path)),
                _ => None,
            })),
            None: () => Picked(None));
    }

    // --- [DRAWING]

    private Fin<Unit> Presented() {
        Seq<(AppKitPaneView View, PanePlane Plane, int Order, Option<Key> Region)> stale = toSeq(_panes.Values).Filter(static held => held.View.Stale).Strict();
        return stale.IsEmpty switch {
            true => unit,
            false => GraphiteDevice.Shared.Bind(device => {
                PaintDevice.Graphite graphite = new(device.Recorder);
                Seq<(AppKitPaneView Pane, ICAMetalDrawable Drawable, SKColorType Color, SKColorSpace? Space, Action<SKCanvas> Paint)> frames = stale
                    .Choose(pane => pane.View.Framed(device.Device, extended => Painting(graphite, extended),
                        frame => pane.Region.Bind(key => _underlay(key, frame, device)))).Strict();
                return frames.IsEmpty ? unit : (from drawn in device.Draw(frames.Map(static frame => (frame.Drawable.Texture, frame.Color, frame.Space, frame.Paint)))
                                                from buffer in Optional(device.Queue.CommandBuffer()).ToFin(Fault.Of(UIReason.Refused, nameof(IMTLCommandQueue.CommandBuffer)))
                                                select Shown(device, buffer, frames.Map(static frame => (frame.Pane, frame.Drawable))))
                    .MapFail(error => frames.Iter(static frame => frame.Drawable.Dispose()).Return(error));
            }),
        };
    }

    private static Unit Shown(GraphiteDevice device, IMTLCommandBuffer buffer, Seq<(AppKitPaneView Pane, ICAMetalDrawable Drawable)> frames) {
        using (buffer) {
            (Seq<(AppKitPaneView Pane, ICAMetalDrawable Drawable)> synced, Seq<(AppKitPaneView Pane, ICAMetalDrawable Drawable)> queued)
                = frames.Partition(static frame => frame.Pane.Shifted);
            queued.Iter(frame => buffer.PresentDrawable(frame.Drawable));
            buffer.AddCompletedHandler(_ => {
                DispatchQueue.MainQueue.DispatchAsync(() => {
                    device.CheckAsyncWorkCompletion();
                    frames.Iter(static frame => {
                        frame.Drawable.Dispose();
                        frame.Pane.Relinquish();
                    });
                });
            });
            buffer.Commit();
            synced.Head.Iter(_ => buffer.WaitUntilScheduled());
            synced.Iter(static frame => frame.Drawable.Present());
            return frames.Iter(static frame => frame.Pane.Shown());
        }
    }

    private Fin<NSImage> Pictured(Painting preview) {
        float scale = Scale;
        (_, NSString name, SKColorType color, SKColorSpace? space) = AppKitPaneView.Formatted(preview.Extended);
        SKSizeI pixels = SKRectI.Ceiling(SKRect.Create(preview.Bounds.Width * scale, preview.Bounds.Height * scale)).Size;
        using SKSurface? surface = SKSurface.Create(new SKImageInfo(pixels.Width, pixels.Height, color, SKAlphaType.Premul, space));
        return Optional(surface).ToFin(Fault.Of(UIReason.Refused, pixels)).Bind(held => {
            held.Canvas.Scale(scale);
            held.Canvas.Translate(-preview.Bounds.Left, -preview.Bounds.Top);
            return Painting(new PaintDevice.Raster(), preview.Extended).Draw(held.Canvas, preview, []).RunSafe().Bind(Fin<NSImage> (_) => {
                using SKPixmap? pixmap = held.PeekPixels();
                using CGColorSpace? colors = CGColorSpace.CreateWithName(name);
                return (pixmap, colors) switch {
                    ( { } data, { } gamut) => Imaged(data, gamut, preview.Extended, new CGSize(preview.Bounds.Width, preview.Bounds.Height)),
                    _ => Fault.Of(UIReason.Refused, pixels),
                };
            });
        });
    }

    private static NSImage Imaged(SKPixmap pixels, CGColorSpace colors, bool extended, CGSize size) {
        (int component, int pixel, CGBitmapFlags flags) = extended switch {
            false => (8, 32, CGBitmapFlags.PremultipliedFirst | CGBitmapFlags.ByteOrder32Little),
            true => (16, 64, CGBitmapFlags.PremultipliedLast | CGBitmapFlags.FloatComponents | CGBitmapFlags.ByteOrder16Little),
        };
        using NSData bytes = NSData.FromBytes(pixels.GetPixels(), (nuint)pixels.BytesSize64);
        using CGDataProvider provider = new(bytes);
        using CGImage image = new(pixels.Width, pixels.Height, component, pixel, pixels.RowBytes,
            colors, flags, provider, decode: null, shouldInterpolate: false, CGColorRenderingIntent.Default);
        return new NSImage(image, size);
    }

    // --- [RELEASE]

    public void Dispose()
        => ignore(when(!_disposed, toSeq(_panes.Values).Traverse(static held => held.View.Released).As().Map(static _ => unit).Ensuring(IO.lift(() => {
            _disposed = true;
            _answer = static _ => IO.pure(value: false);
            NSEvent.RemoveMonitor(_monitored);
            _monitored.Dispose();
            _resigned.Dispose();
            _updated.Dispose();
            _appearing.Dispose();
            _overlays.Iter(static held => {
                held.Watched.Dispose();
                held.View.RemoveFromSuperview();
                held.View.Dispose();
            });
            _panes.Iter(static (_, held) => held.View.Relinquish());
            _chorded = [];
            _passed = None;
            _floated.Iter(static (_, held) => {
                held.Panel.Close();
                held.View.Dispose();
                held.Panel.Dispose();
            });
            (_panes, _floated, _views, _overlays, _origin) = ([], [], [], [], None);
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

    PaneHost IPaneHostHandler.Made(TimeProvider clock, Func<Key, Option<AccessibilityNode>, IO<Control>> native, Option<Func<KeyGuardContext, bool>> interceptsKey)
        => new PaneHost.AppKit(new AppKitPaneHost(clock) { Native = native, InterceptsKey = interceptsKey.IfNone(KeyGuardContext.Allowed) });
}
