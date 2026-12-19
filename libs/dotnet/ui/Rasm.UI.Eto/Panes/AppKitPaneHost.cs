using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Eto;
using Eto.Forms;
using Foundation;
using Rasm.Traversals;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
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

    private sealed record PaneEntry(AppKitPaneView View, PanePlane Plane, int Order, Option<Key> Region, long Generation);

    private readonly TimeProvider _clock;
    private readonly AppKitHostView _docked;
    private readonly IDisposable _appearing;
    private readonly EnvIO _observing = EnvIO.New(token: CancellationToken.None);
    private readonly CancellationTokenSource _prefetching = new();
    private readonly NSObject _monitored;
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private Func<Key, SKRect, GraphiteDevice, Option<(SKImage Image, SKRect Frame)>> _underlay = static (_, _, _) => None;
    private bool _hasUnderlay;
    private HashMap<Key, PaneEntry> _panes;
    private HashMap<(PaintDevice Device, bool Extended), Painter> _painters;
    private HashMap<Key, (NSPanel Panel, AppKitHostView View)> _floated;
    private HashMap<Key, NSView> _views;
    private Seq<Overlay> _overlays;
    private Option<NSWindow> _origin;
    private HashMap<NSWindow, Option<NSResponder>> _rested;
    private HashMap<ushort, (Key Pane, KeyName Key)> _chorded;
    private Option<NSEvent> _passed;
    private Option<AppKitPaneView> _scrolling;
    private Option<Key> _focused;
    private Option<Key> _entering;
    private Option<AppKitHostView> _pacing;
    private Option<Stage> _lastStage;
    private CursorShape _cursor = CursorShape.Default;
    private long _nextGeneration;
    private double _lastTickTarget = double.NegativeInfinity;
    private int _transactionDepth;
    private bool _deferredStage;
    private bool _deferredAppearance;
    private bool _deferredSchedule;
    private bool _awaitingStage;
    private bool _disposed;

    public AppKitPaneHost(TimeProvider clock) {
        _clock = clock;
        _docked = new AppKitHostView(this);
        Docked = new NativeControlHost(_docked);
        _appearing = AppKitAppearance.Watch(IO.lift(Appeared), Some<Action<Error>>(ReportFailure)).Run();
        NSNotificationCenter center = NSNotificationCenter.DefaultCenter;
        ignore(AppKitAppearance.Observing(center, NSWindow.DidUpdateNotification, notification =>
            Optional(notification.Object as NSWindow).Filter(window => !_disposed && _views.Exists((key, view) =>
                window.Equals(view.Window) && !_overlays.Exists(held => held.Window.Equals(window) && held.Views.ContainsKey(key))))
                .Iter(_ => ignore(Staged()))).Run(_observing));
        ignore(AppKitAppearance.Observing(center, NSApplication.DidResignActiveNotification, _ => {
            if (_disposed) return;
            _passed = None;
            ignore(Released(KeyModifiers.None));
            Option<AppKitPaneView> scrolling = _scrolling;
            _scrolling = None;
            scrolling.Iter(static pane => pane.CancelScroll());
            _panes.Iter(static (_, pane) => pane.View.CancelInput());
            ignore(Staged());
        }).Run(_observing));
        ignore(AppKitAppearance.Observing(center, NSApplication.DidBecomeActiveNotification, _ => {
            if (!_disposed) ignore(Staged());
        }).Run(_observing));
        _monitored = NSEvent.AddLocalMonitorForEventsMatchingMask(NSEventMask.KeyDown | NSEventMask.KeyUp | NSEventMask.FlagsChanged, monitored => {
            if (_disposed) return monitored;
            _passed = None;
            return monitored.Type switch {
                NSEventType.KeyDown when monitored.Window?.FirstResponder is { } responder && OwnsPlacedResponder(responder) => monitored,
                NSEventType.KeyDown when _entering.IsSome && monitored.Window?.FirstResponder is AppKitPaneView => monitored,
                NSEventType.KeyDown when Chorded(monitored) => null!,
                NSEventType.KeyDown => ignore(_passed = monitored).Return(monitored),
                NSEventType.KeyUp when Released(AppKitPaneView.Modifiers(monitored.ModifierFlags), monitored.KeyCode) => null!,
                NSEventType.KeyUp => monitored,
                NSEventType.FlagsChanged => ignore(Released(AppKitPaneView.Modifiers(monitored.ModifierFlags))).Return(monitored),
                _ => monitored,
            };
        });
    }

    public Func<KeyGuardContext, bool> InterceptsKey { get; init; } = KeyGuardContext.Allowed;

    public Func<Key, Option<AccessibilityNode>, IO<Control>> Native { get; init; } = static (_, _) => IO.pure<Control>(new Panel());

    public Option<Action<Error>> Faulted { get; init; }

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

    private bool OwnsPlacedResponder(NSResponder responder) => toSeq(_panes.Values).Exists(held => held.View.OwnsPlacedResponder(responder));

    private void ReportFailure(Error error) => Faulted.Iter(log => log(error));

    private bool IsOwnedWindow(NSWindow window)
        => Seats.Exists(seat => window.Equals(seat.Window));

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

    public IO<Stage> Stage => IO.lift(() => PaneHost.OnMain(Measured));

    public IO<HostAppearance> Appearance => IO.lift(() => PaneHost.OnMain(() => Staging)).Bind(seat => AppKitAppearance.Read(seat, Shaping));

    public IO<Unit> Cover(Option<NSWindow> origin, HashMap<Key, NSView> views)
        => IO.lift(() => PaneHost.OnMain(() => {
            if (_disposed) return unit;
            (_origin, _views) = (origin, views);
            return InTransaction(Regrouped);
        }));

    public IO<Unit> Backdrops(Func<Key, SKRect, GraphiteDevice, Option<(SKImage Image, SKRect Frame)>> underlay)
        => IO.lift(() => PaneHost.OnMain(() => {
            if (_disposed) return unit;
            _underlay = underlay;
            _hasUnderlay = true;
            _panes.Iter(static (_, pane) => pane.View.RedrawBackdrop());
            return SyncPacing();
        }));

    internal void Resized(AppKitHostView seat) {
        if (ReferenceEquals(seat, _docked)) ignore(Staged());
    }

    internal Unit DisplayChanged(AppKitHostView seat) {
        if (_disposed) return unit;
        if (_transactionDepth > 0) {
            _deferredAppearance = true;
            return unit;
        }

        return InTransaction(() => {
            _panes.Iter((key, entry) => {
                if (ReferenceEquals(Seated(key, entry.Plane, entry.Region), seat)) {
                    _ = entry.View.DisplayChanged(entry.Plane == PanePlane.Window, _hasUnderlay);
                    _ = Laid(key, entry.View);
                }
            });
            _ = Stacked();
            return SyncPacing();
        });
    }

    internal Unit Staged() {
        if (_disposed) return unit;
        if (_transactionDepth > 0) {
            _deferredStage = true;
            return unit;
        }

        if (_awaitingStage) return unit;
        _awaitingStage = true;
        return PaneHost.PostMain(() => {
            _awaitingStage = false;
            if (_disposed) return;
            ignore(_views.Exists((key, view) => Optional(view.Window) != _overlays.Find(held => held.Views.ContainsKey(key)).Map(static held => held.Window))
                ? InTransaction(Regrouped)
                : InTransaction(Placed));
        });
    }

    private Unit InTransaction(Func<Unit> mutate) {
        _transactionDepth++;
        CATransaction.Begin();
        CATransaction.DisableActions = true;
        try {
            return mutate();
        } finally {
            CATransaction.Commit();
            _transactionDepth--;
            if (_transactionDepth is 0) DrainDeferred();
        }
    }

    private void DrainDeferred() {
        if (_disposed) return;
        bool appearance = _deferredAppearance;
        bool stage = _deferredStage;
        bool schedule = _deferredSchedule;
        (_deferredAppearance, _deferredStage, _deferredSchedule) = (false, false, false);
        if (appearance) ignore(Appeared());
        if (stage) ignore(Staged());
        if (schedule || appearance || stage) ignore(SyncPacing());
    }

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
        _ = Stacked();
        prior.Filter(held => !_overlays.Exists(next => ReferenceEquals(next.View, held.View))).Iter(static gone => {
            gone.View.RemoveFromSuperview();
            gone.View.Dispose();
        });
        return Placed();
    }

    private Overlay Watched(Overlay overlay) {
        NSNotificationCenter center = NSNotificationCenter.DefaultCenter;
        ignore(toSeq(overlay.Views.Values).Traverse(view => IO.lift(() => {
            view.PostsFrameChangedNotifications = true;
            view.PostsBoundsChangedNotifications = true;
        })
                .Bind(_ => Seq(NSView.FrameChangedNotification, NSView.BoundsChangedNotification)
                    .Traverse(name => AppKitAppearance.Observing(center, name, _ => Staged(), view)).As())).As()
            .Bind(_ => Seq(NSWindow.DidMoveNotification, NSWindow.DidResizeNotification)
                .Traverse(name => AppKitAppearance.Observing(center, name, _ => Staged(), overlay.Window)).As())
            .Run(overlay.Watched));
        return overlay;
    }

    private Unit Placed() {
        _overlays.Iter(static held => Optional(held.View.Superview).Iter(content => held.View.Frame = held.Views.Values
            .Where(static view => Optional(view.Window).IsSome)
            .Select(view => content.ConvertRectFromView(view.Bounds, view))
            .Aggregate(CGRect.Empty, static (union, frame) => union.IsEmpty ? frame : CGRect.Union(union, frame))));
        _panes.Iter((key, held) => ignore(Laid(key, held.View)));
        ignore(Responding(reclaim: false));
        Stage next = Measured();
        if (_lastStage != Some(next)) {
            _lastStage = Some(next);
            ignore(Sent(new HostSignal.Staged(next)));
        }

        return SyncPacing();
    }

    internal Unit Appeared() {
        if (_disposed) return unit;
        if (_transactionDepth > 0) {
            _deferredAppearance = true;
            return unit;
        }

        _ = InTransaction(() => {
            _panes.Iter((key, entry) => {
                _ = entry.View.DisplayChanged(entry.Plane == PanePlane.Window, _hasUnderlay);
                _ = Laid(key, entry.View);
            });
            return Stacked();
        });
        Unit result = PaneHost.Observed(AppKitAppearance.Read(Staging, Shaping).Bind(read => IO.lift(() => ignore(Sent(new HostSignal.Appeared(read))))).RunSafe(),
            nameof(Appeared), Some<Action<Error>>(ReportFailure));
        _ = SyncPacing();
        return result;
    }

    private float Scale => (float)(Optional(Staging.Window).Map(static window => window.BackingScaleFactor) || Optional(NSScreen.MainScreen).Map(static screen => screen.BackingScaleFactor)).IfNone(1);

    private Stage Measured() {
        AppKitHostView staging = Staging;
        CGRect bounds = staging.Bounds;
        SKRect area = Flat(bounds);
        return new Stage(
            SKRect.Create(area.Size),
            Scale) {
            Panel = (_docked.Window, _docked.IsHiddenOrHasHiddenAncestor, _docked.Bounds.IsEmpty) switch {
                (null, _, _) or (_, true, _) or (_, _, true) => None,
                (_, false, false) when ReferenceEquals(_docked, staging) => Some((UnitPoint.Center, area)),
                (var window, false, false) => Across(_docked, _docked.Bounds, staging).Bind(placed => {
                    SKRect frame = Flat(placed);
                    return PaneHost.Edged(area, frame) || Some((Edge: UnitPoint.Center, Frame: frame)).Filter(_ => !Equals(window, staging.Window));
                }),
            },
            Regions = _overlays.Bind(held => toSeq(held.Views.AsIterable())
                .Choose(view => Across(view.Value, view.Value.Bounds, staging).Map(frame => new StageRegion(view.Key, Flat(frame)) {
                    Window = Some(held.View).Filter(cover => !ReferenceEquals(cover, staging)).Bind(cover => Across(cover, cover.Bounds, staging)).Map(Flat),
                }))).Strict(),
            Window = Docked.Parent is Window,
            Activity = Seats.Map(static seat => seat.Activity).Fold(Activity.Hidden, static (activity, next) =>
                next == Activity.Active || activity == Activity.Hidden ? next : activity),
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
            .Map(window => window.ConvertRectToScreen(staging.ConvertRectToView(rect, aView: null)))
            .Filter(screen => screen != held.Panel.Frame)
            .Iter(screen => held.Panel.SetFrame(screen, display: true)));
        return (from seat in Optional(pane.Root.Superview)
                from window in Optional(seat.Window)
                from frame in Across(staging, rect, seat)
                select pane.Laid(seat, frame, (float)window.BackingScaleFactor)).IfNone(unit);
    }

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => PaneHost.OnMain(() => ignore(_answer = answer)));

    public IO<Unit> Run(bool frames)
        => IO.lift(() => PaneHost.OnMain(() => {
            if (_disposed || Running == frames) return unit;
            Running = frames;
            return SyncPacing();
        }));

    internal bool Sent(HostSignal signal) {
        if (_disposed) return false;
        return PaneHost.Observed(_answer(signal).RunSafe(), nameof(Sent), Some<Action<Error>>(ReportFailure)).IfFail(alternative: false);
    }

    internal Unit SyncPacing() {
        if (_disposed) {
            _pacing.Iter(static seat => seat.Scheduled(running: false));
            _pacing = None;
            return unit;
        }

        if (_transactionDepth > 0) {
            _deferredSchedule = true;
            return unit;
        }

        _panes.Iter((_, entry) => ignore(entry.View.SyncClock(Running)));
        Seq<PaneEntry> entries = toSeq(_panes.Values).Strict();
        bool anyMetalClock = entries.Exists(static entry => entry.View.HasMetalLink);
        bool needsFallbackClock = (Running && !anyMetalClock)
            || entries.Exists(static entry => entry.View.Stale && !entry.View.HasMetalLink);
        Option<AppKitHostView> next = needsFallbackClock
            ? Some(Staging).Filter(static seat => seat.CanTick) || Seats.Find(static seat => seat.CanTick)
            : None;
        _pacing.Filter(seat => next != Some(seat)).Iter(static seat => seat.Scheduled(running: false));
        _pacing = next;
        return next.Iter(static seat => seat.Scheduled(running: true));
    }

    private void TickOnceForTarget(double target) {
        if (!Running || _disposed || target <= _lastTickTarget) return;
        _lastTickTarget = target;
        ignore(Sent(new HostSignal.Ticked(NodaTime.Duration.FromTimeSpan(_clock.GetElapsedTime(0L))
            + NodaTime.Duration.FromSeconds(target - CAAnimation.CurrentMediaTime()))));
    }

    internal void MetalLinkTick(AppKitPaneView pane, CAMetalDisplayLinkUpdate update) {
        if (_disposed) {
            update.Drawable.Dispose();
            return;
        }

        TickOnceForTarget(update.TargetTimestamp);
        Option<PaneEntry> matched = toSeq(_panes.Values).Find(entry => ReferenceEquals(entry.View, pane));
        if (_disposed || !matched.Exists(static entry => entry.View.Stale && !entry.View.RasterFallback)) {
            update.Drawable.Dispose();
            ignore(SyncPacing());
            return;
        }

        PaneEntry entry = matched.ValueUnsafe()!;
        PresentSingle(entry, Some(update.Drawable));
        ignore(SyncPacing());
    }

    internal Unit Ticked(AppKitHostView seat, double target) {
        if (_disposed || _pacing != Some(seat)) return unit;
        TickOnceForTarget(target);
        Seq<PaneEntry> fallbackPanes = toSeq(_panes.Values).Filter(static entry => entry.View.Stale && !entry.View.HasMetalLink).Strict();
        if (!fallbackPanes.IsEmpty) PresentBatch(fallbackPanes);
        return SyncPacing();
    }

    internal bool Chorded(NSEvent theEvent, Option<AppKitHostView> seat = default) {
        if (_disposed) return false;
        Option<NSWindow> window = Optional(theEvent.Window) || seat.Bind(static view => Optional(view.Window))
            .Filter(held => held.WindowNumber == theEvent.WindowNumber);
        if (window.Bind(static held => Optional(held.FirstResponder)).Exists(OwnsPlacedResponder)) return false;
        Option<Key> keyboard = window.Bind(windowed => (_entering || _focused).Filter(key => _panes.Find(key).Exists(pane => windowed.Equals(pane.View.Window)))
            || toSeq(_panes.AsIterable().Where(pane => windowed.Equals(pane.Value.View.Window) && pane.Value.View.CanDisplay))
                .OrderByDescending(static pane => pane.Value.Order).Head.Map(static pane => pane.Key)
            || Optional(_panes.AsIterable().Where(pane => windowed.Equals(pane.Value.View.Window))
                .MaxBy(static pane => pane.Value.Order).Key));
        Option<(Key Pane, KeyName Key)> taken =
            from pane in keyboard
            from found in _panes.Find(pane)
            let owner = Seated(pane, found.Plane, found.Region)
            where seat.ForAll(view => ReferenceEquals(view, owner)) && _passed.ForAll(prior => prior.Handle != theEvent.Handle)
            let owned = window.Exists(held => held.Equals(owner.Window) && IsOwnedWindow(held))
            where owned && InterceptsKey(new KeyGuardContext(theEvent, window.Bind(static held => Optional(held.FirstResponder)), owned))
            from keyed in AppKitPaneView.Keyed(theEvent)
            where Sent(new HostSignal.Received(pane, new InputEvent.Pressed(keyed.Key) { Modifiers = keyed.Modifiers, Repeated = theEvent.IsARepeat }))
            select (pane, keyed.Key);
        taken.Iter(held => _chorded = _chorded.AddOrUpdate(theEvent.KeyCode, held));
        return taken.IsSome;
    }

    internal void Unfocused(Key key, AppKitPaneView view) {
        Option<long> generation = _panes.Find(key).Filter(held => ReferenceEquals(held.View, view)).Map(static held => held.Generation);
        generation.Iter(token => ignore(PaneHost.PostMain(() => {
            if (_disposed || (_entering || _focused) != Some(key)) return;
            _panes.Find(key).Filter(held => held.Generation == token && ReferenceEquals(held.View, view))
                .Filter(_ => !Equals(view.Window?.FirstResponder, view))
                .Iter(_ => ignore(Sent(new HostSignal.Received(key, new InputEvent.Unfocused()))));
        })));
    }

    internal bool Released(KeyModifiers modifiers, Option<ushort> code = default) {
        HashMap<ushort, (Key Pane, KeyName Key)> released = _chorded.Filter((key, _) => code.ForAll(held => held == key));
        _chorded = _chorded.RemoveRange(released.Keys);
        toSeq(released.Values).Iter(held => {
            Option<Key> recipient = Some(held.Pane).Filter(_panes.ContainsKey) || _entering || _focused || toSeq(_panes.Keys).Head;
            recipient.Iter(key => ignore(Sent(new HostSignal.Received(key, new InputEvent.Released(held.Key) { Modifiers = modifiers }))));
        });
        return !released.IsEmpty;
    }

    internal NSView? Scrolled(NSEvent current, Func<NSView?> tested)
        => (current.Phase, current.MomentumPhase) switch {
            (NSEventPhase.Began or NSEventPhase.MayBegin, _) => ignore(_scrolling = None).Return(tested()),
            (NSEventPhase.None, NSEventPhase.None) => tested(),
            (_, NSEventPhase.None) => _scrolling.ValueUnsafe() ?? tested(),
            _ => _scrolling.ValueUnsafe(),
        };

    internal EditPhase Scrolling(AppKitPaneView pane, NSEvent current)
        => (current.Phase, current.MomentumPhase) switch {
            (_, NSEventPhase.Cancelled) or (NSEventPhase.Cancelled, _) => EditPhase.Cancel,
            (_, NSEventPhase.Ended) or (NSEventPhase.Ended, _) => EditPhase.Commit,
            (_, not NSEventPhase.None) => EditPhase.Step,
            (NSEventPhase.MayBegin or NSEventPhase.Began, _) => EditPhase.Begin,
            (NSEventPhase.Changed, _) when _scrolling != Some(pane) => EditPhase.Begin,
            _ => EditPhase.Step,
        };

    internal bool Latched(AppKitPaneView pane, NSEvent current, bool taken) {
        bool owned = _scrolling == Some(pane);
        _scrolling = (current.Phase, current.MomentumPhase) switch {
            (NSEventPhase.Cancelled, _) or (_, NSEventPhase.Cancelled or NSEventPhase.Ended) => None,
            (NSEventPhase.Began or NSEventPhase.Changed, NSEventPhase.None) when taken => Some(pane),
            _ => _scrolling,
        };
        return taken || owned;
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
        => IO.lift(() => PaneHost.OnMain(() => {
            if (_disposed) return FinSucc(unit);
            _transactionDepth++;
            CATransaction.Begin();
            CATransaction.DisableActions = true;
            try {
                return changes.FoldM(unit, (_, change) => Applied(change)).RunSafe();
            } finally {
                CATransaction.Commit();
                _transactionDepth--;
                if (_transactionDepth is 0) {
                    DrainDeferred();
                    ignore(SyncPacing());
                }
            }
        }));

    private Fin<PaneEntry> Found(Key key) => _panes.Find(key).ToFin(Fault.Of(UIReason.Missing, key));

    private IO<Unit> Applied(PaneChange change)
        => change switch {
            PaneChange.Opened opened => IO.lift(() => Opened(opened)),
            PaneChange.Moved moved => IO.lift(() => Found(moved.Pane).Map(held => {
                _panes = _panes.SetItem(moved.Pane, held with { Region = moved.Region });
                ignore(held.Region != moved.Region ? Stacked() : unit);
                held.View.Moved(moved.Frame, moved.Clip, moved.Opacity);
                return Laid(moved.Pane, held.View);
            })),
            PaneChange.Painted painted => IO.lift(() => Found(painted.Pane).Map(held => {
                held.View.Painted(painted.Painting, painted.Damage);
                StartPrefetch(painted.Pane, held.Generation, painted.Painting);
                return Laid(painted.Pane, held.View);
            })),
            PaneChange.Backed backed => IO.lift(() => Found(backed.Pane).Map(held => {
                held.View.Backed(backed.Shapes, held.Plane == PanePlane.Window, _hasUnderlay);
                _ = Stacked();
                return Laid(backed.Pane, held.View);
            })),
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
                _ = held.View.Close();
                ignore(Responding());
                ignore(Stacked());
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
            PaneChange.Pasting pasting => IO.lift(() => Found(pasting.Pane).Map(held =>
                PaneHost.PostMain(() => {
                    if (_disposed) return;
                    _panes.Find(pasting.Pane)
                        .Filter(current => current.Generation == held.Generation && ReferenceEquals(current.View, held.View))
                        .Bind(_ => Transfer.Read(NSPasteboard.GeneralPasteboard))
                        .Iter(transfer => ignore(Sent(new HostSignal.Received(pasting.Pane, new InputEvent.Pasted(transfer)))));
                }))),
            PaneChange.Browsing browsing => IO.lift(() => Found(browsing.Pane).Map(held => Browsed(held.View, held.Generation, browsing))),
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
                state.Host._floated = state.Host._floated.AddOrUpdate(state.Opened.Pane, (panel, seat));
                return state.Host.Kept(state.Opened).Bind(_ => Try.lift(() => {
                    parent.AddChildWindow(panel, NSWindowOrderingMode.Above);
                    return unit;
                }).Run().MapFail(error => {
                    state.Host._panes.Find(state.Opened.Pane).Iter(static held => held.View.Relinquish());
                    state.Host._panes = state.Host._panes.Remove(state.Opened.Pane);
                    state.Host._floated = state.Host._floated.Remove(state.Opened.Pane);
                    panel.Close();
                    seat.Dispose();
                    panel.Dispose();
                    return error;
                }));
            }),
            framed: static Fin<Unit> (state) => Fault.Of(UIReason.Refused, state.Opened.Plane)));

    private Fin<Unit> Kept(PaneChange.Opened opened) {
        AppKitPaneView pane = new(this, opened.Pane);
        pane.RegisterForDraggedTypes(Transfer.Kinds);
        int order = toSeq(_panes.Values).Map(static held => held.Order + 1).Max(0);
        _panes = _panes.Add(opened.Pane, new PaneEntry(pane, opened.Plane, order, None, ++_nextGeneration));
        return Stacked();
    }

    private Unit Responding(bool reclaim = true) {
        Option<(AppKitPaneView View, NSWindow Window)> target = from found in (_entering || _focused).Bind(_panes.Find)
                                                                from window in Optional(found.View.Window)
                                                                select (found.View, window);
        HashMap<NSWindow, Option<NSResponder>> released = _rested.Filter((window, _) => target.ForAll(held => !window.Equals(held.Window)));
        _rested = _rested.RemoveRange(released.Keys);
        released.Iter(static (window, prior) => {
            if (window.FirstResponder is AppKitPaneView)
                ignore(window.MakeFirstResponder(prior.Filter(responder => responder is not NSView view || window.Equals(view.Window)).ValueUnsafe()));
        });
        return target.Iter(held => {
            if (held.Window.FirstResponder is AppKitPaneView current && current.Equals(held.View)) return;
            bool installed = _rested.ContainsKey(held.Window);
            if (!reclaim && installed) return;
            Option<NSResponder> prior = Optional(held.Window.FirstResponder).Filter(static responder => responder is not AppKitPaneView);
            if (held.Window.MakeFirstResponder(held.View) && (!installed || prior.IsSome))
                _rested = _rested.AddOrUpdate(held.Window, prior);
        });
    }

    private Unit Browsed(AppKitPaneView pane, long generation, PaneChange.Browsing asked) {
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
        Unit Picked(Option<string> path)
            => PaneHost.OnMain(() => {
                using (panel) {
                    if (_disposed) return;
                    _panes.Find(asked.Pane)
                        .Filter(held => held.Generation == generation && ReferenceEquals(held.View, pane))
                        .Iter(_ => ignore(Sent(new HostSignal.Received(asked.Pane, new InputEvent.Picked(asked.Field, path)))));
                }
            });

        return Optional(pane.Window).Match(
            Some: window => {
                panel.BeginSheet(window, result => ignore(Picked((long)result switch {
                    (long)NSModalResponse.OK => Optional(panel.Url).Bind(static url => Optional(url.Path)),
                    _ => None,
                })));
                return unit;
            },
            None: () => Picked(None));
    }

    private void StartPrefetch(Key paneKey, long generation, Painting painting) {
        if (_disposed) return;
        Option<Painter> painter = toSeq(_painters.AsIterable())
            .Find(entry => entry.Key.Extended == painting.Extended)
            .Map(static entry => entry.Value);
        painter.Iter(active => {
            float scale = Scale;
            Action invalidate = () => ignore(PaneHost.PostMain(() => {
                if (_disposed) return;
                _panes.Find(paneKey).Filter(held => held.Generation == generation).Iter(held => {
                    _ = held.View.InvalidateBacking(releaseSurfaces: false);
                    _ = SyncPacing();
                });
            }));
            EnvIO scope = EnvIO.New(token: _prefetching.Token);
            Fin<ForkIO<Unit>> forked = active.Prefetch(painting, scale, Some(invalidate))
                .Try().Run().As()
                .Map(result => PaneHost.Observed(result, nameof(Painter.Prefetch), Some<Action<Error>>(ReportFailure)))
                .Ensuring(IO.lift(scope.Dispose))
                .Fork()
                .RunSafe(scope);
            forked.IfFail(error => {
                scope.Dispose();
                _ = PaneHost.Recorded(nameof(Painter.Prefetch), error, Some<Action<Error>>(ReportFailure));
            });
        });
    }

    // --- [DRAWING]

    private void PresentSingle(PaneEntry entry, Option<ICAMetalDrawable> suppliedDrawable) {
        if (entry.View.RasterFallback) {
            suppliedDrawable.Iter(static drawable => drawable.Dispose());
            PresentRaster(entry.View);
            return;
        }

        Fin<Unit> result = GraphiteDevice.Shared.Bind(device => {
            PaintDevice.Graphite graphite = new(device.Recorder);
            return entry.View.PrepareGpuFrame(
                    device,
                    suppliedDrawable,
                    extended => Painting(graphite, extended),
                    frame => entry.Region.Bind(key => _underlay(key, frame, device)))
                .Match(
                    Some: work => device.Present([work], static action => ignore(PaneHost.PostMain(action))),
                    None: static () => FinSucc(unit));
        });
        result.IfFail(error => {
            _ = entry.View.EnterRasterFallback(error, Some<Action<Error>>(ReportFailure));
            PresentRaster(entry.View);
        });
    }

    private void PresentBatch(Seq<PaneEntry> candidates) {
        (Seq<PaneEntry> raster, Seq<PaneEntry> gpu) = candidates.Partition(static entry => entry.View.RasterFallback);
        raster.Iter(entry => PresentRaster(entry.View));
        if (gpu.IsEmpty) return;

        Fin<Unit> result = GraphiteDevice.Shared.Bind(device => {
            PaintDevice.Graphite graphite = new(device.Recorder);
            Seq<GraphiteDevice.FrameWork> frames = gpu.Choose(entry => entry.View.PrepareGpuFrame(
                device,
                None,
                extended => Painting(graphite, extended),
                frame => entry.Region.Bind(key => _underlay(key, frame, device)))).Strict();
            return frames.IsEmpty
                ? FinSucc(unit)
                : device.Present(frames, static action => ignore(PaneHost.PostMain(action)));
        });
        result.IfFail(error => gpu.Iter(entry => {
            _ = entry.View.EnterRasterFallback(error, Some<Action<Error>>(ReportFailure));
            PresentRaster(entry.View);
        }));
    }

    private void PresentRaster(AppKitPaneView pane)
        => ignore(PaneHost.Observed(
            pane.PresentRaster(extended => Painting(new PaintDevice.Raster(), extended)),
            nameof(PresentRaster),
            Some<Action<Error>>(ReportFailure)));

    private Fin<NSImage> Pictured(Painting preview) {
        float scale = float.Max(1f, Scale);
        (_, NSString name, SKColorType color, SKColorSpace? space) = AppKitPaneView.Formatted(preview.Extended);
        SKSizeI pixels = SKRectI.Ceiling(SKRect.Create(float.Max(1f, preview.Bounds.Width * scale), float.Max(1f, preview.Bounds.Height * scale))).Size;
        using ResourceLease snapshotLease = preview.Retain();
        using SKSurface? surface = SKSurface.Create(new SKImageInfo(pixels.Width, pixels.Height, color, SKAlphaType.Premul, space));
        return Optional(surface).ToFin(Fault.Of(UIReason.Refused, pixels)).Bind(held => {
            held.Canvas.Scale(scale);
            held.Canvas.Translate(-preview.Bounds.Left, -preview.Bounds.Top);
            return Painting(new PaintDevice.Raster(), preview.Extended).DrawRetained(held.Canvas, preview, []).RunSafe().Bind(drawLease => {
                using (drawLease) {
                    using SKPixmap? pixmap = held.PeekPixels();
                    using CGColorSpace? colors = CGColorSpace.CreateWithName(name);
                    return (pixmap, colors) switch {
                        ({ } data, { } gamut) => FinSucc(Imaged(data, gamut, preview.Extended,
                            new CGSize(Math.Max(1d, preview.Bounds.Width), Math.Max(1d, preview.Bounds.Height)))),
                        _ => Fault.Of(UIReason.Refused, pixels),
                    };
                }
            });
        });
    }

    private static NSImage Imaged(SKPixmap pixels, CGColorSpace colors, bool extended, CGSize size) {
        using CGImage image = AppKitPaneView.CreateCgImage(pixels, colors, extended);
        return new NSImage(image, size);
    }

    // --- [RELEASE]

    public void Dispose()
        => ignore(PaneHost.OnMain(() => when(!_disposed, toSeq(_panes.Values).Traverse(static held => held.View.Released).As().Map(static _ => unit).Ensuring(IO.lift(() => {
            _disposed = true;
            _answer = static _ => IO.pure(value: false);
            _prefetching.Cancel();
            _prefetching.Dispose();
            ignore(SyncPacing());
            (_focused, _entering, _scrolling, _lastStage) = (None, None, None, None);
            ignore(Responding());
            NSEvent.RemoveMonitor(_monitored);
            _monitored.Dispose();
            _observing.Dispose();
            _appearing.Dispose();
            _overlays.Iter(static held => {
                held.Watched.Dispose();
                held.View.RemoveFromSuperview();
                held.View.Dispose();
            });
            _panes.Iter(static (_, held) => {
                _ = held.View.Close();
                held.View.Relinquish();
            });
            _chorded = [];
            _passed = None;
            _floated.Iter(static (_, held) => {
                Optional(held.Panel.ParentWindow).Iter(parent => parent.RemoveChildWindow(held.Panel));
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
        }))).As().RunSafe()));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class AppKitInitializer : IPlatformInitializer, IPaneHostHandler {
    public void Initialize(Platform platform) => platform.Add<IPaneHostHandler>(static () => new AppKitInitializer());

    PaneHost IPaneHostHandler.Made(TimeProvider clock, Func<Key, Option<AccessibilityNode>, IO<Control>> native, Option<Func<KeyGuardContext, bool>> interceptsKey)
        => new PaneHost.AppKit(new AppKitPaneHost(clock) { Native = native, InterceptsKey = interceptsKey.IfNone(KeyGuardContext.Allowed) });
}
