using AppKit;
using CoreAnimation;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;
using UniformTypeIdentifiers;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GlassRequest(BackdropShape Shape, Option<(SKImage Picture, SKRect Frame)> Behind, float Scale, GraphiteDevice Device);

public sealed class AppKitPaneHost : IOverlayHost {
    private sealed record Overlay(NSWindow Window, AppKitHostView Seat, Seq<(CoveredView Covered, NSView View)> Regions, EnvIO Watched);

    private sealed record Held(AppKitPaneView View, PresentedPane Pane, Option<(NSPanel Panel, AppKitHostView Seat)> Floated);

    private readonly TimeProvider _clock;
    private readonly AppKitHostView _docked;
    private readonly IDisposable _appearing;
    private readonly EnvIO _observing = EnvIO.New(token: CancellationToken.None);
    private readonly CancellationTokenSource _prefetching = new();
    private readonly NSObject _monitored;
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private HashMap<Key, Held> _panes;
    private HashMap<(PaintDevice Device, bool Extended), PaneRenderer> _renderers;
    private Seq<NSPanel> _ordered;
    private Seq<(CoveredView Covered, NSView View)> _covered;
    private Seq<Overlay> _overlays;
    private HashMap<Key, Underlay> _underlays;
    private HashMap<NSWindow, Option<NSResponder>> _rested;
    private Option<NSWindow> _carried;
    private HashMap<ushort, (Key Pane, KeyEquivalent Name)> _struck;
    private Option<NSEvent> _passed;
    private Option<AppKitPaneView> _scrolling;
    private Option<AppKitHostView> _pacing;
    private Option<Stage> _staged;
    private double _lastTick = double.NegativeInfinity;
    private int _transactions;
    private bool _deferredStage;
    private bool _deferredAppearance;
    private bool _deferredPacing;
    private bool _awaitingStage;
    private bool _disposed;

    public Func<NSEvent, Option<NSResponder>, bool> InterceptsKey { get; init; } = OutsideText;

    public Func<Key, Option<AccessibilityNode>, IO<(NSView View, IO<Unit> Removed)>> Native { get; init; } = static (_, _) => IO.lift(static () => (new NSView(), unitIO));

    public Func<NSView, bool> FillsWindow { get; init; } = static docked => docked.Window is { } window && docked.Equals(window.ContentView);

    public Func<GlassRequest, Option<(SKImage Picture, SKRect Frame)>> Glass { get; init; } = static _ => None;

    public Option<Action<Error>> Faulted { get; init; }

    public NSView Docked => _docked;

    public FontCollection Fonts { get; } = new();

    internal AppKitDragging Dragging { get; } = new();

    internal Presentation Shown { get; private set; } = Presentation.Empty;

    internal NSCursor Pointer => Shown.Cursor.Map(
        @default: NSCursor.ArrowCursor, pointer: NSCursor.PointingHandCursor, text: NSCursor.IBeamCursor, crosshair: NSCursor.CrosshairCursor, move: NSCursor.OpenHandCursor,
        grab: NSCursor.OpenHandCursor, grabbing: NSCursor.ClosedHandCursor, columnResize: NSCursor.ColumnResizeCursor, rowResize: NSCursor.RowResizeCursor,
        notAllowed: NSCursor.OperationNotAllowedCursor);

    public AppKitPaneHost(TimeProvider clock) {
        _clock = clock;
        _docked = new AppKitHostView(this);
        _appearing = AppKitAppearance.Watch(IO.lift(Appeared), Some(ReportFailure)).Run();
        NSNotificationCenter center = NSNotificationCenter.DefaultCenter;
        ignore(AppKitAppearance.Observing(center, NSWindow.DidUpdateNotification, notification =>
            Optional(notification.Object as NSWindow).Filter(window => _covered.Exists(held => window.Equals(held.View.Window)
                && !Covering(held.Covered.Key).Exists(overlay => overlay.Window.Equals(window)))).Iter(_ => ignore(Staged()))).Run(_observing));
        ignore(AppKitAppearance.Observing(center, NSApplication.DidResignActiveNotification, _ => Deactivated()).Run(_observing));
        ignore(AppKitAppearance.Observing(center, NSApplication.DidBecomeActiveNotification, _ => ignore(Staged())).Run(_observing));
        _monitored = NSEvent.AddLocalMonitorForEventsMatchingMask(NSEventMask.KeyDown | NSEventMask.KeyUp | NSEventMask.FlagsChanged, monitored => {
            if (_disposed) return monitored;
            _passed = None;
            return monitored.Type switch {
                NSEventType.KeyDown when monitored.Window?.FirstResponder is { } responder && OwnsPlacedResponder(responder) => monitored,
                NSEventType.KeyDown when Shown.Entering.IsSome && monitored.Window?.FirstResponder is AppKitPaneView => monitored,
                NSEventType.KeyDown when Struck(monitored) => null!,
                NSEventType.KeyDown => ignore(_passed = monitored).Return(monitored),
                NSEventType.KeyUp when Released(monitored.ModifierFlags.KeyModifiers, monitored.KeyCode) => null!,
                NSEventType.FlagsChanged => ModifiersChanged(monitored),
                _ => monitored,
            };
        });
    }

    private AppKitHostView Staging => _overlays.Head.Map(static held => held.Seat).IfNone(_docked);

    private Seq<AppKitHostView> Seats => toSeq(_panes.Values).Choose(static held => held.Floated).Map(static held => held.Seat) + _overlays.Map(static held => held.Seat) + Seq(_docked);

    private Option<Overlay> Covering(Key region) => _overlays.Find(overlay => overlay.Regions.Exists(held => held.Covered.Key == region));

    private AppKitHostView Seated(Held held)
        => held.Pane.Plane == PanePlane.Above ? held.Pane.Region.Bind(Covering).Map(static overlay => overlay.Seat).IfNone(() => Staging)
            : held.Floated.Map(static floated => floated.Seat).IfNone(_docked);

    private bool OwnsPlacedResponder(NSResponder responder) => _panes.Exists((_, held) => held.View.OwnsPlacedResponder(responder));

    public static bool OutsideText(NSEvent _, Option<NSResponder> responder) => responder.ForAll(static held => held is not NSText);

    internal void ReportFailure(Error error) => Faulted.Iter(log => log(error));

    // --- [STAGE]

    public IO<Stage> Stage => IO.lift(() => MainThread.Run(Measured));

    public IO<HostAppearance> Appearance => IO.lift(() => MainThread.Run(() => Staging)).Bind(seat => AppKitAppearance.Read(seat, Fonts));

    public IO<Unit> Cover(Seq<CoveredView> views)
        => IO.lift(() => MainThread.Run(() => {
            if (_disposed) return unit;
            _covered = views.Choose(static covered => Optional(Runtime.GetNSObject<NSView>(covered.View)).Map(view => (covered, view))).Strict();
            return InTransaction(Regrouped);
        }));

    public IO<Unit> Beneath(Key view, Underlay underlay)
        => IO.lift(() => MainThread.Run(() => {
            if (_disposed) return fun(underlay.Dispose)();
            Option<Underlay> prior = _underlays.Find(view);
            _underlays = _underlays.AddOrUpdate(view, underlay);
            prior.Iter(static held => held.Dispose());
            _ = InTransaction(() => {
                Seq<Held> changed = toSeq(_panes.Values).Filter(held => held.Pane.Region == Some(view) && held.View.Underlaid(underlay.Pictured)).Strict();
                _ = changed.Iter(held => ignore(Laid(held)));
                return changed.IsEmpty ? unit : Stacked();
            });
            if (prior.Bind(static held => held.Tones) != underlay.Tones) _ = Staged();
            return SyncPacing();
        }));

    internal void Resized(AppKitHostView seat) {
        if (ReferenceEquals(seat, _docked)) ignore(Staged());
    }

    internal Unit DisplayChanged(AppKitHostView seat) {
        if (_disposed) return unit;
        if (_transactions > 0) return ignore(_deferredAppearance = true);
        _ = Restyled(held => ReferenceEquals(Seated(held), seat));
        return SyncPacing();
    }

    internal Unit Staged() {
        if (_disposed || _awaitingStage) return unit;
        if (_transactions > 0) return ignore(_deferredStage = true);
        _awaitingStage = true;
        return MainThread.Post(() => {
            _awaitingStage = false;
            if (_disposed) return;
            ignore(InTransaction<Unit>(_covered.Exists(held => Optional(held.View.Window) != Covering(held.Covered.Key).Map(static overlay => overlay.Window)) ? Regrouped : Restaged));
        });
    }

    private T InTransaction<T>(Func<T> mutate) {
        _transactions++;
        CATransaction.Begin();
        CATransaction.DisableActions = true;
        try {
            return mutate();
        } finally {
            CATransaction.Commit();
            _transactions--;
            if (_transactions is 0) Resumed();
        }
    }

    private void Resumed() {
        if (_disposed) return;
        (bool appearance, bool stage, bool pacing) = (_deferredAppearance, _deferredStage, _deferredPacing);
        (_deferredAppearance, _deferredStage, _deferredPacing) = (false, false, false);
        if (appearance) ignore(Appeared());
        if (stage) ignore(Staged());
        if (pacing || appearance || stage) ignore(SyncPacing());
    }

    private Unit Regrouped() {
        Seq<Overlay> prior = _overlays;
        _overlays = toSeq(_covered.Choose(static held => Optional(held.View.Window).Map(window => (Window: window, Region: held))).GroupBy(static held => held.Window)).Map(group => {
            Seq<(CoveredView Covered, NSView View)> regions = toSeq(group.Select(static held => held.Region)).Strict();
            Option<Overlay> previous = prior.Find(held => held.Window.Equals(group.Key));
            return previous.Filter(held => held.Regions == regions).IfNone(() => Watched(new Overlay(
                group.Key, previous.Map(static held => held.Seat).IfNone(() => new AppKitHostView(this)), regions, EnvIO.New(token: CancellationToken.None))));
        }).Strict();
        prior.Filter(held => !_overlays.Exists(next => ReferenceEquals(next, held))).Iter(static held => held.Watched.Dispose());
        _overlays.Iter(static held => Optional(held.Window.ContentView).Filter(content => !toSeq(content.Subviews).Last.Exists(top => ReferenceEquals(top, held.Seat)))
            .Iter(content => content.AddSubview(held.Seat)));
        _ = Stacked();
        prior.Filter(held => !_overlays.Exists(next => ReferenceEquals(next.Seat, held.Seat))).Iter(static gone => {
            gone.Seat.RemoveFromSuperview();
            gone.Seat.Dispose();
        });
        HashMap<Key, Underlay> uncovered = _underlays.Filter((key, _) =>
            prior.Exists(held => held.Regions.Exists(region => region.Covered.Key == key)) && !_covered.Exists(held => held.Covered.Key == key));
        _underlays = _underlays.RemoveRange(uncovered.Keys);
        uncovered.Iter(static (_, held) => held.Dispose());
        return Restaged();
    }

    private Overlay Watched(Overlay overlay) {
        NSNotificationCenter center = NSNotificationCenter.DefaultCenter;
        ignore(overlay.Regions.Traverse(region => IO.lift(() => {
            region.View.PostsFrameChangedNotifications = true;
            region.View.PostsBoundsChangedNotifications = true;
        }).Bind(_ => Seq(NSView.FrameChangedNotification, NSView.BoundsChangedNotification)
                .Traverse(name => AppKitAppearance.Observing(center, name, _ => Staged(), region.View)).As())).As()
            .Bind(_ => Seq(NSWindow.DidMoveNotification, NSWindow.DidResizeNotification)
                .Traverse(name => AppKitAppearance.Observing(center, name, _ => Staged(), overlay.Window)).As())
            .Run(overlay.Watched));
        return overlay;
    }

    private Unit Restaged() {
        _overlays.Iter(static held => Optional(held.Seat.Superview).Iter(content => held.Seat.Frame = held.Regions
            .Filter(static region => region.View.Window is not null)
            .Map(region => content.ConvertRectFromView(Part(region), region.View))
            .Fold(CGRect.Empty, static (union, frame) => union.IsEmpty ? frame : CGRect.Union(union, frame))));
        _panes.Iter((_, held) => ignore(Laid(held)));
        _ = Ordered();
        _ = Responding(reclaim: false);
        Stage next = Measured();
        if (_staged != Some(next)) {
            _staged = Some(next);
            ignore(Sent(next));
        }

        return SyncPacing();
    }

    internal Unit Appeared() {
        if (_disposed) return unit;
        if (_transactions > 0) return ignore(_deferredAppearance = true);
        _ = Restyled(static _ => true);
        Unit result = HostFaults.Observed(AppKitAppearance.Read(Staging, Fonts).Bind(read => IO.lift(() => ignore(Sent(read)))).RunSafe(),
            nameof(Appeared), Some(ReportFailure));
        _ = SyncPacing();
        return result;
    }

    private Unit Restyled(Func<Held, bool> affected)
        => InTransaction(() => {
            _panes.Filter(affected).Iter((_, held) => {
                held.View.Back(Underlaid(held.Pane));
                held.View.Drawn.Invalidate(releaseSurface: true);
                ignore(Laid(held));
            });
            return Stacked();
        });

    private float Scale => (float)(Optional(Staging.Window).Map(static window => window.BackingScaleFactor) || Optional(NSScreen.MainScreen).Map(static screen => screen.BackingScaleFactor)).IfNone(1);

    private Stage Measured() {
        AppKitHostView staging = Staging;
        SKRect area = Flat(staging.Bounds);
        bool floats = _docked.Window is { } own && !own.Equals(staging.Window);
        return new Stage(SKRect.Create(area.Size), Scale) {
            Panel = (_docked.Window, _docked.IsHiddenOrHasHiddenAncestor, _docked.Bounds.IsEmpty) switch {
                (null, _, _) or (_, true, _) or (_, _, true) => None,
                (_, false, false) when ReferenceEquals(_docked, staging) => Some((UnitPoint.Center, area)),
                (_, false, false) => Across(_docked, _docked.Bounds, staging).Map(Flat).Bind(frame =>
                    Layout.Stage.Edged(area, frame) || Some((Edge: UnitPoint.Center, Frame: frame)).Filter(_ => floats)),
            },
            PanelFloats = floats,
            Regions = _overlays.Bind(overlay => overlay.Regions.Choose(region => Across(region.View, Part(region), staging).Map(frame => new StageRegion(region.Covered.Key, Flat(frame)) {
                Occupied = Shared(region, region.Covered.Occupied),
                Subjects = Shared(region, region.Covered.Subjects),
                Beneath = _underlays.Find(region.Covered.Key).Bind(held => Origin(region).Bind(held.TonesFrom)),
                Window = Some(overlay.Seat).Filter(seat => !ReferenceEquals(seat, staging)).Bind(seat => Across(seat, seat.Bounds, staging)).Map(Flat),
            }))).Strict(),
            Window = FillsWindow(_docked),
            Phase = Seats.Map(static seat => seat.Phase).Fold(StagePhase.Hidden, static (activity, next) =>
                next == StagePhase.Active || activity == StagePhase.Hidden ? next : activity),
        };

        Seq<SKRect> Shared((CoveredView Covered, NSView View) region, Seq<SKRect> areas)
            => areas.Choose(held => Across(region.View, Inner(region.View, held), staging)).Map(Flat).Strict();
    }

    private Option<SKPoint> Origin((CoveredView Covered, NSView View) region) => Across(region.View, region.View.Bounds, Staging).Map(Flat).Map(static frame => frame.Location);

    private static CGRect Part((CoveredView Covered, NSView View) region) => region.Covered.Part.Map(part => Inner(region.View, part)).IfNone(region.View.Bounds);

    private static CGRect Inner(NSView view, SKRect area)
        => new(view.Bounds.X + area.Left, view.IsFlipped ? view.Bounds.Y + area.Top : view.Bounds.Bottom - area.Bottom, area.Width, area.Height);

    private static SKRect Flat(CGRect rect) => SKRect.Create((float)rect.X, (float)rect.Y, (float)rect.Width, (float)rect.Height);

    private static Option<CGRect> Across(NSView origin, CGRect rect, NSView destination)
        => from source in Optional(origin.Window)
           from target in Optional(destination.Window)
           select source.Equals(target)
               ? destination.ConvertRectFromView(rect, origin)
               : destination.ConvertRectFromView(target.ConvertRectFromScreen(source.ConvertRectToScreen(origin.ConvertRectToView(rect, aView: null))), aView: null);

    private Unit Laid(Held held) {
        AppKitHostView staging = Staging;
        held.Floated.Iter(floated => Optional(staging.Window)
            .Map(window => window.ConvertRectToScreen(staging.ConvertRectToView(Framed(held.View.Reach), aView: null)))
            .Filter(screen => screen != floated.Panel.Frame)
            .Iter(screen => floated.Panel.SetFrame(screen, display: true)));
        return (from seat in Optional(held.View.Superview)
                from window in Optional(seat.Window)
                select held.View.Laid(seat, local => Across(staging, Framed(local), seat), (float)window.BackingScaleFactor)).IfNone(unit);

        CGRect Framed(SKRect local) => new(held.Pane.Frame.Left + local.Left, held.Pane.Frame.Top + local.Top, local.Width, local.Height);
    }

    private Unit Stacked() {
        ILookup<AppKitHostView, AppKitPaneView> seated = Shown.Panes.Choose(pane => _panes.Find(pane.Key)).ToLookup(Seated, static held => held.View);
        return Seats.Iter(seat => ignore(seat.Stack(toSeq(seated[seat]).Strict())));
    }

    private Unit Ordered()
        => Optional(Staging.Window).Iter(parent => {
            Seq<NSPanel> panels = Shown.Panes.Choose(pane => _panes.Find(pane.Key)).Choose(static held => held.Floated).Map(static floated => floated.Panel).Strict();
            panels.Filter(panel => !parent.Equals(panel.ParentWindow)).Iter(panel => {
                Optional(panel.ParentWindow).Iter(prior => prior.RemoveChildWindow(panel));
                parent.AddChildWindow(panel, NSWindowOrderingMode.Above);
            });
            if (panels != _ordered)
                panels.Zip(panels.Tail, static (below, above) => (Below: below, Above: above)).Iter(static pair => pair.Above.OrderWindow(NSWindowOrderingMode.Above, pair.Below.WindowNumber));
            _ordered = panels;
        });

    // --- [PRESENTING]

    public IO<Unit> Present(Presentation next)
        => IO.lift(() => MainThread.Run(Fin<Unit> () => {
            if (_disposed) return unit;
            try {
                return InTransaction(() => Presented(next).RunSafe());
            } finally {
                ignore(SyncPacing());
            }
        }));

    private IO<Unit> Presented(Presentation next)
        => IO.lift(() => {
            Presentation prior = Shown;
            Shown = next;
            Seq<Held> gone = toSeq(_panes.Values).Filter(held => !next.Find(held.Pane.Key).Exists(pane => pane.Plane == held.Pane.Plane)).Strict();
            _panes = _panes.RemoveRange(gone.Map(static held => held.Pane.Key));
            HashSet<Key> kept = toHashSet(_panes.Keys);
            bool reclaim = prior.KeyboardOwner != next.KeyboardOwner || prior.Entering.Map(static session => session.Field) != next.Entering.Map(static session => session.Field)
                || next.KeyboardOwner.Exists(key => next.Find(key).IsSome && !kept.Contains(key));
            return (next.Panes.Map(Updated)
                + Seq(IO.lift(Rested), IO.lift(Stacked))
                + next.Panes.Map(pane => Filled(pane, next, kept.Contains(pane.Key) ? prior : Presentation.Empty))
                + Seq(IO.lift(Ordered), IO.lift(() => Responding(reclaim)))
                + gone.Map(Released)
                + Seq(when(prior.Cursor != next.Cursor, IO.lift(Pointer.Set)).As())).RunEvery();
        }).Flatten();

    private IO<Unit> Updated(PresentedPane pane)
        => Forgetting(pane.Key, IO.lift(Fin<Unit> () => {
            if (pane.Plane == PanePlane.Framed) return Fault.Of(SkiaReason.Refused, pane.Key);
            Held held = _panes.Find(pane.Key).IfNone(() => Opened(pane)) with { Pane = pane };
            _panes = _panes.AddOrUpdate(pane.Key, held);
            if (held.View.Show(this, pane, Underlaid(pane))) Prefetch(held);
            return unit;
        }));

    private IO<Unit> Filled(PresentedPane pane, Presentation next, Presentation prior)
        => IO.lift(() => _panes.Find(pane.Key)).Bind(found => found.Traverse(held => Forgetting(pane.Key,
            IO.lift(() => Laid(held)).Bind(_ => held.View.Fill(next.Entering.Filter(session => session.Pane == pane.Key), next.Notices(prior, pane.Key))))).As()).Map(static _ => unit);

    private Held Opened(PresentedPane pane)
        => new(new AppKitPaneView(), pane, Some(pane).Filter(static held => held.Plane == PanePlane.Window).Map(_ => {
            AppKitHostView seat = new(this);
            NSPanel panel = new(CGRect.Empty, NSWindowStyle.NonactivatingPanel, NSBackingStore.Buffered, deferCreation: true) {
                IsOpaque = false,
                BackgroundColor = NSColor.Clear,
                HasShadow = false,
                ContentView = seat,
            };
            panel.ReleaseWhenClosed(value: false);
            return (panel, seat);
        }));

    private IO<Unit> Forgetting(Key pane, IO<Unit> step)
        => step.Catch(error => IO.lift(() => {
            Option<Held> failed = _panes.Find(pane);
            _panes = _panes.Remove(pane);
            return failed.Map(Released).IfNone(unitIO);
        }).Flatten().Bind(_ => IO.fail<Unit>(error))).As();

    private bool Underlaid(PresentedPane pane) => pane.Region.Bind(_underlays.Find).Exists(static held => held.Pictured);

    private void Prefetch(Held held)
        => (held.View.Drawn.RasterFallback
            ? Some(Painting(new PaintDevice.Raster(), held.Pane.Painting.Extended))
            : GraphiteDevice.Shared.Map(device => Painting(new PaintDevice.Graphite(device.Recorder), held.Pane.Painting.Extended)).ToOption())
            .Iter(renderer => renderer.Prefetch(held.Pane.Painting, Scale, () => ignore(MainThread.Post(() => {
                if (_disposed || !_panes.Find(held.Pane.Key).Exists(current => ReferenceEquals(current.View, held.View))) return;
                held.View.Drawn.Invalidate();
                _ = SyncPacing();
            })), error => ignore(HostFaults.Recorded(nameof(Prefetch), error, Some(ReportFailure))), _prefetching.Token));

    // --- [KEYBOARD_FOCUS]

    private Option<(AppKitPaneView View, NSWindow Window, bool Editing)> KeyboardTarget
        => from key in Shown.KeyboardOwner
           from held in _panes.Find(key)
           let seat = Seated(held)
           where held.Pane.Visible && !seat.IsHiddenOrHasHiddenAncestor
           from window in Optional(seat.Window)
           select (held.View, window, Shown.Entering.IsSome);

    private Unit Rested() {
        Option<NSWindow> owner = KeyboardTarget.Map(static held => held.Window);
        HashMap<NSWindow, Option<NSResponder>> released = _rested.Filter((window, _) => !owner.Exists(window.Equals));
        _rested = _rested.RemoveRange(released.Keys);
        _ = released.Iter(static (window, prior) => {
            if (window.FirstResponder is AppKitPaneView)
                ignore(window.MakeFirstResponder(prior.Filter(responder => responder is not NSView view || window.Equals(view.Window)).ValueUnsafe()));
        });
        if (owner.IsSome) return unit;
        Option<NSWindow> carried = _carried;
        _carried = None;
        return carried.Filter(window => window.IsKeyWindow && !window.Equals(Staging.Window)).Iter(_ => Staging.Window?.MakeKeyWindow());
    }

    private Unit Carried(NSWindow next)
        => Optional(NSApplication.SharedApplication.KeyWindow)
            .Filter(prior => !prior.Equals(next) && next.CanBecomeKeyWindow && Seats.Exists(seat => prior.Equals(seat.Window)))
            .Iter(_ => {
                _carried = next;
                next.MakeKeyWindow();
            });

    private Unit Responding(bool reclaim) {
        _ = Rested();
        return KeyboardTarget.Iter(target => {
            if (reclaim) _ = Carried(target.Window);
            NSResponder? responder = target.Window.FirstResponder;
            if (Equals(responder, target.View) || (!target.Editing && responder is { } active && target.View.OwnsPlacedResponder(active))) return;
            bool installed = _rested.ContainsKey(target.Window);
            if (!reclaim && installed) return;
            Option<NSResponder> prior = Optional(responder)
                .Filter(current => current is not (AppKitPaneView or AppKitHostView or NSWindow) && !OwnsPlacedResponder(current));
            if (target.Window.MakeFirstResponder(target.View) && (!installed || prior.IsSome))
                _rested = _rested.AddOrUpdate(target.Window, prior);
        });
    }

    internal void Unfocused(Key key, AppKitPaneView view)
        => ignore(MainThread.Post(() => {
            if (Shown.KeyboardOwner == Some(key) && _panes.Find(key).Exists(held => ReferenceEquals(held.View, view))
                && view.Window is { FirstResponder: var responder } && !Equals(responder, view) && (responder is null || !view.OwnsPlacedResponder(responder)))
                _ = Sent(key, new InputEvent.Unfocused());
        }));

    private Option<Key> Entry
        => Shown.Panes.Find(pane => pane.Visible && pane.Plane == PanePlane.Docked && _panes.Find(pane.Key).Exists(static held => held.View.Focusable)).Map(static pane => pane.Key);

    internal bool Enterable(AppKitHostView seat) => !_disposed && ReferenceEquals(seat, _docked) && Shown.KeyboardOwner.IsNone && Entry.IsSome;

    internal Unit Entered(AppKitHostView seat, KeyModifiers shift)
        => MainThread.Post(() => {
            if (seat.Window is { } window && Equals(window.FirstResponder, seat) && Enterable(seat)
                && !Entry.Exists(key => Sent(key, new InputEvent.Pressed(ConsoleKey.Tab) { Modifiers = shift })))
                Passed(window, shift);
        });

    internal bool Left(PresentedPane pane, NSEvent theEvent)
        => !_disposed && _docked.Window is { } window && _panes.Find(pane.Key).Exists(held => window.Equals(held.View.Window)) && theEvent.Tabbed.Exists(shift => {
            NSResponder? prior = window.FirstResponder;
            Passed(window, shift);
            return !Equals(window.FirstResponder, prior);
        });

    private void Passed(NSWindow window, KeyModifiers shift) {
        if (shift is KeyModifiers.None) window.SelectKeyViewFollowingView(_docked);
        else window.SelectKeyViewPrecedingView(_docked);
    }

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => MainThread.Run(() => ignore(_answer = answer)));

    public IO<T> Invoke<T>(IO<T> work) => IO.liftVAsync(environment => MainThread.RunAsync(() => work.RunAsync(environment)));

    private bool Sent(HostSignal signal)
        => !_disposed && HostFaults.Observed(_answer(signal).RunSafe(), nameof(Sent), Some(ReportFailure)).IfFail(alternative: false);

    internal bool Sent(Key pane, InputEvent input) => Sent(input with { Pane = pane });

    // --- [REQUESTS]

    public IO<Unit> Request(HostRequest request)
        => IO.lift(() => MainThread.Run(Fin<Unit> () => _disposed ? unit : request switch {
            HostRequest.Drag drag => _panes.Find(drag.Pane).Match(Some: held => held.View.Drag(drag, () => drag.Preview.Traverse(Pictured).As()), None: () => Dragged(drag)),
            HostRequest.Copy copy => AppKitPasteboard.Copy(copy.Transfer),
            HostRequest.Paste paste => AppKitPasteboard.Read(NSPasteboard.GeneralPasteboard).Map(paste.Answer).IfNone(unitIO).RunSafe(),
            HostRequest.Browse browse => Browsed(_panes.Find(browse.Pane).Bind(static held => Optional(held.View.Window)) || Optional(Staging.Window), browse),
            HostRequest.Announce announce => AppKitAccessibilityTree.Announced(announce.Text, announce.Live, Staging),
            HostRequest.Haptic haptic => Optional(NSHapticFeedbackManager.DefaultPerformer).Iter(performer => performer.PerformFeedback(
                haptic.AtLimit ? NSHapticFeedbackPattern.LevelChange : NSHapticFeedbackPattern.Alignment, NSHapticFeedbackPerformanceTime.Now)),
        }));

    private Fin<Unit> Dragged(HostRequest.Drag asked)
        => from dragged in Optional(NSApplication.SharedApplication.CurrentEvent)
               .Filter(static current => current.Type is NSEventType.LeftMouseDown or NSEventType.LeftMouseDragged).ToFin(Fault.Of(SkiaReason.Missing, asked.Pane))
           let seat = Seats.Find(held => dragged.Window is { } window && window.Equals(held.Window)).IfNone(() => Staging)
           from at in Across(Staging, new CGRect(asked.At.X, asked.At.Y, 1, 1), seat).ToFin(Fault.Of(SkiaReason.Missing, asked.Pane))
           from picture in asked.Preview.Traverse(Pictured).As()
           from begun in Dragging.Begun(seat, dragged, asked with { At = Flat(at).Location }, picture)
           select begun;

    private Unit Browsed(Option<NSWindow> over, HostRequest.Browse asked) {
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
        return over.Match(
            Some: window => panel.BeginSheet(window, result => {
                using (panel)
                    Optional(panel.Url?.Path).Filter(_ => (long)result is (long)NSModalResponse.OK)
                        .Iter(path => ignore(HostFaults.Observed(asked.Answer(path).RunSafe(), nameof(HostRequest.Browse), Some(ReportFailure))));
            }),
            None: panel.Dispose);
    }

    // --- [KEYS]

    internal bool Struck(NSEvent theEvent, Option<AppKitHostView> seat = default) {
        if (_disposed) return false;
        Option<NSWindow> window = Optional(theEvent.Window) || seat.Bind(static view => Optional(view.Window)).Filter(held => held.WindowNumber == theEvent.WindowNumber);
        Option<NSResponder> responder = window.Bind(static held => Optional(held.FirstResponder));
        if (responder.Exists(OwnsPlacedResponder)) return false;
        Seq<Held> seated = Shown.Panes.Rev().Choose(pane => _panes.Find(pane.Key)).Filter(held => window.Exists(windowed => windowed.Equals(held.View.Window))).Strict();
        Option<(Key Pane, KeyEquivalent Name)> taken =
            from target in (_struck.Find(theEvent.KeyCode).Map(static prior => prior.Pane).Filter(Known) || Shown.KeyboardOwner.Filter(key => !_panes.ContainsKey(key)))
                    .Bind(key => (_panes.Find(key).Map(Seated) || seat || Seats.Find(view => window.Exists(windowed => windowed.Equals(view.Window)))).Map(owner => (Pane: key, Seat: owner)))
                || (seated.Find(held => Shown.KeyboardOwner == Some(held.Pane.Key)) || seated.Find(static held => held.View.CanDisplay) || seated.Head)
                    .Map(held => (Pane: held.Pane.Key, Seat: Seated(held)))
            where seat.ForAll(view => ReferenceEquals(view, target.Seat)) && window.Exists(windowed => windowed.Equals(target.Seat.Window))
                && _passed.ForAll(prior => prior.Handle != theEvent.Handle) && InterceptsKey(theEvent, responder)
            from stroke in theEvent.Stroke
            where Sent(target.Pane, new InputEvent.Pressed(stroke.Key) { Modifiers = stroke.Modifiers, Repeated = theEvent.IsARepeat })
            select (target.Pane, stroke.Key);
        taken.Iter(held => _struck = _struck.AddOrUpdate(theEvent.KeyCode, held));
        return taken.IsSome;
    }

    private bool Known(Key pane) => _panes.ContainsKey(pane) || Shown.KeyboardOwner == Some(pane);

    internal bool Released(KeyModifiers modifiers, Option<ushort> code = default) {
        HashMap<ushort, (Key Pane, KeyEquivalent Name)> released = _struck.Filter((key, _) => code.ForAll(held => held == key));
        _struck = _struck.RemoveRange(released.Keys);
        released.Iter((_, held) => ignore(Sent(new InputEvent.Released(held.Name) { Modifiers = modifiers, Pane = Some(held.Pane).Filter(Known) })));
        return !released.IsEmpty;
    }

    private NSEvent ModifiersChanged(NSEvent theEvent) {
        _panes.Filter(held => held.View.Window?.WindowNumber == theEvent.WindowNumber).Iter((_, held) => held.View.ModifiersChanged(theEvent.ModifierFlags.KeyModifiers));
        return theEvent;
    }

    private void Deactivated() {
        if (_disposed) return;
        _passed = None;
        ignore(Released(KeyModifiers.None));
        Option<AppKitPaneView> scrolling = _scrolling;
        _scrolling = None;
        scrolling.Iter(static pane => pane.CancelScroll());
        _panes.Iter(static (_, held) => held.View.CancelInput());
        ignore(Staged());
    }

    // --- [SCROLLING]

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

    internal Option<NSResponder> Below(AppKitPaneView pane, NSEvent theEvent) {
        CGPoint windowed = theEvent.Type is NSEventType.KeyDown or NSEventType.KeyUp or NSEventType.FlagsChanged
            ? pane.ConvertPointToView(new CGPoint(pane.Bounds.X + pane.Bounds.Width / 2, pane.Bounds.Y + pane.Bounds.Height / 2), aView: null)
            : theEvent.LocationInWindow;
        return _overlays.Find(held => pane.IsDescendantOf(held.Seat)).Match(
            Some: held => held.Regions.Find(region => Part(region).Contains(region.View.ConvertPointFromView(windowed, aView: null))).Map(static NSResponder (region) => region.View),
            None: () => Optional(_docked.Superview).Filter(_ => pane.IsDescendantOf(_docked)).Map(static NSResponder (view) => view));
    }

    // --- [PACING]

    internal Unit SyncPacing() {
        if (_transactions > 0 && !_disposed) return ignore(_deferredPacing = true);
        _panes.Iter((_, held) => held.View.Drawn.Synchronize(Shown.Animates));
        bool falls = !_disposed && ((Shown.Animates && !_panes.Exists(static (_, held) => held.View.Drawn.HasLink)) || _panes.Exists(static (_, held) => held.View.Drawn is { Stale: true, HasLink: false }));
        Option<AppKitHostView> next = falls ? Some(Staging).Filter(static seat => seat.CanTick) || Seats.Find(static seat => seat.CanTick) : None;
        _pacing.Filter(seat => next != Some(seat)).Iter(static seat => seat.Scheduled(running: false));
        _pacing = next;
        return next.Iter(static seat => seat.Scheduled(running: true));
    }

    private void Tick(double target) {
        if (!Shown.Animates || _disposed || target <= _lastTick) return;
        _lastTick = target;
        ignore(Sent(NodaTime.Duration.FromTimeSpan(_clock.GetElapsedTime(0L)) + NodaTime.Duration.FromSeconds(target - CAAnimation.CurrentMediaTime())));
    }

    internal void Ticked(Key key, AppKitPaneView pane, CAMetalDisplayLinkUpdate update) {
        Tick(update.TargetTimestamp);
        if (_panes.Find(key).Filter(held => ReferenceEquals(held.View, pane) && pane.Drawn is { Stale: true, RasterFallback: false }).ValueUnsafe() is { } held)
            Draw([(held, Some(update.Drawable))]);
        else
            update.Drawable.Dispose();
        ignore(SyncPacing());
    }

    internal Unit Ticked(AppKitHostView seat, double target) {
        if (_disposed || _pacing != Some(seat)) return unit;
        Tick(target);
        Draw(toSeq(_panes.Values).Filter(static held => held.View.Drawn is { Stale: true, HasLink: false }).Map(static held => (held, Option<ICAMetalDrawable>.None)).Strict());
        return SyncPacing();
    }

    // --- [DRAWING]

    private PaneRenderer Painting(PaintDevice device, bool extended)
        => _renderers.Find((device, extended)).IfNone(() => {
            PaneRenderer made = new(device, AppKitPixels.Format(extended).Image, new SKSurfaceProperties(SKPixelGeometry.Unknown));
            HashMap<(PaintDevice Device, bool Extended), PaneRenderer> lost = _renderers.Filter((key, _) =>
                (key.Device, device) is (PaintDevice.Graphite, PaintDevice.Graphite) && key.Device != device);
            lost.Iter(static (_, renderer) => renderer.Dispose());
            _renderers = _renderers.RemoveRange(lost.Keys).Add((device, extended), made);
            return made;
        });

    private void Draw(Seq<(Held Held, Option<ICAMetalDrawable> Drawable)> stale) {
        (Seq<(Held Held, Option<ICAMetalDrawable> Drawable)> raster, Seq<(Held Held, Option<ICAMetalDrawable> Drawable)> gpu) =
            stale.Partition(static candidate => candidate.Held.View.Drawn.RasterFallback);
        raster.Iter(candidate => {
            candidate.Drawable.Iter(static drawable => drawable.Dispose());
            Rastered(candidate.Held.View);
        });
        if (gpu.IsEmpty) return;
        _ = GraphiteDevice.Shared.Match(
            Succ: device => device.Present(gpu.Choose(candidate => candidate.Held.View.Drawn.Prepared(
                device,
                candidate.Drawable,
                extended => Painting(new PaintDevice.Graphite(device.Recorder), extended),
                () => Backdrop(candidate.Held.View, device),
                () => ignore(SyncPacing())).IfFail(error => {
                    Fallback(candidate.Held.View, error);
                    return None;
                })).Strict()),
            Fail: error => gpu.Iter(static candidate => candidate.Drawable.Iter(static drawable => drawable.Dispose())).Return(error))
            .IfFail(error => gpu.Iter(candidate => Fallback(candidate.Held.View, error)));
    }

    private PaneBackdrop Backdrop(AppKitPaneView view, GraphiteDevice device) {
        PaneBackdrop beneath = view.Backdrop(pane =>
            from key in pane.Region
            from held in _underlays.Find(key)
            from region in _covered.Find(covered => covered.Covered.Key == key)
            from origin in Origin(region)
            from picture in held.Behind(pane, origin, new PaintDevice.Graphite(device.Recorder))
            select picture);
        return beneath with { Drawn = shape => Glass(new GlassRequest(shape, beneath.Behind, Scale, device)) };
    }

    private void Fallback(AppKitPaneView pane, Error error) {
        if (!pane.Drawn.EnterRasterFallback()) return;
        _ = HostFaults.Recorded(nameof(Fallback), error, Some(ReportFailure));
        Rastered(pane);
    }

    private void Rastered(AppKitPaneView pane)
        => ignore(HostFaults.Observed(pane.Drawn.PresentRaster(extended => Painting(new PaintDevice.Raster(), extended), pane.Backdrop(static _ => None)),
            nameof(Rastered), Some(ReportFailure)));

    private Fin<NSImage> Pictured(Painting preview) {
        float scale = float.Max(1f, Scale);
        SKSizeI pixels = SKRectI.Ceiling(SKRect.Create(float.Max(1f, preview.Bounds.Width * scale), float.Max(1f, preview.Bounds.Height * scale))).Size;
        using ResourceLease held = preview.Retain();
        using SKSurface? surface = SKSurface.Create(AppKitPixels.Format(preview.Extended, pixels).Image);
        return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, pixels)).Bind(drawn => {
            drawn.Canvas.Scale(scale);
            drawn.Canvas.Translate(-preview.Bounds.Left, -preview.Bounds.Top);
            return Painting(new PaintDevice.Raster(), preview.Extended).Render(drawn.Canvas, preview, PaneBackdrop.Empty).RunSafe().Bind(lease => {
                using (lease)
                    return AppKitPixels.Read(drawn, preview.Extended, image => new NSImage(image, new CGSize(Math.Max(1d, preview.Bounds.Width), Math.Max(1d, preview.Bounds.Height))));
            });
        });
    }

    // --- [CLEANUP]

    private IO<Unit> Released(Held held)
        => (Seq(IO.lift(() => ignore(_scrolling = _scrolling.Filter(pane => !ReferenceEquals(pane, held.View)))), held.View.Released)
            + held.Floated.ToSeq().Bind(static floated => Seq(
                IO.lift(() => Optional(floated.Panel.ParentWindow).Iter(parent => parent.RemoveChildWindow(floated.Panel))),
                IO.lift(floated.Panel.Close),
                IO.lift(() => MainThread.Post(() => {
                    floated.Panel.ContentView = null;
                    floated.Seat.Dispose();
                    floated.Panel.Dispose();
                }))))).RunEvery();

    public void Dispose()
        => ignore(MainThread.Run(() => {
            if (_disposed) return unit;
            _disposed = true;
            (Seq<Held> panes, Seq<Overlay> overlays, Seq<Underlay> underlays, Seq<PaneRenderer> renderers) =
                (toSeq(_panes.Values).Strict(), _overlays, toSeq(_underlays.Values).Strict(), toSeq(_renderers.Values).Strict());
            Shown = Presentation.Empty;
            _answer = static _ => IO.pure(value: false);
            _ = Rested();
            (_panes, _overlays, _covered, _underlays, _renderers, _struck, _ordered) = ([], [], [], [], [], [], []);
            (_scrolling, _staged, _passed, _carried) = (None, None, None, None);
            return HostFaults.Observed((Seq(
                IO.lift(_prefetching.Cancel),
                IO.lift(_prefetching.Dispose),
                IO.lift(SyncPacing),
                IO.lift(() => NSEvent.RemoveMonitor(_monitored)),
                IO.lift(_monitored.Dispose),
                IO.lift(_observing.Dispose),
                IO.lift(_appearing.Dispose))
                + panes.Map(Released)
                + overlays.Bind(static held => Seq(IO.lift(held.Watched.Dispose), IO.lift(held.Seat.RemoveFromSuperview), IO.lift(held.Seat.Dispose)))
                + underlays.Map(static held => IO.lift(held.Dispose))
                + renderers.Map(static renderer => IO.lift(renderer.Dispose))
                + Seq(IO.lift(Dragging.Dispose), IO.lift(Fonts.Dispose), IO.lift(_docked.RemoveFromSuperview), IO.lift(_docked.Dispose)))
                .RunEvery().RunSafe(), nameof(Dispose), Some(ReportFailure));
        }));
}
