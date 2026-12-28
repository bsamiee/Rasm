using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Eto;
using Eto.Forms;
using Foundation;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Eto.Input;
using Rasm.Eto.Rendering;
using Rasm.Eto.Styling;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;
using UniformTypeIdentifiers;

[assembly: ExportInitializer(typeof(Rasm.Eto.Panes.AppKitInitializer), PlatformID = "macOS")]

namespace Rasm.Eto.Panes;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed record KeyGuardContext(NSEvent Event, Option<NSResponder> FirstResponder, bool InOwnedWindow) {
    private static readonly HashMap<char, ConsoleKey> s_named = HashMap(
        ('\r', ConsoleKey.Enter), ('\u0003', ConsoleKey.Enter), ('\t', ConsoleKey.Tab), ('\u0019', ConsoleKey.Tab), ('\u001b', ConsoleKey.Escape), (' ', ConsoleKey.Spacebar),
        ('\u007f', ConsoleKey.Backspace), ((char)NSFunctionKey.Delete, ConsoleKey.Delete),
        ((char)NSFunctionKey.Insert, ConsoleKey.Insert), ((char)NSFunctionKey.Home, ConsoleKey.Home),
        ((char)NSFunctionKey.End, ConsoleKey.End), ((char)NSFunctionKey.PageUp, ConsoleKey.PageUp), ((char)NSFunctionKey.PageDown, ConsoleKey.PageDown),
        ((char)NSFunctionKey.LeftArrow, ConsoleKey.LeftArrow), ((char)NSFunctionKey.RightArrow, ConsoleKey.RightArrow), ((char)NSFunctionKey.UpArrow, ConsoleKey.UpArrow),
        ((char)NSFunctionKey.DownArrow, ConsoleKey.DownArrow));

    public static Option<(KeyEquivalent Key, KeyModifiers Modifiers)> Keyed(NSEvent theEvent)
        => (Keypad(theEvent) || ((theEvent.ModifierFlags.HasFlag(NSEventModifierMask.CommandKeyMask)
            ? theEvent.GetCharacters(NSEventModifierFlags.Command | (NSEventModifierFlags)(theEvent.ModifierFlags & NSEventModifierMask.ShiftKeyMask))
            : theEvent.CharactersIgnoringModifiers) switch {
                [var written, ..] => Some((NSFunctionKey)written switch {
                    >= NSFunctionKey.F1 and <= NSFunctionKey.F24 => ConsoleKey.F1 + (written - (char)NSFunctionKey.F1),
                    _ => s_named.Find(written).Match(Some: static KeyEquivalent (named) => named, None: () => written),
                }),
                _ => Option<KeyEquivalent>.None,
            })).Map(key => (key, AppKitPaneView.Modifiers(theEvent.ModifierFlags)));

    internal static Option<KeyEquivalent> Keypad(NSEvent theEvent)
        => theEvent.KeyCode switch {
            0x41 => Some<KeyEquivalent>(ConsoleKey.Decimal),
            0x43 => Some<KeyEquivalent>(ConsoleKey.Multiply),
            0x45 => Some<KeyEquivalent>(ConsoleKey.Add),
            0x4B => Some<KeyEquivalent>(ConsoleKey.Divide),
            0x4E => Some<KeyEquivalent>(ConsoleKey.Subtract),
            _ when theEvent.ModifierFlags.HasFlag(NSEventModifierMask.NumericPadKeyMask)
                && theEvent.CharactersIgnoringModifiers is [>= '0' and <= '9' and var digit, ..] => Some<KeyEquivalent>(ConsoleKey.NumPad0 + (digit - '0')),
            _ => None,
        };

    internal static Option<KeyModifiers> Tabbed(NSEvent theEvent)
        => theEvent.Type is NSEventType.KeyDown
            ? Keyed(theEvent).Filter(static struck => struck.Key is ConsoleKey.Tab).Map(static struck => struck.Modifiers & KeyModifiers.Shift) : None;

    internal static bool Allowed(KeyGuardContext context) => context.InOwnedWindow && context.FirstResponder.ForAll(static responder => responder is not NSText);
}

[SupportedOSPlatform("macos")]
public sealed class AppKitPaneHost : IPaneHost {
    private sealed record Overlay(NSWindow Window, AppKitHostView View, HashMap<Key, NSView> Views, EnvIO Watched);

    private sealed record PaneEntry(AppKitPaneView View, PaneSeat Seat);

    private readonly TimeProvider _clock;
    private readonly AppKitHostView _docked;
    private readonly IDisposable _appearing;
    private readonly EnvIO _observing = EnvIO.New(token: CancellationToken.None);
    private readonly CancellationTokenSource _prefetching = new();
    private readonly NSObject _monitored;
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private Func<Key, SKRect, GraphiteDevice, Option<(SKImage Image, SKRect Frame)>> _underlay = static (_, _, _) => None;
    private bool _hasUnderlay;
    private readonly PaneChanges _changes = new();
    private HashMap<Key, PaneEntry> _panes;
    private HashMap<(PaintDevice Device, bool Extended), Painter> _painters;
    private HashMap<Key, (NSPanel Panel, AppKitHostView View)> _floated;
    private HashMap<Key, NSView> _views;
    private Seq<Overlay> _overlays;
    private Option<NSWindow> _origin;
    private HashMap<NSWindow, Option<NSResponder>> _rested;
    private HashMap<ushort, (PaneTicket Ticket, KeyEquivalent Key)> _chorded;
    private Option<NSEvent> _passed;
    private Option<AppKitPaneView> _scrolling;
    private Option<AppKitHostView> _pacing;
    private Option<Stage> _lastStage;
    private double _lastTickTarget = double.NegativeInfinity;
    private int _transactionDepth;
    private bool _deferredStage;
    private bool _deferredAppearance;
    private bool _deferredSchedule;
    private bool _awaitingStage;
    private bool _disposed;

    public Func<KeyGuardContext, bool> InterceptsKey { get; init; } = KeyGuardContext.Allowed;

    public Func<Key, Option<AccessibilityNode>, IO<Control>> Native { get; init; } = static (_, _) => IO.pure<Control>(new Panel());

    public Option<Action<Error>> Faulted { get; init; }

    public Control Docked { get; }

    public FontCollection Fonts { get; } = new();

    internal AppKitTransfer Transfer { get; } = new();

    internal bool Running { get; private set; }

    public AppKitPaneHost(TimeProvider clock) {
        _clock = clock;
        _docked = new AppKitHostView(this);
        Docked = new NativeControlHost(_docked);
        _appearing = AppKitAppearance.Watch(IO.lift(Appeared), Some(ReportFailure)).Run();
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
                NSEventType.KeyDown when _changes.Ledger.Entering.IsSome && monitored.Window?.FirstResponder is AppKitPaneView => monitored,
                NSEventType.KeyDown when Chorded(monitored) => null!,
                NSEventType.KeyDown => ignore(_passed = monitored).Return(monitored),
                NSEventType.KeyUp when Released(AppKitPaneView.Modifiers(monitored.ModifierFlags), monitored.KeyCode) => null!,
                NSEventType.KeyUp => monitored,
                NSEventType.FlagsChanged => ModifiersChanged(monitored),
                _ => monitored,
            };
        });
    }

    internal NSCursor Pointer => Cursor(_changes.Ledger.Cursor);

    private static NSCursor Cursor(CursorShape shape)
        => shape.Map(
            @default: NSCursor.ArrowCursor, pointer: NSCursor.PointingHandCursor, text: NSCursor.IBeamCursor, crosshair: NSCursor.CrosshairCursor, move: NSCursor.OpenHandCursor,
            grab: NSCursor.OpenHandCursor, grabbing: NSCursor.ClosedHandCursor, columnResize: NSCursor.ColumnResizeCursor, rowResize: NSCursor.RowResizeCursor,
            notAllowed: NSCursor.OperationNotAllowedCursor);

    private Option<Overlay> Origin => _overlays.Find(overlay => _origin.Exists(window => overlay.Window.Equals(window))) || _overlays.Head;

    private AppKitHostView Staging => Origin.Map(static held => held.View).IfNone(_docked);

    private Seq<AppKitHostView> Seats => toSeq(_floated.Values).Map(static held => held.View) + _overlays.Map(static held => held.View) + Seq(_docked);

    private bool OwnsPlacedResponder(NSResponder responder) => toSeq(_panes.Values).Exists(held => held.View.OwnsPlacedResponder(responder));

    internal void ReportFailure(Error error) => Faulted.Iter(log => log(error));

    internal bool Takes(Key key, AppKitPaneView view, SKPoint at, Touches needed)
        => _panes.Find(key).Filter(held => ReferenceEquals(held.View, view)).Bind(held => _changes.Ledger.Find(held.Seat.Ticket))
            .Exists(seat => seat.Accepts(at + seat.Frame.Location, needed));

    internal bool Sent(Key key, AppKitPaneView view, InputEvent input)
        => _panes.Find(key).Exists(held => ReferenceEquals(held.View, view) && _changes.Ledger.Owns(held.Seat.Ticket))
            && Sent(new HostSignal.Received(key, input));

    private bool IsOwnedWindow(NSWindow window)
        => Seats.Exists(seat => window.Equals(seat.Window));

    private Painter Painting(PaintDevice device, bool extended)
        => _painters.Find((device, extended)).IfNone(() => {
            Painter made = new(device, AppKitPixels.Format(extended).Image, new SKSurfaceProperties(SKPixelGeometry.Unknown));
            HashMap<(PaintDevice Device, bool Extended), Painter> lost = _painters.Filter((key, _) =>
                (key.Device, device) is (PaintDevice.Graphite, PaintDevice.Graphite) && key.Device != device);
            lost.Iter(static (_, painter) => painter.Dispose());
            _painters = _painters.RemoveRange(lost.Keys).Add((device, extended), made);
            return made;
        });

    // --- [STAGE]

    public IO<Stage> Stage => IO.lift(() => PaneHost.OnMain(Measured));

    public IO<HostAppearance> Appearance => IO.lift(() => PaneHost.OnMain(() => Staging)).Bind(seat => AppKitAppearance.Read(seat, Fonts));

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

        ignore(Restyled((_, entry) => ReferenceEquals(Seated(entry.Seat), seat)));
        return SyncPacing();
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

    private T InTransaction<T>(Func<T> mutate) {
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

        _ = Restyled(static (_, _) => true);
        Unit result = PaneHost.Observed(AppKitAppearance.Read(Staging, Fonts).Bind(read => IO.lift(() => ignore(Sent(new HostSignal.Appeared(read))))).RunSafe(),
            nameof(Appeared), Some(ReportFailure));
        _ = SyncPacing();
        return result;
    }

    private Unit Restyled(Func<Key, PaneEntry, bool> affected)
        => InTransaction(() => {
            _panes.Filter(affected).Iter((key, entry) => {
                _ = entry.View.DisplayChanged(entry.Seat.Plane == PanePlane.Window, _hasUnderlay);
                _ = Laid(key, entry.View);
            });
            return Stacked();
        });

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
                    return Skia.Layout.Stage.Edged(area, frame) || Some((Edge: UnitPoint.Center, Frame: frame)).Filter(_ => !Equals(window, staging.Window));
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

    private AppKitHostView Seated(PaneSeat pane)
        => pane.Plane.Switch(
            (Host: this, Pane: pane),
            docked: static state => state.Host._docked,
            above: static state => state.Host.Housed(state.Pane.Region),
            window: static state => state.Host._floated.Find(state.Pane.Ticket.Pane).Map(static held => held.View).IfNone(state.Host._docked),
            framed: static state => state.Host._docked);

    private Unit Stacked() {
        ILookup<AppKitHostView, AppKitPaneView> panes = _panes.Values.OrderBy(static held => held.Seat.StackOrder)
            .ToLookup(held => Seated(held.Seat), static held => held.View);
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

    internal bool Sent(HostSignal signal)
        => !_disposed && _changes.Admits(signal) && PaneHost.Observed(_answer(signal).RunSafe(), nameof(Sent), Some(ReportFailure)).IfFail(alternative: false);

    // --- [PACING]

    public IO<Unit> Run(bool frames)
        => IO.lift(() => PaneHost.OnMain(() => {
            if (_disposed || Running == frames) return unit;
            Running = frames;
            return SyncPacing();
        }));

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
        Present([(entry, Some(update.Drawable))]);
        ignore(SyncPacing());
    }

    internal Unit Ticked(AppKitHostView seat, double target) {
        if (_disposed || _pacing != Some(seat)) return unit;
        TickOnceForTarget(target);
        Seq<PaneEntry> fallbackPanes = toSeq(_panes.Values).Filter(static entry => entry.View.Stale && !entry.View.HasMetalLink).Strict();
        Present(fallbackPanes.Map(static entry => (entry, Option<ICAMetalDrawable>.None)));
        return SyncPacing();
    }

    // --- [INPUT]

    internal bool Chorded(NSEvent theEvent, Option<AppKitHostView> seat = default) {
        if (_disposed) return false;
        Option<NSWindow> window = Optional(theEvent.Window) || seat.Bind(static view => Optional(view.Window))
            .Filter(held => held.WindowNumber == theEvent.WindowNumber);
        if (window.Bind(static held => Optional(held.FirstResponder)).Exists(OwnsPlacedResponder)) return false;
        Option<Key> keyboard = _chorded.Find(theEvent.KeyCode).Bind(held => _changes.Ledger.Find(held.Ticket)).Map(static held => held.Ticket.Pane)
            || window.Bind(windowed => _changes.Ledger.KeyboardOwner.Filter(key => _panes.Find(key).Exists(pane => windowed.Equals(pane.View.Window)))
                || toSeq(_panes.AsIterable().Where(pane => windowed.Equals(pane.Value.View.Window))
                    .OrderByDescending(static pane => pane.Value.View.CanDisplay)
                    .ThenByDescending(static pane => pane.Value.Seat.StackOrder)).Head.Map(static pane => pane.Key));
        Option<(PaneTicket Ticket, KeyEquivalent Key)> taken =
            from pane in keyboard
            from found in _panes.Find(pane)
            let owner = Seated(found.Seat)
            where seat.ForAll(view => ReferenceEquals(view, owner)) && _passed.ForAll(prior => prior.Handle != theEvent.Handle)
            let owned = window.Exists(held => held.Equals(owner.Window) && IsOwnedWindow(held))
            where owned && InterceptsKey(new KeyGuardContext(theEvent, window.Bind(static held => Optional(held.FirstResponder)), owned))
            from keyed in KeyGuardContext.Keyed(theEvent)
            where Sent(new HostSignal.Received(pane, new InputEvent.Pressed(keyed.Key) { Modifiers = keyed.Modifiers, Repeated = theEvent.IsARepeat }))
            select (found.Seat.Ticket, keyed.Key);
        taken.Filter(held => _changes.Ledger.Owns(held.Ticket)).Iter(held => _chorded = _chorded.AddOrUpdate(theEvent.KeyCode, held));
        return taken.IsSome;
    }

    private Option<Key> Entry => toSeq(_panes.AsIterable()).Find(static pane => pane.Value.Seat is { Visible: true } seat && seat.Plane == PanePlane.Docked && pane.Value.View.Focusable)
        .Map(static pane => pane.Key);

    internal bool Enterable(AppKitHostView seat) => !_disposed && ReferenceEquals(seat, _docked) && _changes.Ledger.KeyboardOwner.IsNone && Entry.IsSome;

    internal Unit Entered(AppKitHostView seat, KeyModifiers shift)
        => PaneHost.PostMain(() => {
            if (seat.Window is { } window && Equals(window.FirstResponder, seat) && Enterable(seat)
                && !Entry.Exists(key => Sent(new HostSignal.Received(key, new InputEvent.Pressed(ConsoleKey.Tab) { Modifiers = shift }))))
                Passed(window, shift);
        });

    internal bool Left(Key key, NSEvent theEvent)
        => !_disposed && _docked.Window is { } window && _changes.Ledger.Panes.Find(key).Exists(static seat => seat.Plane == PanePlane.Docked)
            && KeyGuardContext.Tabbed(theEvent).Exists(shift => {
                NSResponder? prior = window.FirstResponder;
                Passed(window, shift);
                return !Equals(window.FirstResponder, prior);
            });

    private void Passed(NSWindow window, KeyModifiers shift) {
        if (shift is KeyModifiers.None) window.SelectKeyViewFollowingView(_docked);
        else window.SelectKeyViewPrecedingView(_docked);
    }

    internal void Unfocused(Key key, AppKitPaneView view)
        => _panes.Find(key).Filter(held => ReferenceEquals(held.View, view)).Iter(held => ignore(PaneHost.PostMain(() => {
            if (!_disposed && _changes.Ledger.KeyboardOwner == Some(key) && _changes.Ledger.Owns(held.Seat.Ticket)
                && view.Window is { FirstResponder: var responder } && !Equals(responder, view)
                && (responder is null || !view.OwnsPlacedResponder(responder)))
                _ = Sent(new HostSignal.Received(key, new InputEvent.Unfocused()));
        })));

    private NSEvent ModifiersChanged(NSEvent theEvent) {
        KeyModifiers modifiers = AppKitPaneView.Modifiers(theEvent.ModifierFlags);
        _panes.Iter((_, pane) => {
            if (pane.View.Window?.WindowNumber == theEvent.WindowNumber) pane.View.ModifiersChanged(modifiers);
        });
        return theEvent;
    }

    internal bool Released(KeyModifiers modifiers, Option<ushort> code = default) {
        HashMap<ushort, (PaneTicket Ticket, KeyEquivalent Key)> released = _chorded.Filter((key, _) => code.ForAll(held => held == key));
        _chorded = _chorded.RemoveRange(released.Keys);
        toSeq(released.Values).Filter(held => _changes.Ledger.Owns(held.Ticket)).Iter(held =>
            ignore(Sent(new HostSignal.Received(held.Ticket.Pane, new InputEvent.Released(held.Key) { Modifiers = modifiers }))));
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
            if (_disposed) return unit;
            try {
                return InTransaction(() => _changes.Apply(this, changes, Projected,
                    error => ignore(PaneHost.Recorded(nameof(Apply), error, Some(ReportFailure)))).RunSafe());
            } finally {
                ignore(SyncPacing());
            }
        }));

    private Fin<PaneEntry> Found(Key key) => _panes.Find(key).ToFin(Fault.Of(SkiaReason.Missing, key));

    private IO<Unit> Projected(PaneChange change, HostLedger next, Option<PaneTicket> ticket) {
        return change switch {
            PaneChange.Opened opened => IO.lift(() => next.Panes[opened.Pane]).Bind(seat =>
                seat.Plane == PanePlane.Window ? Windowed(seat) : Kept(seat)),
            PaneChange.Moved moved => IO.lift(() => Found(moved.Pane).Map(held => {
                PaneSeat seat = next.Panes[moved.Pane];
                _panes = _panes.SetItem(moved.Pane, held with { Seat = seat });
                held.View.Moved(moved.Frame, moved.Clip, moved.Opacity);
                if (held.Seat.Region != moved.Region) _ = Stacked();
                _ = Laid(moved.Pane, held.View);
                return (held.View, Refocus: seat.Visible != held.Seat.Visible && next.KeyboardOwner == Some(moved.Pane));
            })).Bind(held => held.View.Placed().Bind(_ => when(held.Refocus, IO.lift(() => Responding(next, reclaim: false))).As())),
            PaneChange.Painted painted => IO.lift(() => Found(painted.Pane).Map(held => {
                held.View.Painted(painted.Painting, painted.Damage);
                StartPrefetch(held, painted.Painting);
                return Laid(painted.Pane, held.View);
            })),
            PaneChange.Backed backed => IO.lift(() => Found(backed.Pane).Map(held => {
                held.View.Backed(backed.Shapes, held.Seat.Plane == PanePlane.Window, _hasUnderlay);
                _ = Stacked();
                return Laid(backed.Pane, held.View);
            })),
            PaneChange.Touchable => unitIO,
            PaneChange.Spoken spoken => IO.lift(() => Found(spoken.Pane).Map(held => held.View.PublishAccessibility(spoken.Tree, spoken.Notices))),
            PaneChange.Placed placed => IO.lift(() => Found(placed.Pane)).Bind(held => held.View.Placed(placed, _changes.Speech(held.Seat.Ticket))),
            PaneChange.Pointing pointing => IO.lift(() => Cursor(pointing.Cursor).Set()),
            PaneChange.Entering entering => IO.lift(() => {
                _panes.Iter((key, held) => ignore(held.View.Entered(entering.Session.Filter(session => session.Pane == key))));
                return Responding(next);
            }),
            PaneChange.Lifted lifted => ForTicket(owned => IO.lift(() => Found(owned.Pane).Bind(held =>
                lifted.Preview.Traverse(Pictured).As().Bind(preview => held.View.Lifted(lifted, Transfer, preview))))),
            PaneChange.Focused focused => IO.lift(() => {
                _panes.Iter((key, held) => held.View.Focused = focused.Pane == Some(key));
                return Responding(next);
            }),
            PaneChange.Closed closed => IO.lift(() => Found(closed.Pane).Map(held => {
                Option<(NSPanel Panel, AppKitHostView View)> floated = _floated.Find(closed.Pane);
                _panes = _panes.Remove(closed.Pane);
                _floated = _floated.Remove(closed.Pane);
                _chorded = _chorded.Filter((_, key) => key.Ticket != held.Seat.Ticket);
                _scrolling = _scrolling.Filter(pane => !ReferenceEquals(pane, held.View));
                return PaneChanges.Releasing(Seq(
                    IO.lift(() => Responding(next)),
                    IO.lift(Stacked),
                    Released(held.View)) + floated.ToSeq().Map(Retired));
            })).Flatten(),
            PaneChange.Copied copied => IO.lift(() => AppKitTransfer.Copy(copied.Transfer)),
            PaneChange.Pasting pasting => ForTicket(owned => IO.lift(() => PaneHost.PostMain(() =>
                ignore(_changes.Responded(owned, () => AppKitTransfer.Read(NSPasteboard.GeneralPasteboard, clipboard: true)
                    .Map(InputEvent (transfer) => new InputEvent.Pasted(transfer, pasting.Request)), Sent, ReportFailure))))),
            PaneChange.Browsing browsing => ForTicket(owned => IO.lift(() => Found(owned.Pane).Map(held => Browsed(held.View, owned, browsing)))),
        };

        IO<Unit> ForTicket(Func<PaneTicket, IO<Unit>> run) => ticket.Traverse(run).As().Map(static _ => unit);
    }

    private IO<Unit> Windowed(PaneSeat pane) {
        Key key = pane.Ticket.Pane;
        return IO.lift(() => Optional(Staging.Window).ToFin(Fault.Of(SkiaReason.Refused, key)))
            .Bind(parent => IO.lift(static () => new NSPanel(CGRect.Empty, NSWindowStyle.NonactivatingPanel, NSBackingStore.Buffered, deferCreation: true))
                .Transferring(panel => Installed(panel, parent), PanelReleased));

        IO<Unit> Installed(NSPanel panel, NSWindow parent)
            => IO.lift(() => new AppKitHostView(this)).Transferring(view =>
                IO.lift(() => {
                    panel.IsOpaque = false;
                    panel.BackgroundColor = NSColor.Clear;
                    panel.HasShadow = false;
                    panel.ReleaseWhenClosed(value: false);
                    panel.ContentView = view;
                    _floated = _floated.Add(key, (panel, view));
                }).Bind(_ => Kept(pane, IO.lift(() => Ordered(panel, parent)))),
                view => IO.lift(() => ignore(_floated = _floated.Remove(key)))
                    .Ensuring(IO.lift(() => ignore(panel.ContentView = null))).Ensuring(IO.lift(view.Dispose)));

        Unit Ordered(NSPanel panel, NSWindow parent) {
            parent.AddChildWindow(panel, NSWindowOrderingMode.Above);
            NSPanel? above = (from peer in _panes.Values
                              where peer.Seat.StackOrder > pane.StackOrder && peer.Seat.Plane == PanePlane.Window
                              from held in _floated.Find(peer.Seat.Ticket.Pane).ToSeq()
                              where parent.Equals(held.Panel.ParentWindow)
                              orderby peer.Seat.StackOrder
                              select held.Panel).FirstOrDefault();
            return Optional(above).Iter(window => panel.OrderWindow(NSWindowOrderingMode.Below, window.WindowNumber));
        }
    }

    private IO<Unit> Kept(PaneSeat pane, IO<Unit>? attached = null) {
        Key key = pane.Ticket.Pane;
        return IO.lift(() => new AppKitPaneView(this, key)).Transferring(view => IO.lift(() => {
            view.RegisterForDraggedTypes(AppKitTransfer.Kinds);
            _panes = _panes.Add(key, new PaneEntry(view, pane));
            return Stacked();
        }).Bind(_ => attached ?? unitIO), view => IO.lift(() => _panes.Find(key).Filter(held => ReferenceEquals(held.View, view))
            .Iter(_ => _panes = _panes.Remove(key))).Ensuring(Released(view)));
    }

    private Unit Responding(HostLedger? next = null, bool reclaim = true) {
        HostLedger desired = next ?? _changes.Ledger;
        Option<(AppKitPaneView View, NSWindow Window, bool Editing)> target =
            from key in desired.KeyboardOwner
            from seat in desired.Panes.Find(key)
            where seat.Visible
            from found in _panes.Find(key)
            where !found.View.IsHiddenOrHasHiddenAncestor
            from window in Optional(found.View.Window)
            select (found.View, window, desired.Entering.Exists(session => session.Pane == key));
        HashMap<NSWindow, Option<NSResponder>> released = _rested.Filter((window, _) => target.ForAll(held => !window.Equals(held.Window)));
        _rested = _rested.RemoveRange(released.Keys);
        released.Iter(static (window, prior) => {
            if (window.FirstResponder is AppKitPaneView)
                ignore(window.MakeFirstResponder(prior.Filter(responder => responder is not NSView view || window.Equals(view.Window)).ValueUnsafe()));
        });
        return target.Iter(held => {
            NSResponder? responder = held.Window.FirstResponder;
            if (Equals(responder, held.View) || (!held.Editing && responder is { } active && held.View.OwnsPlacedResponder(active))) return;
            bool installed = _rested.ContainsKey(held.Window);
            if (!reclaim && installed) return;
            Option<NSResponder> prior = Optional(responder).Filter(current => current is not (AppKitPaneView or AppKitHostView) && !OwnsPlacedResponder(current));
            if (held.Window.MakeFirstResponder(held.View) && (!installed || prior.IsSome))
                _rested = _rested.AddOrUpdate(held.Window, prior);
        });
    }

    private Unit Browsed(AppKitPaneView pane, PaneTicket ticket, PaneChange.Browsing asked) {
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
                using (panel)
                    _ = _changes.Responded(ticket, () => new InputEvent.Picked(asked.Field, path), Sent, ReportFailure);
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

    private void StartPrefetch(PaneEntry entry, Painting painting) {
        if (_disposed) return;
        Option<Painter> painter = entry.View.RasterFallback
            ? Some(Painting(new PaintDevice.Raster(), painting.Extended))
            : GraphiteDevice.Shared.Map(device => Painting(new PaintDevice.Graphite(device.Recorder), painting.Extended)).ToOption();
        painter.Iter(active => {
            float scale = Scale;
            Action invalidate = () => ignore(PaneHost.PostMain(() => {
                if (_disposed || !_changes.Ledger.Owns(entry.Seat.Ticket)) return;
                _ = entry.View.InvalidateBacking(releaseSurfaces: false);
                _ = SyncPacing();
            }));
            active.Prefetch(painting, scale, invalidate, error => ignore(PaneHost.Recorded(nameof(Painter.Prefetch), error, Some(ReportFailure))), _prefetching.Token);
        });
    }

    // --- [DRAWING]

    private void Present(Seq<(PaneEntry Entry, Option<ICAMetalDrawable> Drawable)> candidates) {
        (Seq<(PaneEntry Entry, Option<ICAMetalDrawable> Drawable)> raster,
            Seq<(PaneEntry Entry, Option<ICAMetalDrawable> Drawable)> gpu) = candidates.Partition(static candidate => candidate.Entry.View.RasterFallback);
        raster.Iter(candidate => {
            candidate.Drawable.Iter(static drawable => drawable.Dispose());
            PresentRaster(candidate.Entry.View);
        });
        if (gpu.IsEmpty) return;

        Fin<Unit> result = GraphiteDevice.Shared.Match(
            Succ: device => {
                PaintDevice.Graphite graphite = new(device.Recorder);
                return device.Present(gpu.Choose(candidate => candidate.Entry.View.PrepareGpuFrame(
                    device,
                    candidate.Drawable,
                    extended => Painting(graphite, extended),
                    frame => candidate.Entry.Seat.Region.Bind(key => _underlay(key, frame, device))).IfFail(error => {
                        Fallback(candidate.Entry.View, error);
                        return None;
                    })).Strict());
            },
            Fail: error => gpu.Iter(static candidate => candidate.Drawable.Iter(static drawable => drawable.Dispose())).Return(error));
        _ = result.IfFail(error => gpu.Filter(static candidate => !candidate.Entry.View.RasterFallback)
            .Iter(candidate => Fallback(candidate.Entry.View, error)));
    }

    private void Fallback(AppKitPaneView pane, Error error) {
        _ = pane.EnterRasterFallback(error, Some(ReportFailure));
        PresentRaster(pane);
    }

    private void PresentRaster(AppKitPaneView pane)
        => ignore(PaneHost.Observed(
            pane.PresentRaster(extended => Painting(new PaintDevice.Raster(), extended)),
            nameof(PresentRaster),
            Some(ReportFailure)));

    private Fin<NSImage> Pictured(Painting preview) {
        float scale = float.Max(1f, Scale);
        SKSizeI pixels = SKRectI.Ceiling(SKRect.Create(float.Max(1f, preview.Bounds.Width * scale), float.Max(1f, preview.Bounds.Height * scale))).Size;
        using ResourceLease snapshotLease = preview.Retain();
        using SKSurface? surface = SKSurface.Create(AppKitPixels.Format(preview.Extended, pixels).Image);
        return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, pixels)).Bind(held => {
            held.Canvas.Scale(scale);
            held.Canvas.Translate(-preview.Bounds.Left, -preview.Bounds.Top);
            return Painting(new PaintDevice.Raster(), preview.Extended).DrawRetained(held.Canvas, preview, []).RunSafe().Bind(drawLease => {
                using (drawLease) {
                    return AppKitPixels.Read(held, preview.Extended, image => new NSImage(image,
                        new CGSize(Math.Max(1d, preview.Bounds.Width), Math.Max(1d, preview.Bounds.Height))));
                }
            });
        });
    }

    // --- [CLEANUP]

    private static IO<Unit> Released(AppKitPaneView view)
        => PaneChanges.Releasing([
            IO.lift(view.Close),
            view.Released,
            IO.lift(view.Root.RemoveFromSuperview),
            IO.lift(view.Relinquish),
        ]);

    private static IO<Unit> Retired((NSPanel Panel, AppKitHostView View) floated)
        => PanelDetached(floated.Panel)
            .Ensuring(IO.lift(() => ignore(floated.Panel.ContentView = null)))
            .Ensuring(IO.lift(floated.View.Dispose))
            .Ensuring(IO.lift(floated.Panel.Dispose));

    private static IO<Unit> PanelDetached(NSPanel panel)
        => IO.lift(() => Optional(panel.ParentWindow).Iter(parent => parent.RemoveChildWindow(panel)))
            .Ensuring(IO.lift(panel.Close));

    private static IO<Unit> PanelReleased(NSPanel panel)
        => PanelDetached(panel).Ensuring(IO.lift(panel.Dispose));

    public void Dispose()
        => ignore(PaneHost.OnMain(() => {
            if (_disposed) return unit;
            _disposed = true;
            _answer = static _ => IO.pure(value: false);
            Seq<PaneEntry> panes = toSeq(_panes.Values).Strict();
            Seq<(NSPanel Panel, AppKitHostView View)> windows = toSeq(_floated.Values).Strict();
            Seq<Overlay> overlays = _overlays;
            Seq<Painter> painters = toSeq(_painters.Values).Strict();
            _changes.Clear();
            (_scrolling, _lastStage, _passed) = (None, None, None);
            (_panes, _floated, _views, _overlays, _origin, _painters, _chorded) = ([], [], [], [], None, [], []);

            return PaneHost.Observed(PaneChanges.Releasing(Seq(
                IO.lift(_prefetching.Cancel),
                IO.lift(_prefetching.Dispose),
                IO.lift(SyncPacing),
                IO.lift(() => Responding()),
                IO.lift(() => NSEvent.RemoveMonitor(_monitored)),
                IO.lift(_monitored.Dispose),
                IO.lift(_observing.Dispose),
                IO.lift(_appearing.Dispose))
                + panes.Map(static held => Released(held.View))
                + windows.Map(Retired)
                + overlays.Bind(static held => Seq(IO.lift(held.Watched.Dispose), IO.lift(held.View.RemoveFromSuperview), IO.lift(held.View.Dispose)))
                + painters.Map(static painter => IO.lift(painter.Dispose))
                + Seq(IO.lift(Transfer.Dispose), IO.lift(Fonts.Dispose), IO.lift(Docked.Dispose), IO.lift(_docked.Dispose)))
                .RunSafe(), nameof(Dispose), Some(ReportFailure));
        }));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed class AppKitInitializer : IPlatformInitializer, IPaneHostHandler {
    public void Initialize(Platform platform) => platform.Add<IPaneHostHandler>(static () => new AppKitInitializer());

    PaneHost IPaneHostHandler.Made(TimeProvider clock, Func<Key, Option<AccessibilityNode>, IO<Control>> native, Option<Func<KeyGuardContext, bool>> interceptsKey)
        => new PaneHost.AppKit(new AppKitPaneHost(clock) { Native = native, InterceptsKey = interceptsKey.IfNone(KeyGuardContext.Allowed) });
}
