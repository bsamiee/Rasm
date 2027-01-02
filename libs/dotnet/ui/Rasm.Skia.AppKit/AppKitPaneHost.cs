using System.Runtime.InteropServices;
using AppKit;
using CoreAnimation;
using CoreFoundation;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Editing.Properties;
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

    private static readonly PaintDevice.Raster s_raster = new();
    private static readonly SKSurfaceProperties s_properties = new(SKPixelGeometry.Unknown);

    internal static HostThread Main { get; } = new(static () => NSThread.IsMain, static work => DispatchQueue.MainQueue.DispatchAsync(work));

    private readonly TimeProvider _clock;
    private readonly AppKitHostView _docked;
    private readonly IDisposable _observing;
    private HashMap<(Option<GraphiteDevice> Device, bool Extended), (PaneRenderer Painter, IDisposable Owner)> _renderers;
    private Seq<NSPanel> _ordered;
    private Seq<(CoveredView Covered, NSView View)> _covered;
    private Seq<Overlay> _overlays;
    private HashMap<Key, (NSView View, Overlay Overlay)> _regions;
    private Option<(NSWindow Window, Option<NSResponder> Prior)> _rested;
    private Option<NSWindow> _carried;
    private Option<NSEvent> _passed;
    private HashSet<NSSavePanel> _sheets;
    private Option<AppKitHostView> _pacing;
    private double _lastTick = double.NegativeInfinity;
    private bool _awaitingStage;

    public Func<NSEvent, Option<NSResponder>, bool> InterceptsKey { get; init; } = OutsideText;
    public Func<Key, Option<AccessibilityNode>, IO<(NSView View, IO<Unit> Removed)>> Native { get; init; }
        = static (_, _) => IO.lift(static () => new NSView()).Map(static view => (view, IO.lift(view.Dispose)));
    public Func<BackdropShape, (NSVisualEffectMaterial Material, NSVisualEffectState State)> Blur { get; init; }
        = static _ => (NSVisualEffectMaterial.Popover, NSVisualEffectState.Active);
    public RenderCachePolicy Cache { get; init; } = RenderCachePolicy.Default;
    public InputAction DeepClick { get; init; } = InputAction.ShowMenu;
    public Func<NSView, bool> FillsWindow { get; init; } = static docked => docked.Window is { } window && docked.Equals(window.ContentView);
    public Func<(BackdropShape Shape, Option<(SKImage Picture, SKRect Frame)> Behind, float Scale, GraphiteDevice Device), Option<(SKImage Picture, SKRect Frame)>> Glass { get; init; } = static _ => None;
    internal AppKitDragging Dragging { get; } = new();

    public AppKitPaneHost(TimeProvider clock) : base(Main) {
        _clock = clock;
        _docked = new AppKitHostView(this);
        _observing = (from styled in use(AppKitAppearance.Watch(IO.lift(Appeared)))
                      from updated in AppKitAppearance.Observing(NSWindow.DidUpdateNotification, notification => Optional(notification.Object as NSWindow)
                          .Filter(window => _covered.Exists(held => window.Equals(held.View.Window) && !_regions.Find(held.Covered.Key).Exists(region => window.Equals(region.Overlay.Window))))
                          .Iter(_ => ignore(Restaged())))
                      from resigned in AppKitAppearance.Observing(NSApplication.DidResignActiveNotification, _ => Deactivated())
                      from activated in AppKitAppearance.Observing(NSApplication.DidBecomeActiveNotification, _ => ignore(Restaged()))
                      from monitored in use(IO.lift(Monitor), static monitor => {
                          NSEvent.RemoveMonitor(monitor);
                          monitor.Dispose();
                      })
                      select unit).Retained.Run();
    }

    public NSView Docked => _docked;
    private Seq<AppKitPaneView> Views => toSeq(Panes.Values).Map(static held => (AppKitPaneView)held);
    private Seq<AppKitPaneView> Ranked => Shown.Panes.Choose(pane => Viewed(pane.Key)).Strict();
    private AppKitHostView Staging => _overlays.Head.Map(static held => held.Seat).IfNone(_docked);
    private Seq<AppKitHostView> Seats => Views.Choose(static view => view.Floated).Map(static floated => floated.Seat) + _overlays.Map(static held => held.Seat) + Seq(_docked);

    internal NSCursor Cursor => Shown.Cursor.Switch(
        @default: static () => NSCursor.ArrowCursor, pointer: static () => NSCursor.PointingHandCursor, text: static () => NSCursor.IBeamCursor,
        crosshair: static () => NSCursor.CrosshairCursor, move: static () => NSCursor.OpenHandCursor, grab: static () => NSCursor.OpenHandCursor,
        grabbing: static () => NSCursor.ClosedHandCursor, columnResize: static () => NSCursor.ColumnResizeCursor, rowResize: static () => NSCursor.RowResizeCursor,
        notAllowed: static () => NSCursor.OperationNotAllowedCursor);

    private Option<(AppKitPaneView View, NSWindow Window)> KeyboardTarget
        => from view in Shown.KeyboardOwner.Bind(Viewed)
           let seat = Seated(view)
           where view.Pane.Visible && !seat.IsHiddenOrHasHiddenAncestor
           from window in Optional(seat.Window)
           select (view, window);

    public static bool OutsideText(NSEvent _, Option<NSResponder> responder) => responder.ForAll(static held => held is not NSText);

    private Option<AppKitPaneView> Viewed(Key pane) => Panes.Find(pane).Map(static held => (AppKitPaneView)held);
    private bool OwnsPlacedResponder(NSResponder responder) => Views.Exists(view => view.OwnsPlacedResponder(responder));

    private AppKitHostView Seated(AppKitPaneView view)
        => view.Pane.Plane == PanePlane.Above ? view.Pane.Region.Bind(_regions.Find).Map(static region => region.Overlay.Seat).IfNone(() => Staging)
            : view.Floated.Map(static floated => floated.Seat).IfNone(_docked);

    private void Rest() {
        Option<NSWindow> owner = KeyboardTarget.Map(static held => held.Window);
        _rested.Filter(held => !owner.Exists(held.Window.Equals)).Iter(held => {
            _rested = None;
            if (held.Window.FirstResponder is AppKitPaneView)
                _ = held.Window.MakeFirstResponder(held.Prior.Filter(responder => responder is not NSView view || held.Window.Equals(view.Window)).ValueUnsafe());
        });
        if (owner.IsSome) return;
        Option<NSWindow> carried = _carried;
        _carried = None;
        carried.Filter(window => window.IsKeyWindow && !window.Equals(Staging.Window)).Iter(_ => Staging.Window?.MakeKeyWindow());
    }

    // --- [STAGE]

    public override IO<HostAppearance> Appearance => IO.lift(() => Main.Run(() => Staging)).Bind(seat => AppKitAppearance.Read(seat, Fonts));
    internal float ScaleOf(NSView view) => (float)((view.Window ?? Staging.Window)?.BackingScaleFactor ?? NSScreen.MainScreen?.BackingScaleFactor ?? 1);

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

    protected override Fin<Unit> Covered(Seq<CoveredView> views) {
        _covered = views.Choose(static covered => Optional(Runtime.GetNSObject<NSView>(covered.View)).Map(view => (covered, view))).Strict();
        return Regrouped();
    }

    protected override Stage Measured() {
        AppKitHostView staging = Staging;
        SKRect area = staging.Bounds.Skia;
        bool floats = _docked.Window is { } own && !own.Equals(staging.Window);
        return new Stage(SKRect.Create(area.Size), ScaleOf(staging)) {
            Panel = (_docked.Window, _docked.IsHiddenOrHasHiddenAncestor, _docked.Bounds.IsEmpty) switch {
                (null, _, _) or (_, true, _) or (_, _, true) => None,
                (_, false, false) when ReferenceEquals(_docked, staging) => Some((UnitPoint.Center, area)),
                (_, false, false) => Across(_docked, _docked.Bounds, staging).Map(static held => held.Skia).Bind(frame =>
                    Layout.Stage.Edged(area, frame) || Some((Edge: UnitPoint.Center, Frame: frame)).Filter(_ => floats)),
            },
            PanelFloats = floats,
            Regions = _overlays.Bind(Regions).Strict(),
            Window = FillsWindow(_docked),
            Phase = Seats.Map(static seat => seat.Phase).Fold(StagePhase.Hidden, static (activity, next) =>
                next == StagePhase.Active || activity == StagePhase.Hidden ? next : activity),
        };

        Seq<StageRegion> Regions(Overlay overlay) {
            Option<SKRect> window = ReferenceEquals(overlay.Seat, staging) ? None : Across(overlay.Seat, overlay.Seat.Bounds, staging).Map(static held => held.Skia);
            return overlay.Regions.Choose(region => Across(region.View, Part(region), staging).Map(frame => new StageRegion(region.Covered.Key, frame.Skia) {
                Occupied = Shared(region.View, region.Covered.Occupied),
                Subjects = Shared(region.View, region.Covered.Subjects),
                Beneath = Tones(region.Covered.Key),
                Window = window,
            }));
        }

        Seq<SKRect> Shared(NSView view, Seq<SKRect> areas) => areas.Choose(held => Across(view, Inner(view, held), staging)).Map(static held => held.Skia).Strict();
    }

    protected override Option<SKPoint> Origin(Key region)
        => _regions.Find(region).Bind(held => Across(held.View, held.View.Bounds, Staging)).Map(static frame => frame.Skia.Location);

    internal Unit Appeared(AppKitHostView seat) => ReferenceEquals(seat, _docked) || _overlays.Exists(held => ReferenceEquals(held.Seat, seat)) ? Appeared() : unit;
    private Unit Appeared() => Deferred(Restyle);

    private void Queue() {
        if (_awaitingStage) return;
        _awaitingStage = true;
        Main.Post(() => {
            _awaitingStage = false;
            if (!Disposed)
                _ = Changing(() => _covered.Exists(held => Optional(held.View.Window) != _regions.Find(held.Covered.Key).Map(static region => region.Overlay.Window)) ? Regrouped() : Placed());
        });
    }

    private Unit Regrouped() {
        Seq<Overlay> prior = _overlays;
        _overlays = toSeq(_covered.Choose(static held => Optional(held.View.Window).Map(window => (Window: window, Region: held))).GroupBy(static held => held.Window)).Map(group => {
            Seq<(CoveredView Covered, NSView View)> regions = toSeq(group.Select(static held => held.Region)).Strict();
            Option<Overlay> previous = prior.Find(held => held.Window.Equals(group.Key));
            return previous.Filter(held => held.Regions == regions).IfNone(() => new Overlay(
                group.Key, previous.Map(static held => held.Seat).IfNone(() => new AppKitHostView(this)), regions, Watched(group.Key, regions)));
        }).Strict();
        _regions = toHashMap(_overlays.Bind(overlay => overlay.Regions.Map(region => (region.Covered.Key, (region.View, overlay)))));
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

    private void Restyle() {
        _ = Changing(() => {
            Views.Iter(static view => view.Restyle());
            Stacked();
            return Restyled();
        });
        Paced();
    }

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
        => Some(pane).Filter(static held => held.Plane == PanePlane.Window).Traverse(_ =>
            from seat in use(() => new AppKitHostView(this))
            from panel in use(static () => new NSPanel(CGRect.Empty, NSWindowStyle.NonactivatingPanel, NSBackingStore.Buffered, deferCreation: true))
            from attached in IO.lift(() => {
                panel.ReleaseWhenClosed(value: false);
                (panel.IsOpaque, panel.BackgroundColor, panel.HasShadow, panel.ContentView) = (false, NSColor.Clear, false, seat);
            })
            select (panel, seat)).As().Map<IPaneView>(floated => new AppKitPaneView(this, pane) { Floated = floated }).BracketFail();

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

    private Option<Key> Entry => Ranked.Find(static view => view.Pane is { Visible: true } pane && pane.Plane == PanePlane.Docked && view.Focusable).Map(static view => view.Pane.Key);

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
            bool installed = _rested.Exists(held => target.Window.Equals(held.Window));
            if (!asked && installed) return;
            Option<NSResponder> prior = Optional(responder).Filter(current => current is not (AppKitPaneView or AppKitHostView or NSWindow) && !OwnsPlacedResponder(current));
            if (target.Window.MakeFirstResponder(target.View) && (!installed || prior.IsSome)) _rested = (target.Window, prior);
        });
    }

    internal void Unfocused(AppKitPaneView view)
        => Main.Post(() => {
            if (Shown.KeyboardOwner.Bind(Viewed).Exists(owner => ReferenceEquals(owner, view))
                && view.Window is { FirstResponder: var responder } && !Equals(responder, view) && (responder is null || !view.OwnsPlacedResponder(responder)))
                _ = Sent(view.Pane.Key, new InputEvent.Unfocused());
        });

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

    private void Carry(NSWindow next)
        => Optional(NSApplication.SharedApplication.KeyWindow)
            .Filter(prior => !prior.Equals(next) && next.CanBecomeKeyWindow && Seats.Exists(seat => prior.Equals(seat.Window)))
            .Iter(_ => {
                _carried = next;
                next.MakeKeyWindow();
            });

    private void Passed(NSWindow window, KeyModifiers shift) {
        if (shift is KeyModifiers.None) window.SelectKeyViewFollowingView(_docked);
        else window.SelectKeyViewPrecedingView(_docked);
    }

    // --- [REQUESTS]

    protected override Fin<Unit> Requested(HostRequest request)
        => request switch {
            HostRequest.Drag drag => Viewed(drag.Pane).Match(Some: view => view.Drag(drag, () => drag.Preview.Traverse(preview => Previewed(preview, view.Scale)).As()), None: () => Dragged(drag)),
            HostRequest.Copy copy => AppKitPasteboard.Copy(copy.Transfer),
            HostRequest.Paste paste => AppKitPasteboard.Read(NSPasteboard.GeneralPasteboard).Map(paste.Answer).IfNone(unitIO).RunSafe(),
            HostRequest.Browse browse => Browsed(Viewed(browse.Pane).Bind(static view => Optional(view.Window)) || Optional(Staging.Window), browse),
            HostRequest.Announce announce => Staging.Announced(announce.Text, announce.Live),
            HostRequest.Haptic haptic => Optional(NSHapticFeedbackManager.DefaultPerformer).Iter(performer => performer.PerformFeedback(
                haptic.AtLimit ? NSHapticFeedbackPattern.LevelChange : NSHapticFeedbackPattern.Alignment, NSHapticFeedbackPerformanceTime.Now)),
        };

    private Fin<Unit> Dragged(HostRequest.Drag asked)
        => from dragged in Optional(NSApplication.SharedApplication.CurrentEvent)
               .Filter(static current => current.Type is NSEventType.LeftMouseDown or NSEventType.LeftMouseDragged).ToFin(Fault.Of(SkiaReason.Missing, asked.Pane))
           let seat = Seats.Find(held => dragged.Window is { } window && window.Equals(held.Window)).IfNone(() => Staging)
           from at in Across(Staging, new CGRect(asked.At.X, asked.At.Y, 1, 1), seat).ToFin(Fault.Of(SkiaReason.Missing, asked.Pane))
           from picture in asked.Preview.Traverse(preview => Previewed(preview, ScaleOf(seat))).As()
           from begun in Dragging.Begun(seat, dragged, asked with { At = at.Skia.Location }, picture)
           select begun;

    private Fin<Unit> Browsed(Option<NSWindow> over, HostRequest.Browse asked) {
        return over.Map(window => use(() => asked.Rules.Choice == FileChoice.Save ? NSSavePanel.SavePanel : NSOpenPanel.OpenPanel, Closed).Map(panel => {
            if (panel is NSOpenPanel chooser)
                (chooser.CanChooseFiles, chooser.CanChooseDirectories) = (asked.Rules.Choice == FileChoice.Open, asked.Rules.Choice == FileChoice.Folder);
            Seq<UTType> types = asked.Rules.Kinds.Bind(static kind => kind.Extensions).Choose(static extension => Optional(UTType.CreateFromExtension(extension))).Strict();
            types.Head.Iter(_ => panel.AllowedContentTypes = [.. types]);
            asked.Current.Iter(current => {
                using NSUrl directory = NSUrl.FromFilename(Path.GetDirectoryName(current) ?? current);
                panel.DirectoryUrl = directory;
                panel.NameFieldStringValue = Path.GetFileName(current);
            });
            _sheets = _sheets.Add(panel);
            panel.BeginSheet(window, result => ignore(Observed(IO.lift(() =>
                    !Disposed && (long)result is (long)NSModalResponse.OK ? Optional(panel.Url?.Path) : None)
                .Ensuring(IO.lift(() => Closed(panel))).Bind(path => path.Map(asked.Answer).IfNone(unitIO)).RunSafe(), nameof(HostRequest.Browse))));
            return unit;
        }).BracketFail()).IfNone(unitIO).RunSafe();

        void Closed(NSSavePanel panel) {
            _sheets = _sheets.Remove(panel);
            panel.Dispose();
        }
    }

    // --- [KEYS]

    internal bool Sent(Key pane, InputEvent input) => Sent(input with { Pane = pane });
    internal bool Released(NSEvent theEvent) => Released(theEvent.ModifierFlags.KeyModifiers, theEvent.KeyCode);

    internal bool Struck(NSEvent theEvent, Option<AppKitHostView> seat = default) {
        if (Disposed || _passed.Exists(prior => prior.Handle == theEvent.Handle)) return false;
        Option<NSWindow> window = Optional(theEvent.Window) || seat.Bind(static view => Optional(view.Window)).Filter(held => held.WindowNumber == theEvent.WindowNumber);
        return (from current in window
                let responder = Optional(current.FirstResponder)
                where !responder.Exists(OwnsPlacedResponder)
                from target in (Holder(theEvent.KeyCode) || Shown.KeyboardOwner.Filter(key => !Panes.ContainsKey(key)))
                    .Bind(key => (Viewed(key).Map(Seated) || seat || Seats.Find(view => current.Equals(view.Window))).Map(owner => (Pane: key, Seat: owner))) || Target(current)
                where seat.ForAll(view => ReferenceEquals(view, target.Seat)) && current.Equals(target.Seat.Window) && InterceptsKey(theEvent, responder)
                from stroke in theEvent.Stroke
                select Struck(theEvent.KeyCode, target.Pane, stroke, theEvent.IsARepeat)).IfNone(noneValue: false);

        Option<(Key Pane, AppKitHostView Seat)> Target(NSWindow current) {
            Seq<AppKitPaneView> seated = Ranked.Rev().Filter(view => current.Equals(view.Window)).Strict();
            return (seated.Find(view => Shown.KeyboardOwner == Some(view.Pane.Key)) || seated.Find(static view => view.CanDisplay) || seated.Head)
                .Map(view => (view.Pane.Key, Seated(view)));
        }
    }

    internal Option<NSResponder> Below(AppKitPaneView pane, NSEvent theEvent) {
        CGPoint windowed = theEvent.Type is NSEventType.KeyDown or NSEventType.KeyUp or NSEventType.FlagsChanged
            ? pane.ConvertPointToView(new CGPoint(pane.Bounds.X + pane.Bounds.Width / 2, pane.Bounds.Y + pane.Bounds.Height / 2), aView: null)
            : theEvent.LocationInWindow;
        return _overlays.Find(held => pane.IsDescendantOf(held.Seat)).Match(
            Some: held => held.Regions.Find(region => Part(region).Contains(region.View.ConvertPointFromView(windowed, aView: null))).Map(static NSResponder (region) => region.View),
            None: () => Optional(_docked.Superview).Filter(_ => pane.IsDescendantOf(_docked)).Map(static NSResponder (view) => view));
    }

    [LibraryImport(Constants.ObjectiveCLibrary, EntryPoint = "objc_msgSend")]
    private static partial nint AddMonitor(nint receiver, nint selector, NSEventMask mask, BlockLiteral* handler);

    [UnmanagedCallersOnly]
    private static nint Filtered(nint block, nint raised)
        => HostFaults.Observed(Try.lift(() => Runtime.GetNSObject<NSEvent>(raised) is { } input
            ? BlockLiteral.GetTarget<Func<NSEvent, Option<NSEvent>>>(block)(input).Map(static next => (nint)next.Handle).IfNone(0)
            : raised).Run(), nameof(Monitored), None).IfFail(raised);

    private unsafe Fin<NSObject> Monitor() {
        delegate* unmanaged<nint, nint, nint> invoke = &Filtered;
        Func<NSEvent, Option<NSEvent>> filter = Monitored;
        using BlockLiteral handler = new(invoke, filter, "@@?@");
        nint monitor = AddMonitor(Class.GetHandle(nameof(NSEvent)), Selector.GetHandle("addLocalMonitorForEventsMatchingMask:handler:"),
            NSEventMask.KeyDown | NSEventMask.KeyUp | NSEventMask.FlagsChanged, &handler);
        return Optional(Runtime.GetNSObject<NSObject>(monitor)).ToFin(Fault.Of(SkiaReason.Refused, nameof(Monitored)));
    }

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

    private void Deactivated() {
        _passed = None;
        _ = Released(KeyModifiers.None);
        Views.Iter(static view => view.CancelInput());
        _ = Restaged();
    }

    // --- [PACING]

    protected override void Paced() => Pace();
    internal Unit Pace() => Deferred(Synchronize);

    internal void Ticked(AppKitPaneView view, CAMetalDisplayLinkUpdate update) {
        ICAMetalDrawable drawable = update.Drawable;
        Fin<bool> needed = Try.lift(() => {
            Tick(update.TargetTimestamp);
            return view.Drawn is { Stale: true, RasterFallback: false };
        }).Run();
        if (HostFaults.Observed(needed, nameof(Ticked), Faulted).IfFail(alternative: false)) Draw([(view, Some(drawable))]);
        else drawable.Dispose();
        _ = Pace();
    }

    internal void Ticked(AppKitHostView seat, double target) {
        if (Disposed || _pacing != Some(seat)) return;
        Tick(target);
        (Seq<AppKitPaneView> raster, Seq<AppKitPaneView> gpu) = Views.Filter(static view => view.Drawn is { Stale: true, HasLink: false })
            .Strict().Partition(static view => view.Drawn.RasterFallback);
        raster.Iter(Rastered);
        Draw(gpu.Map(static view => (view, Option<ICAMetalDrawable>.None)));
        _ = Pace();
    }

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

    // --- [DRAWING]

    internal Option<PaneRenderer> Renderer(AppKitPaneView view)
        => view.Drawn.RasterFallback ? Renderer(None, view.Drawn.Extended)
            : GraphiteDevice.Shared.ToOption().Map(device => Renderer(device, view.Drawn.Extended));

    private PaneRenderer Renderer(Option<GraphiteDevice> device, bool extended)
        => _renderers.Find((device, extended)).IfNone(() => {
            PaintDevice backend = device.Map<PaintDevice>(static held => held.Paint).IfNone(s_raster);
            PaneRenderer painter = new(backend, AppKitPixels.Format(extended).Image, s_properties, Cache);
            (PaneRenderer Painter, IDisposable Owner) made = (painter, GraphiteDevice.Owned(device, painter));
            HashMap<(Option<GraphiteDevice> Device, bool Extended), (PaneRenderer Painter, IDisposable Owner)> lost =
                _renderers.Filter((key, _) => device.IsSome && key.Device.IsSome && key.Device != device);
            _renderers = _renderers.RemoveRange(lost.Keys).Add((device, extended), made);
            _ = Observed(toSeq(lost.Values).Map(static renderer => IO.lift(renderer.Owner.Dispose)).RunEvery().RunSafe());
            return made;
        }).Painter;

    private void Draw(Seq<(AppKitPaneView View, Option<ICAMetalDrawable> Drawable)> gpu) {
        if (gpu.IsEmpty) return;
        _ = GraphiteDevice.Shared.Match(
            Succ: device => device.Present(gpu.Choose(candidate => candidate.View.Drawn.Prepared(device, candidate.Drawable,
                extended => Renderer(device, extended), () => Backdrop(candidate.View, device)).IfFail(error => {
                    Fallback(candidate.View, error);
                    return None;
                })).Strict(), result => {
                    _ = Observed(result);
                    _ = Pace();
                }),
            Fail: error => gpu.Iter(static candidate => candidate.Drawable.Iter(static drawable => drawable.Dispose())).Return(error))
            .IfFail(error => gpu.Iter(candidate => Fallback(candidate.View, error)));
    }

    private PaneBackdrop Backdrop(AppKitPaneView view, Option<GraphiteDevice> device = default) {
        bool native = !view.Glass.IsEmpty;
        float scale = view.Scale;
        return new() { Native = native, Behind = native ? None : Behind(view.Pane), Drawn = (shape, behind) => device.Bind(held => Glass((shape, behind, scale, held))) };
    }

    private void Fallback(AppKitPaneView view, Error error) {
        if (!HostFaults.Observed(Try.lift(view.Drawn.EnterRasterFallback).Run(), nameof(Fallback), Faulted).IfFail(alternative: false)) return;
        _ = Observed(error);
        Rastered(view);
    }

    private void Rastered(AppKitPaneView view)
        => ignore(Observed(Try.lift(() => view.Drawn.PresentRaster(extended => Renderer(None, extended), Backdrop(view))).Run()));

    private Fin<NSImage> Previewed(Painting preview, float scale) {
        SKSizeI pixels = SKRectI.Ceiling(SKRect.Create(float.Max(1f, preview.Bounds.Width * scale), float.Max(1f, preview.Bounds.Height * scale))).Size;
        using ResourceLease held = preview.Retain();
        bool extended = preview.Extended;
        using SKSurface? surface = SKSurface.Create(AppKitPixels.Format(extended, pixels).Image);
        return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, pixels)).Bind(drawn => {
            drawn.Canvas.Scale(scale);
            drawn.Canvas.Translate(-preview.Bounds.Left, -preview.Bounds.Top);
            return Renderer(None, extended).Render(drawn.Canvas, preview, PaneBackdrop.Empty).RunSafe().Bind(lease => {
                using (lease)
                    return AppKitPixels.Read(drawn, image => new NSImage(image, new CGSize(Math.Max(1d, preview.Bounds.Width), Math.Max(1d, preview.Bounds.Height))));
            });
        });
    }

    // --- [CLEANUP]

    protected override Seq<IO<Unit>> Ended
        => Seq(IO.lift(Synchronize), IO.lift(_observing.Dispose))
            + toSeq(_sheets).Map(panel => IO.lift(() => panel.Cancel(_docked)))
            + _overlays.Bind(static held => Seq(IO.lift(held.Watched.Dispose), IO.lift(held.Seat.RemoveFromSuperview), IO.lift(held.Seat.Dispose)))
            + toSeq(_renderers.Values).Map(static renderer => IO.lift(renderer.Owner.Dispose))
            + Seq(IO.lift(Dragging.Dispose), IO.lift(_docked.RemoveFromSuperview), IO.lift(_docked.Dispose));
}
