using System.ComponentModel;
using System.Runtime.InteropServices;
using AppKit;
using CoreAnimation;
using CoreFoundation;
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
using SkiaSharp;
using UniformTypeIdentifiers;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial class AppKitPaneHost : OverlayHost {
    private sealed record Overlay(NSWindow Window, AppKitHostView Seat, Seq<(CoveredView Covered, NSView View)> Regions, IDisposable Watched);

    private readonly TimeProvider _clock;
    private readonly AppKitHostView _docked;
    private readonly IDisposable _observing;
    private HashMap<(PaintDevice Device, bool Extended), PaneRenderer> _renderers;
    private Seq<NSPanel> _ordered;
    private Seq<(CoveredView Covered, NSView View)> _covered;
    private Seq<Overlay> _overlays;
    private HashMap<NSWindow, Option<NSResponder>> _rested;
    private Option<NSWindow> _carried;
    private Option<NSEvent> _passed;
    private Option<AppKitHostView> _pacing;
    private double _lastTick = double.NegativeInfinity;
    private bool _awaitingStage;

    internal static HostThread Main { get; } = new(static () => NSThread.IsMain, static work => DispatchQueue.MainQueue.DispatchAsync(work));

    public Func<NSEvent, Option<NSResponder>, bool> InterceptsKey { get; init; } = OutsideText;

    public Func<Key, Option<AccessibilityNode>, IO<(NSView View, IO<Unit> Removed)>> Native { get; init; } = static (_, _) => IO.lift(static () => (new NSView(), unitIO));

    public Func<NSView, bool> FillsWindow { get; init; } = static docked => docked.Window is { } window && docked.Equals(window.ContentView);

    public Func<(BackdropShape Shape, Option<(SKImage Picture, SKRect Frame)> Behind, float Scale, GraphiteDevice Device), Option<(SKImage Picture, SKRect Frame)>> Glass { get; init; } = static _ => None;

    public NSView Docked => _docked;

    internal AppKitDragging Dragging { get; } = new();

    internal NSCursor Cursor => Shown.Cursor.Map(
        @default: NSCursor.ArrowCursor, pointer: NSCursor.PointingHandCursor, text: NSCursor.IBeamCursor, crosshair: NSCursor.CrosshairCursor, move: NSCursor.OpenHandCursor,
        grab: NSCursor.OpenHandCursor, grabbing: NSCursor.ClosedHandCursor, columnResize: NSCursor.ColumnResizeCursor, rowResize: NSCursor.RowResizeCursor,
        notAllowed: NSCursor.OperationNotAllowedCursor);

    public AppKitPaneHost(TimeProvider clock) : base(Main) {
        _clock = clock;
        _docked = new AppKitHostView(this);
        _observing = (from styled in use(AppKitAppearance.Watch(IO.lift(Appeared)))
                      from updated in AppKitAppearance.Observing(NSWindow.DidUpdateNotification, notification => Optional(notification.Object as NSWindow)
                          .Filter(window => _covered.Exists(held => window.Equals(held.View.Window) && !Covering(held.Covered.Key).Exists(overlay => overlay.Window.Equals(window))))
                          .Iter(_ => ignore(Restaged())))
                      from resigned in AppKitAppearance.Observing(NSApplication.DidResignActiveNotification, _ => Deactivated())
                      from activated in AppKitAppearance.Observing(NSApplication.DidBecomeActiveNotification, _ => ignore(Restaged()))
                      from monitored in use(IO.lift(Monitor), static monitor => {
                          NSEvent.RemoveMonitor(monitor);
                          monitor.Dispose();
                      })
                      select unit).Retained.Run();
    }

    private Seq<AppKitPaneView> Views => toSeq(Panes.Values).Map(static held => (AppKitPaneView)held);

    private Seq<AppKitPaneView> Ranked => Shown.Panes.Choose(pane => Viewed(pane.Key)).Strict();

    private Option<AppKitPaneView> Viewed(Key pane) => Panes.Find(pane).Map(static held => (AppKitPaneView)held);

    private AppKitHostView Staging => _overlays.Head.Map(static held => held.Seat).IfNone(_docked);

    private Seq<AppKitHostView> Seats => Views.Choose(static view => view.Floated).Map(static floated => floated.Seat) + _overlays.Map(static held => held.Seat) + Seq(_docked);

    private Option<Overlay> Covering(Key region) => _overlays.Find(overlay => overlay.Regions.Exists(held => held.Covered.Key == region));

    private AppKitHostView Seated(AppKitPaneView view)
        => view.Pane.Plane == PanePlane.Above ? view.Pane.Region.Bind(Covering).Map(static overlay => overlay.Seat).IfNone(() => Staging)
            : view.Floated.Map(static floated => floated.Seat).IfNone(_docked);

    public static bool OutsideText(NSEvent _, Option<NSResponder> responder) => responder.ForAll(static held => held is not NSText);

    // --- [STAGE]

    public override IO<HostAppearance> Appearance => IO.lift(() => Main.Run(() => Staging)).Bind(seat => AppKitAppearance.Read(seat, Fonts));

    protected override T Changing<T>(Func<T> change)
        => base.Changing(() => {
            CATransaction.Begin();
            CATransaction.DisableActions = true;
            try {
                return change();
            } finally {
                CATransaction.Commit();
            }
        });

    internal Unit Moved() => Restaged();

    protected override Unit Restaged() => Deferred(Queue);

    private void Queue() {
        if (_awaitingStage) return;
        _awaitingStage = true;
        Main.Post(() => {
            _awaitingStage = false;
            if (!Disposed)
                _ = Changing(() => _covered.Exists(held => Optional(held.View.Window) != Covering(held.Covered.Key).Map(static overlay => overlay.Window)) ? Regrouped() : Placed());
        });
    }

    protected override Fin<Unit> Covered(Seq<CoveredView> views) {
        _covered = views.Choose(static covered => Optional(Runtime.GetNSObject<NSView>(covered.View)).Map(view => (covered, view))).Strict();
        return Regrouped();
    }

    private Unit Regrouped() {
        Seq<Overlay> prior = _overlays;
        _overlays = toSeq(_covered.Choose(static held => Optional(held.View.Window).Map(window => (Window: window, Region: held))).GroupBy(static held => held.Window)).Map(group => {
            Seq<(CoveredView Covered, NSView View)> regions = toSeq(group.Select(static held => held.Region)).Strict();
            Option<Overlay> previous = prior.Find(held => held.Window.Equals(group.Key));
            return previous.Filter(held => held.Regions == regions).IfNone(() => new Overlay(
                group.Key, previous.Map(static held => held.Seat).IfNone(() => new AppKitHostView(this)), regions, Watched(group.Key, regions)));
        }).Strict();
        prior.Filter(held => !_overlays.Exists(next => ReferenceEquals(next, held))).Iter(static held => held.Watched.Dispose());
        _overlays.Iter(static held => Optional(held.Window.ContentView).Filter(content => !toSeq(content.Subviews).Last.Exists(top => ReferenceEquals(top, held.Seat)))
            .Iter(content => content.AddSubview(held.Seat)));
        Stacked();
        prior.Filter(held => !_overlays.Exists(next => ReferenceEquals(next.Seat, held.Seat))).Iter(static gone => {
            gone.Seat.RemoveFromSuperview();
            gone.Seat.Dispose();
        });
        return Placed();
    }

    private IDisposable Watched(NSWindow window, Seq<(CoveredView Covered, NSView View)> regions) {
        regions.Iter(static region => (region.View.PostsFrameChangedNotifications, region.View.PostsBoundsChangedNotifications) = (true, true));
        return (regions.Bind(static region => Seq<(NSString Name, NSObject Sender)>((NSView.FrameChangedNotification, region.View), (NSView.BoundsChangedNotification, region.View)))
                + Seq<(NSString Name, NSObject Sender)>((NSWindow.DidMoveNotification, window), (NSWindow.DidResizeNotification, window)))
            .Traverse(row => AppKitAppearance.Observing(row.Name, _ => Restaged(), row.Sender)).As().Retained.Run();
    }

    private Unit Placed() {
        _overlays.Iter(static held => Optional(held.Seat.Superview).Iter(content => held.Seat.Frame = held.Regions
            .Filter(static region => region.View.Window is not null)
            .Map(region => content.ConvertRectFromView(Part(region), region.View))
            .Fold(CGRect.Empty, static (union, frame) => union.IsEmpty ? frame : CGRect.Union(union, frame))));
        Views.Iter(view => ignore(Laid(view)));
        Focused(asked: false);
        _ = Staged();
        return Pace();
    }

    [Description("Draws all panes anew where the look of a seat they are measured on changed. A window opened for one pane has the look of the others")]
    internal Unit Appeared(AppKitHostView seat) => ReferenceEquals(seat, _docked) || _overlays.Exists(held => ReferenceEquals(held.Seat, seat)) ? Appeared() : unit;

    private Unit Appeared() => Deferred(Restyle);

    private void Restyle() {
        _ = Changing(() => {
            Views.Iter(static view => view.Restyle());
            Stacked();
            return Restyled();
        });
        Paced();
    }

    protected override float Scale => (float)(Optional(Staging.Window).Map(static window => window.BackingScaleFactor) || Optional(NSScreen.MainScreen).Map(static screen => screen.BackingScaleFactor)).IfNone(1);

    protected override Stage Measured() {
        AppKitHostView staging = Staging;
        SKRect area = staging.Bounds.Skia;
        bool floats = _docked.Window is { } own && !own.Equals(staging.Window);
        return new Stage(SKRect.Create(area.Size), Scale) {
            Panel = (_docked.Window, _docked.IsHiddenOrHasHiddenAncestor, _docked.Bounds.IsEmpty) switch {
                (null, _, _) or (_, true, _) or (_, _, true) => None,
                (_, false, false) when ReferenceEquals(_docked, staging) => Some((UnitPoint.Center, area)),
                (_, false, false) => Across(_docked, _docked.Bounds, staging).Map(static held => held.Skia).Bind(frame =>
                    Layout.Stage.Edged(area, frame) || Some((Edge: UnitPoint.Center, Frame: frame)).Filter(_ => floats)),
            },
            PanelFloats = floats,
            Regions = _overlays.Bind(overlay => overlay.Regions.Choose(region => Across(region.View, Part(region), staging).Map(frame => new StageRegion(region.Covered.Key, frame.Skia) {
                Occupied = Shared(region, region.Covered.Occupied),
                Subjects = Shared(region, region.Covered.Subjects),
                Beneath = Tones(region.Covered.Key),
                Window = Some(overlay.Seat).Filter(seat => !ReferenceEquals(seat, staging)).Bind(seat => Across(seat, seat.Bounds, staging)).Map(static held => held.Skia),
            }))).Strict(),
            Window = FillsWindow(_docked),
            Phase = Seats.Map(static seat => seat.Phase).Fold(StagePhase.Hidden, static (activity, next) =>
                next == StagePhase.Active || activity == StagePhase.Hidden ? next : activity),
        };

        Seq<SKRect> Shared((CoveredView Covered, NSView View) region, Seq<SKRect> areas)
            => areas.Choose(held => Across(region.View, Inner(region.View, held), staging)).Map(static held => held.Skia).Strict();
    }

    protected override Option<SKPoint> Origin(Key region)
        => _covered.Find(held => held.Covered.Key == region).Bind(held => Across(held.View, held.View.Bounds, Staging)).Map(static frame => frame.Skia.Location);

    private static CGRect Part((CoveredView Covered, NSView View) region) => region.Covered.Part.Map(part => Inner(region.View, part)).IfNone(region.View.Bounds);

    private static CGRect Inner(NSView view, SKRect area)
        => new(view.Bounds.X + area.Left, view.IsFlipped ? view.Bounds.Y + area.Top : view.Bounds.Bottom - area.Bottom, area.Width, area.Height);

    private static Option<CGRect> Across(NSView origin, CGRect rect, NSView destination)
        => from source in Optional(origin.Window)
           from target in Optional(destination.Window)
           select source.Equals(target)
               ? destination.ConvertRectFromView(rect, origin)
               : destination.ConvertRectFromView(target.ConvertRectFromScreen(source.ConvertRectToScreen(origin.ConvertRectToView(rect, aView: null))), aView: null);

    // --- [PANES]

    protected override IO<IPaneView> Opened(PresentedPane pane)
        => IO.lift(IPaneView () => new AppKitPaneView(this, pane) {
            Floated = Some(pane).Filter(static held => held.Plane == PanePlane.Window).Map(_ => {
                AppKitHostView seat = new(this);
                NSPanel panel = new(CGRect.Empty, NSWindowStyle.NonactivatingPanel, NSBackingStore.Buffered, deferCreation: true) {
                    IsOpaque = false,
                    BackgroundColor = NSColor.Clear,
                    HasShadow = false,
                    ContentView = seat,
                };
                panel.ReleaseWhenClosed(value: false);
                return (panel, seat);
            }),
        });

    internal bool Pictured(AppKitPaneView view) => Pictured(view.Pane);

    internal Unit Laid(AppKitPaneView view) {
        AppKitHostView staging = Staging;
        view.Floated.Iter(floated => staging.Screened(Framed(view.Reach)).Filter(screen => screen != floated.Panel.Frame).Iter(screen => floated.Panel.SetFrame(screen, display: true)));
        return (from seat in Optional(view.Superview)
                from window in Optional(seat.Window)
                select view.Laid(seat, local => Across(staging, Framed(local).Native, seat), (float)window.BackingScaleFactor)).IfNone(unit);

        SKRect Framed(SKRect local) => SKRect.Create(view.Pane.Staged(local.Location), local.Size);
    }

    internal void Restack() => Stacked();

    protected override void Stacked() {
        Rest();
        ILookup<AppKitHostView, AppKitPaneView> seated = Ranked.ToLookup(Seated);
        Seats.Iter(seat => seat.Stack(toSeq(seated[seat]).Strict()));
    }

    protected override void Pointed() => Cursor.Set();

    // --- [KEYBOARD_FOCUS]

    private Option<(AppKitPaneView View, NSWindow Window)> KeyboardTarget
        => from view in Shown.KeyboardOwner.Bind(Viewed)
           let seat = Seated(view)
           where view.Pane.Visible && !seat.IsHiddenOrHasHiddenAncestor
           from window in Optional(seat.Window)
           select (view, window);

    private bool OwnsPlacedResponder(NSResponder responder) => Views.Exists(view => view.OwnsPlacedResponder(responder));

    private void Rest() {
        Option<NSWindow> owner = KeyboardTarget.Map(static held => held.Window);
        HashMap<NSWindow, Option<NSResponder>> released = _rested.Filter((window, _) => !owner.Exists(window.Equals));
        _rested = _rested.RemoveRange(released.Keys);
        released.Iter(static (window, prior) => {
            if (window.FirstResponder is AppKitPaneView)
                _ = window.MakeFirstResponder(prior.Filter(responder => responder is not NSView view || window.Equals(view.Window)).ValueUnsafe());
        });
        if (owner.IsSome) return;
        Option<NSWindow> carried = _carried;
        _carried = None;
        carried.Filter(window => window.IsKeyWindow && !window.Equals(Staging.Window)).Iter(_ => Staging.Window?.MakeKeyWindow());
    }

    private void Carry(NSWindow next)
        => Optional(NSApplication.SharedApplication.KeyWindow)
            .Filter(prior => !prior.Equals(next) && next.CanBecomeKeyWindow && Seats.Exists(seat => prior.Equals(seat.Window)))
            .Iter(_ => {
                _carried = next;
                next.MakeKeyWindow();
            });

    protected override void Focused(bool asked) {
        Optional(Staging.Window).Iter(parent => {
            Seq<NSPanel> panels = Ranked.Choose(static view => view.Floated).Map(static floated => floated.Panel).Strict();
            panels.Filter(panel => !parent.Equals(panel.ParentWindow)).Iter(panel => {
                Optional(panel.ParentWindow).Iter(prior => prior.RemoveChildWindow(panel));
                parent.AddChildWindow(panel, NSWindowOrderingMode.Above);
            });
            if (panels != _ordered)
                panels.Zip(panels.Tail, static (below, above) => (Below: below, Above: above)).Iter(static pair => pair.Above.OrderWindow(NSWindowOrderingMode.Above, pair.Below.WindowNumber));
            _ordered = panels;
        });
        Rest();
        KeyboardTarget.Iter(target => {
            if (asked) Carry(target.Window);
            NSResponder? responder = target.Window.FirstResponder;
            if (Equals(responder, target.View) || (Shown.Entering.IsNone && responder is { } active && target.View.OwnsPlacedResponder(active))) return;
            bool installed = _rested.ContainsKey(target.Window);
            if (!asked && installed) return;
            Option<NSResponder> prior = Optional(responder).Filter(current => current is not (AppKitPaneView or AppKitHostView or NSWindow) && !OwnsPlacedResponder(current));
            if (target.Window.MakeFirstResponder(target.View) && (!installed || prior.IsSome)) _rested = _rested.AddOrUpdate(target.Window, prior);
        });
    }

    internal void Unfocused(AppKitPaneView view)
        => Main.Post(() => {
            if (Shown.KeyboardOwner.Bind(Viewed).Exists(owner => ReferenceEquals(owner, view))
                && view.Window is { FirstResponder: var responder } && !Equals(responder, view) && (responder is null || !view.OwnsPlacedResponder(responder)))
                _ = Sent(view.Pane.Key, new InputEvent.Unfocused());
        });

    private Option<Key> Entry => Ranked.Find(static view => view.Pane is { Visible: true } pane && pane.Plane == PanePlane.Docked && view.Focusable).Map(static view => view.Pane.Key);

    internal bool Enterable(AppKitHostView seat) => !Disposed && ReferenceEquals(seat, _docked) && Shown.KeyboardOwner.IsNone && Entry.IsSome;

    internal void Entered(AppKitHostView seat, KeyModifiers shift)
        => Main.Post(() => {
            if (seat.Window is { } window && Equals(window.FirstResponder, seat) && Enterable(seat)
                && !Entry.Exists(key => Sent(key, new InputEvent.Pressed(ConsoleKey.Tab) { Modifiers = shift })))
                Passed(window, shift);
        });

    internal bool Left(AppKitPaneView view, NSEvent theEvent)
        => !Disposed && _docked.Window is { } window && window.Equals(view.Window) && theEvent.Tabbed.Exists(shift => {
            NSResponder? prior = window.FirstResponder;
            Passed(window, shift);
            return !Equals(window.FirstResponder, prior);
        });

    private void Passed(NSWindow window, KeyModifiers shift) {
        if (shift is KeyModifiers.None) window.SelectKeyViewFollowingView(_docked);
        else window.SelectKeyViewPrecedingView(_docked);
    }

    // --- [REQUESTS]

    protected override Fin<Unit> Requested(HostRequest request)
        => request switch {
            HostRequest.Drag drag => Viewed(drag.Pane).Match(Some: view => view.Drag(drag, () => drag.Preview.Traverse(Previewed).As()), None: () => Dragged(drag)),
            HostRequest.Copy copy => AppKitPasteboard.Copy(copy.Transfer),
            HostRequest.Paste paste => AppKitPasteboard.Read(NSPasteboard.GeneralPasteboard).Map(paste.Answer).IfNone(unitIO).RunSafe(),
            HostRequest.Browse browse => Browsed(Viewed(browse.Pane).Bind(static view => Optional(view.Window)) || Optional(Staging.Window), browse),
            HostRequest.Announce announce => AppKitAccessibilityTree.Announced(announce.Text, announce.Live, Staging),
            HostRequest.Haptic haptic => Optional(NSHapticFeedbackManager.DefaultPerformer).Iter(performer => performer.PerformFeedback(
                haptic.AtLimit ? NSHapticFeedbackPattern.LevelChange : NSHapticFeedbackPattern.Alignment, NSHapticFeedbackPerformanceTime.Now)),
        };

    private Fin<Unit> Dragged(HostRequest.Drag asked)
        => from dragged in Optional(NSApplication.SharedApplication.CurrentEvent)
               .Filter(static current => current.Type is NSEventType.LeftMouseDown or NSEventType.LeftMouseDragged).ToFin(Fault.Of(SkiaReason.Missing, asked.Pane))
           let seat = Seats.Find(held => dragged.Window is { } window && window.Equals(held.Window)).IfNone(() => Staging)
           from at in Across(Staging, new CGRect(asked.At.X, asked.At.Y, 1, 1), seat).ToFin(Fault.Of(SkiaReason.Missing, asked.Pane))
           from picture in asked.Preview.Traverse(Previewed).As()
           from begun in Dragging.Begun(seat, dragged, asked with { At = at.Skia.Location }, picture)
           select begun;

    private Unit Browsed(Option<NSWindow> over, HostRequest.Browse asked) {
        NSSavePanel panel = asked.Rules.Choice.Switch(
            open: static () => Open(folders: false),
            save: static () => NSSavePanel.SavePanel,
            folder: static () => Open(folders: true));
        Seq<UTType> types = asked.Rules.Kinds.Bind(static kind => kind.Extensions).Choose(static extension => Optional(UTType.CreateFromExtension(extension))).Strict();
        types.Head.Iter(_ => panel.AllowedContentTypes = [.. types]);
        asked.Current.Iter(current => {
            panel.DirectoryUrl = NSUrl.FromFilename(Path.GetDirectoryName(current) ?? current);
            panel.NameFieldStringValue = Path.GetFileName(current);
        });
        return over.Match(
            Some: window => panel.BeginSheet(window, result => {
                using (panel)
                    Optional(panel.Url?.Path).Filter(_ => (long)result is (long)NSModalResponse.OK).Iter(path => ignore(Observed(asked.Answer(path).RunSafe(), nameof(HostRequest.Browse))));
            }),
            None: panel.Dispose);

        static NSSavePanel Open(bool folders) {
            NSOpenPanel chooser = NSOpenPanel.OpenPanel;
            chooser.CanChooseFiles = !folders;
            chooser.CanChooseDirectories = folders;
            return chooser;
        }
    }

    // --- [KEYS]

    [LibraryImport(Constants.ObjectiveCLibrary, EntryPoint = "objc_msgSend")]
    private static unsafe partial nint AddMonitor(nint receiver, nint selector, NSEventMask mask, BlockLiteral* handler);

    private unsafe Fin<NSObject> Monitor() {
        delegate* unmanaged<nint, nint, nint> invoke = &Filtered;
        Func<NSEvent, Option<NSEvent>> filter = Monitored;
        using BlockLiteral handler = new(invoke, filter, "@@?@");
        nint monitor = AddMonitor(Class.GetHandle(nameof(NSEvent)), Selector.GetHandle("addLocalMonitorForEventsMatchingMask:handler:"),
            NSEventMask.KeyDown | NSEventMask.KeyUp | NSEventMask.FlagsChanged, &handler);
        return Optional(Runtime.GetNSObject<NSObject>(monitor)).ToFin(Fault.Of(SkiaReason.Refused, nameof(Monitored)));
    }

    [UnmanagedCallersOnly]
    private static nint Filtered(nint block, nint raised)
        => HostFaults.Observed(Try.lift(() => Runtime.GetNSObject<NSEvent>(raised) is { } input
            ? BlockLiteral.GetTarget<Func<NSEvent, Option<NSEvent>>>(block)(input).Map(static next => (nint)next.Handle).IfNone(0)
            : raised).Run(), nameof(Monitored), None).IfFail(raised);

    internal bool Sent(Key pane, InputEvent input) => Sent(input with { Pane = pane });

    private Option<NSEvent> Monitored(NSEvent monitored) {
        if (Disposed) return monitored;
        _passed = None;
        return monitored.Type switch {
            NSEventType.KeyDown when monitored.Window?.FirstResponder is { } responder && OwnsPlacedResponder(responder) => monitored,
            NSEventType.KeyDown when Shown.Entering.IsSome && monitored.Window?.FirstResponder is AppKitPaneView => monitored,
            NSEventType.KeyDown when Struck(monitored) => None,
            NSEventType.KeyDown => ignore(_passed = monitored).Return(monitored),
            NSEventType.KeyUp when Released(monitored) => None,
            NSEventType.FlagsChanged => Views.Filter(view => view.Window?.WindowNumber == monitored.WindowNumber)
                .Iter(view => view.ModifiersChanged(monitored.ModifierFlags.KeyModifiers)).Return(monitored),
            _ => monitored,
        };
    }

    internal bool Struck(NSEvent theEvent, Option<AppKitHostView> seat = default) {
        if (Disposed) return false;
        Option<NSWindow> window = Optional(theEvent.Window) || seat.Bind(static view => Optional(view.Window)).Filter(held => held.WindowNumber == theEvent.WindowNumber);
        Option<NSResponder> responder = window.Bind(static held => Optional(held.FirstResponder));
        Seq<AppKitPaneView> seated = Ranked.Rev().Filter(view => window.Exists(windowed => windowed.Equals(view.Window))).Strict();
        return !responder.Exists(OwnsPlacedResponder)
            && (from target in (Holder(theEvent.KeyCode) || Shown.KeyboardOwner.Filter(key => !Panes.ContainsKey(key)))
                        .Bind(key => (Viewed(key).Map(Seated) || seat || Seats.Find(view => window.Exists(windowed => windowed.Equals(view.Window)))).Map(owner => (Pane: key, Seat: owner)))
                    || (seated.Find(view => Shown.KeyboardOwner == Some(view.Pane.Key)) || seated.Find(static view => view.CanDisplay) || seated.Head)
                        .Map(view => (Pane: view.Pane.Key, Seat: Seated(view)))
                where seat.ForAll(view => ReferenceEquals(view, target.Seat)) && window.Exists(windowed => windowed.Equals(target.Seat.Window))
                    && _passed.ForAll(prior => prior.Handle != theEvent.Handle) && InterceptsKey(theEvent, responder)
                from stroke in theEvent.Stroke
                select Struck((int)theEvent.KeyCode, target.Pane, stroke, theEvent.IsARepeat)).IfNone(noneValue: false);
    }

    internal bool Released(NSEvent theEvent) => Released(theEvent.ModifierFlags.KeyModifiers, (int)theEvent.KeyCode);

    private void Deactivated() {
        _passed = None;
        _ = Released(KeyModifiers.None);
        Views.Iter(static view => view.CancelInput());
        _ = Restaged();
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

    protected override void Paced() => Pace();

    internal Unit Pace() => Deferred(Synchronize);

    private void Synchronize() {
        Seq<AppKitPaneLayer> drawn = Views.Map(static view => view.Drawn).Strict();
        drawn.Iter(layer => layer.Synchronize(Shown.Animates));
        bool falls = !Disposed && ((Shown.Animates && !drawn.Exists(static layer => layer.HasLink)) || drawn.Exists(static layer => layer is { Stale: true, HasLink: false }));
        Option<AppKitHostView> next = falls ? Some(Staging).Filter(static seat => seat.CanTick) || Seats.Find(static seat => seat.CanTick) : None;
        _pacing.Filter(seat => next != Some(seat)).Iter(static seat => seat.Scheduled(running: false));
        _pacing = next;
        next.Iter(static seat => seat.Scheduled(running: true));
    }

    private void Tick(double target) {
        if (!Shown.Animates || Disposed || target <= _lastTick) return;
        _lastTick = target;
        _ = Sent(NodaTime.Duration.FromTimeSpan(_clock.GetElapsedTime(0L)) + NodaTime.Duration.FromSeconds(target - CAAnimation.CurrentMediaTime()));
    }

    internal void Ticked(AppKitPaneView view, CAMetalDisplayLinkUpdate update) {
        Tick(update.TargetTimestamp);
        if (view.Drawn is { Stale: true, RasterFallback: false }) Draw([(view, Some(update.Drawable))]);
        else update.Drawable.Dispose();
        _ = Pace();
    }

    internal void Ticked(AppKitHostView seat, double target) {
        if (Disposed || _pacing != Some(seat)) return;
        Tick(target);
        Draw(Views.Filter(static view => view.Drawn is { Stale: true, HasLink: false }).Map(static view => (view, Option<ICAMetalDrawable>.None)).Strict());
        _ = Pace();
    }

    // --- [DRAWING]

    internal Option<PaneRenderer> Renderer(AppKitPaneView view)
        => view.Drawn.RasterFallback ? Renderer(new PaintDevice.Raster(), view.Pane.Painting.Extended)
            : GraphiteDevice.Shared.ToOption().Map(device => Renderer(new PaintDevice.Graphite(device.Recorder), view.Pane.Painting.Extended));

    private PaneRenderer Renderer(PaintDevice device, bool extended)
        => _renderers.Find((device, extended)).IfNone(() => {
            PaneRenderer made = new(device, AppKitPixels.Format(extended).Image, new SKSurfaceProperties(SKPixelGeometry.Unknown));
            HashMap<(PaintDevice Device, bool Extended), PaneRenderer> lost = _renderers.Filter((key, _) =>
                (key.Device, device) is (PaintDevice.Graphite, PaintDevice.Graphite) && key.Device != device);
            lost.Iter(static (_, renderer) => renderer.Dispose());
            _renderers = _renderers.RemoveRange(lost.Keys).Add((device, extended), made);
            return made;
        });

    private void Draw(Seq<(AppKitPaneView View, Option<ICAMetalDrawable> Drawable)> stale) {
        (Seq<(AppKitPaneView View, Option<ICAMetalDrawable> Drawable)> raster, Seq<(AppKitPaneView View, Option<ICAMetalDrawable> Drawable)> gpu) =
            stale.Partition(static candidate => candidate.View.Drawn.RasterFallback);
        raster.Iter(candidate => {
            candidate.Drawable.Iter(static drawable => drawable.Dispose());
            Rastered(candidate.View);
        });
        if (gpu.IsEmpty) return;
        _ = GraphiteDevice.Shared.Match(
            Succ: device => device.Present(gpu.Choose(candidate => candidate.View.Drawn.Prepared(
                device,
                candidate.Drawable,
                extended => Renderer(new PaintDevice.Graphite(device.Recorder), extended),
                () => Backdrop(candidate.View, device),
                () => ignore(Pace())).IfFail(error => {
                    Fallback(candidate.View, error);
                    return None;
                })).Strict()),
            Fail: error => gpu.Iter(static candidate => candidate.Drawable.Iter(static drawable => drawable.Dispose())).Return(error))
            .IfFail(error => gpu.Iter(candidate => Fallback(candidate.View, error)));
    }

    private PaneBackdrop Backdrop(AppKitPaneView view, GraphiteDevice device) {
        Option<(SKImage Picture, SKRect Frame)> behind = view.Glass.IsEmpty ? Behind(view.Pane, new PaintDevice.Graphite(device.Recorder)) : None;
        return new() { Native = !view.Glass.IsEmpty, Behind = behind, Drawn = shape => Glass((shape, behind, Scale, device)) };
    }

    private void Fallback(AppKitPaneView view, Error error) {
        if (!view.Drawn.EnterRasterFallback()) return;
        _ = Observed(error);
        Rastered(view);
    }

    private void Rastered(AppKitPaneView view)
        => ignore(Observed(view.Drawn.PresentRaster(extended => Renderer(new PaintDevice.Raster(), extended), new PaneBackdrop { Native = !view.Glass.IsEmpty })));

    private Fin<NSImage> Previewed(Painting preview) {
        float scale = float.Max(1f, Scale);
        SKSizeI pixels = SKRectI.Ceiling(SKRect.Create(float.Max(1f, preview.Bounds.Width * scale), float.Max(1f, preview.Bounds.Height * scale))).Size;
        using ResourceLease held = preview.Retain();
        using SKSurface? surface = SKSurface.Create(AppKitPixels.Format(preview.Extended, pixels).Image);
        return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, pixels)).Bind(drawn => {
            drawn.Canvas.Scale(scale);
            drawn.Canvas.Translate(-preview.Bounds.Left, -preview.Bounds.Top);
            return Renderer(new PaintDevice.Raster(), preview.Extended).Render(drawn.Canvas, preview, PaneBackdrop.Empty).RunSafe().Bind(lease => {
                using (lease)
                    return AppKitPixels.Read(drawn, preview.Extended, image => new NSImage(image, new CGSize(Math.Max(1d, preview.Bounds.Width), Math.Max(1d, preview.Bounds.Height))));
            });
        });
    }

    // --- [CLEANUP]

    protected override Seq<IO<Unit>> Ended
        => Seq(IO.lift(Synchronize), IO.lift(_observing.Dispose))
            + _overlays.Bind(static held => Seq(IO.lift(held.Watched.Dispose), IO.lift(held.Seat.RemoveFromSuperview), IO.lift(held.Seat.Dispose)))
            + toSeq(_renderers.Values).Map(static renderer => IO.lift(renderer.Dispose))
            + Seq(IO.lift(Dragging.Dispose), IO.lift(_docked.RemoveFromSuperview), IO.lift(_docked.Dispose));
}
