using System.Numerics;
using System.Runtime.InteropServices;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Foundation;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.AppKit.Accessibility;
using Rasm.Skia.AppKit.Input;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

[Register]
internal sealed class AppKitPaneView : NSView, INSServicesMenuRequestor {
    private sealed record NativeSlot(NSView Clip, NSView View, IO<Unit> Removed);

    private static readonly HashMap<nint, InputAction> s_commands = HashMap(
        (Selector.GetHandle("copy:"), InputAction.Copy), (Selector.GetHandle("cut:"), InputAction.Cut), (Selector.GetHandle("paste:"), InputAction.Paste),
        (Selector.GetHandle("delete:"), InputAction.Delete), (Selector.GetHandle("selectAll:"), InputAction.SelectAll));

    private static readonly HashMap<nint, Func<TextSession, bool>> s_revisions = HashMap<nint, Func<TextSession, bool>>(
        (Selector.GetHandle("undo:"), static session => session.CanUndo), (Selector.GetHandle("redo:"), static session => session.CanRedo));

    private readonly AppKitAccessibilityTree _spoken;
    private Option<(AppKitPaneHost Host, PresentedPane Pane)> _held;
    private PlacedControls<NativeSlot> _placed;
    private Seq<(BackdropShape Shape, NSView View)> _glass;
    private Option<(AppKitTextInput Client, NSTextInputContext Context)> _entering;
    private Option<CGRect> _enteredAt;
    private Option<(PointerButton Button, NSEvent Event)> _pressed;
    private Option<(nint Sequence, SKPoint At, DataTransfer Transfer)> _drop;
    private Option<SKPoint> _hovered;
    private bool _pictured;
    private bool _entered;
    private bool _eraser;
    private bool _deep;

    internal AppKitPaneView() : base(CGRect.Empty) {
        (Drawn, _spoken, _placed, WantsLayer) = (new AppKitPaneLayer(() => CanDisplay, Ticked), new AppKitAccessibilityTree(this, Sent), Slots(), true);
        PressureConfiguration = new NSPressureConfiguration(NSPressureBehavior.PrimaryDeepClick);
        using NSTrackingArea tracked = new(
            CGRect.Empty,
            NSTrackingAreaOptions.MouseEnteredAndExited | NSTrackingAreaOptions.MouseMoved
                | NSTrackingAreaOptions.CursorUpdate | NSTrackingAreaOptions.ActiveAlways | NSTrackingAreaOptions.InVisibleRect,
            this,
            userInfo: null);
        AddTrackingArea(tracked);
        RegisterForDraggedTypes(AppKitPasteboard.Kinds);
    }

    internal AppKitPaneView(NativeHandle handle) : base(handle)
        => (Drawn, _spoken, _placed) = (new AppKitPaneLayer(static () => false, static update => update.Drawable.Dispose()), new AppKitAccessibilityTree(this, Sent), Slots());

    internal AppKitPaneLayer Drawn { get; }

    internal bool CanDisplay
        => _held.Exists(static held => held.Pane.Visible) && !VisibleRect().IsEmpty && !IsHiddenOrHasHiddenAncestor
            && Window is { IsVisible: true, IsMiniaturized: false } window
            && window.OcclusionState.HasFlag(NSWindowOcclusionState.Visible);

    internal Seq<NSView> Glass => _glass.Map(static held => held.View);

    internal float Spacing => _glass.Map(static held => held.Shape.Spacing).Max(0f);

    internal SKRect Reach => Drawn.Reach(_held.Map(static held => held.Pane.Frame.Size).IfNone(SKSize.Empty));

    internal bool Focusable => _spoken.Tree.Flattened.Exists(static node => node.Focusable);

    public override bool IsFlipped => true;

    public override bool WantsUpdateLayer => true;

    public override CALayer MakeBackingLayer() => Drawn.Layer;

    public override void ViewDidMoveToWindow() {
        base.ViewDidMoveToWindow();
        Drawn.Attached(Window is not null);
        if (Window is not null) _held.Iter(static held => ignore(held.Host.SyncPacing()));
    }

    private void Ticked(CAMetalDisplayLinkUpdate update)
        => _held.Match(Some: held => held.Host.Ticked(held.Pane.Key, this, update), None: update.Drawable.Dispose);

    // --- [PRESENTING]

    internal bool Show(AppKitPaneHost host, PresentedPane next, bool pictured) {
        Option<PresentedPane> prior = _held.Map(static held => held.Pane);
        _held = (host, next);
        if (pictured != _pictured || prior.ForAll(held => held.Backdrops != next.Backdrops)) Back(pictured);
        else if (Samples && prior.Exists(held => held.Frame != next.Frame || held.Clip != next.Clip)) Drawn.Invalidate();
        return Drawn.Show(next.Painting, next.Damage);
    }

    internal void Back(bool pictured) => _held.Iter(held => {
        bool drawn = _glass.IsEmpty;
        _pictured = pictured;
        _glass = AppKitBackdrop.Reconciled(_glass, held.Pane.Backdrops, held.Pane.Plane == PanePlane.Window, pictured);
        if (drawn != _glass.IsEmpty || Samples) Drawn.Invalidate();
    });

    internal bool Underlaid(bool pictured) {
        bool changed = pictured != _pictured;
        if (changed) Back(pictured);
        else if (Samples) Drawn.Invalidate();
        return changed;
    }

    private bool Samples => _glass.IsEmpty && _held.Exists(static held => held.Pane.Samples);

    internal PaneBackdrop Backdrop(Func<PresentedPane, Option<(SKImage Picture, SKRect Frame)>> beneath)
        => new() { Native = !_glass.IsEmpty, Behind = _held.Filter(_ => _glass.IsEmpty).Bind(held => beneath(held.Pane)) };

    private static SKRect Clipped(PresentedPane pane) => SKRect.Create(pane.Local(pane.Clip.Location), pane.Clip.Size);

    internal Unit Laid(NSView seat, Func<SKRect, Option<CGRect>> projected, float scale)
        => _held.Iter(held => {
            SKRect reach = Reach;
            _ = projected(reach).Iter(frame => {
                CGRect aligned = frame.IsEmpty ? frame : seat.BackingAlignedRect(frame, NSAlignmentOptions.AllEdgesOutward);
                NFloat top = seat.IsFlipped ? aligned.Y - frame.Y : frame.Bottom - aligned.Bottom;
                CGRect bounds = new(reach.Left + aligned.X - frame.X, reach.Top + top, aligned.Width, aligned.Height);
                CGSize pixels = new(Math.Round(aligned.Width * scale, MidpointRounding.ToEven), Math.Round(aligned.Height * scale, MidpointRounding.ToEven));
                SKRect clip = Clipped(held.Pane);
                if (Frame != aligned) Frame = aligned;
                if (Bounds != bounds) Bounds = bounds;
                if (AlphaValue != held.Pane.Opacity) AlphaValue = held.Pane.Opacity;
                Drawn.Sized(bounds, pixels, new CGRect(clip.Left, clip.Top, clip.Width, clip.Height), scale);
            });
            _ = _glass.Iter(glass => projected(glass.Shape.Frame).Iter(frame => {
                float opacity = held.Pane.Opacity * glass.Shape.Opacity;
                glass.View.Hidden = opacity <= 0f || glass.Shape.Visible(Clipped(held.Pane)).IsNone;
                if (glass.View.Frame != frame) glass.View.Frame = frame;
                if (glass.View.AlphaValue != opacity) glass.View.AlphaValue = opacity;
            }));
            _ = _entering.Iter(open => {
                Option<CGRect> screen = Optional(Window).Map(window => window.ConvertRectToScreen(ConvertRectToView(Bounds, aView: null)));
                if (screen != _enteredAt) open.Context.InvalidateCharacterCoordinates();
                _enteredAt = screen;
            });
        });

    // --- [CONTROLS]

    internal IO<Unit> Fill(Option<TextSession> entering, Seq<AccessibilityNotice> notices)
        => IO.lift(() => _held.ToFin(Fault.Of(SkiaReason.Missing, nameof(AppKitPaneView))))
            .Bind(held => _placed.Settled(held.Pane.Controls, (SKPoint.Empty, Some(Clipped(held.Pane))), held.Pane.Spoken).Bind(settled => IO.lift(() => {
                _placed = settled.Next;
                settled.Cleanup.Iter(held.Host.ReportFailure);
                Enter(entering);
                return _spoken.Published(held.Pane.Spoken, notices, entering, settled.Next.Controls.Map(static placed => placed.Control.View));
            })));

    internal bool OwnsPlacedResponder(NSResponder responder)
        => responder is NSView view && toSeq(_placed.Controls.Values).Exists(placed => view.IsDescendantOf(placed.Control.Clip));

    private PlacedControls<NativeSlot> Slots()
        => new(
            (slot, at, node) => IO.lift(() => _held.ToFin(Fault.Of(SkiaReason.Missing, slot))).Bind(held => held.Host.Native(slot, node))
                .Transferring(made => IO.lift(() => {
                    NSView clip = new() { ClipsToBounds = true };
                    clip.AddSubview(made.View);
                    AddSubview(clip);
                    return Slotted(new NativeSlot(clip, made.View, made.Removed), at);
                }), static made => made.Removed),
            static (slot, at) => IO.lift(() => Slotted(slot, at)),
            static slot => Seq(IO.lift(slot.Clip.RemoveFromSuperview), IO.lift(slot.View.RemoveFromSuperview), slot.Removed, IO.lift(slot.Clip.Dispose)).RunEvery());

    private static NativeSlot Slotted(NativeSlot slot, (SKRect Frame, SKRect Clip) at) {
        slot.Clip.Hidden = at.Clip.IsEmpty;
        slot.Clip.Frame = new CGRect(at.Clip.Left, at.Clip.Top, at.Clip.Width, at.Clip.Height);
        slot.View.Frame = new CGRect(at.Frame.Left - at.Clip.Left, at.Clip.Bottom - at.Frame.Bottom, at.Frame.Width, at.Frame.Height);
        return slot;
    }

    // --- [ACCESSIBILITY]

    public override NSObject[]? AccessibilityChildren {
        get => [.. _spoken.Children];
        set => base.AccessibilityChildren = value;
    }

    public override NSAccessibilityElement[]? AccessibilityChildrenInNavigationOrder {
        get => _spoken.Navigation;
        set => base.AccessibilityChildrenInNavigationOrder = value;
    }

    public override NSObject GetAccessibilityHitTest(CGPoint point)
        => _spoken.HitTest(point).IfNone(() => base.GetAccessibilityHitTest(point));

    public override NSObject GetAccessibilityFocusedUIElement()
        => _spoken.Focused.IfNone(base.GetAccessibilityFocusedUIElement);

    // --- [TEXT]

    private Option<TextSession> Session => _entering.Bind(static open => open.Client.Session);

    private void Enter(Option<TextSession> session) {
        Option<(AppKitTextInput Client, NSTextInputContext Context)> previous = _entering;
        Option<(AppKitTextInput Client, NSTextInputContext Context)> kept = previous.Filter(open => session.Exists(next =>
            open.Client.Session.Exists(prior => prior.Field == next.Field && prior.Rules.Secret == next.Rules.Secret && prior.ReadOnly == next.ReadOnly)));
        _entering = kept;
        previous.Filter(_ => kept.IsNone).Iter(open => {
            open.Client.Detached();
            open.Context.DiscardMarkedText();
            if (_entered) open.Context.Deactivate();
            (_entered, _enteredAt) = (false, None);
            _ = MainThread.Post(() => {
                open.Context.Dispose();
                open.Client.Dispose();
            });
        });
        _entering = session.Map(next => kept.Match(
            Some: open => {
                Option<TextSession> prior = open.Client.Session;
                if (open.Client.Followed(next)) open.Context.DiscardMarkedText();
                open.Context.InvalidateCharacterCoordinates();
                if (prior.ForAll(held => held.Selection != next.Selection)) open.Context.TextInputClientDidUpdateSelection();
                return open;
            },
            None: () => {
                AppKitTextInput client = new(this, next, Sent, Struck);
                return (client, new NSTextInputContext(client));
            }));
        Activate(Equals(Window?.FirstResponder, this));
    }

    private void Activate(bool active) {
        if (active == _entered) return;
        _entering.Iter(open => {
            if (active) open.Context.Activate();
            else open.Context.Deactivate();
            _entered = active;
        });
    }

    public override NSTextInputContext? InputContext => _entering.Map(static open => open.Context).ValueUnsafe();

    // --- [KEYS]

    private bool Struck(NSEvent theEvent) => _held.Exists(held => held.Host.Struck(theEvent) || held.Host.Left(held.Pane, theEvent));

    public override bool AcceptsFirstResponder() => _held.Exists(static held => held.Host.Shown.KeyboardOwner == Some(held.Pane.Key));

    public override bool BecomeFirstResponder() {
        bool became = base.BecomeFirstResponder();
        if (became) Activate(active: true);
        return became;
    }

    public override bool ResignFirstResponder() {
        bool resigned = base.ResignFirstResponder();
        if (resigned) {
            Activate(active: false);
            _held.Iter(held => held.Host.Unfocused(held.Pane.Key, this));
        }

        return resigned;
    }

    public override void KeyDown(NSEvent theEvent) {
        bool keypadFirst = MacKeys.Keypad(theEvent.KeyCode).IsSome && Session.Exists(static session => !session.IsComposing);
        bool taken = keypadFirst
            ? Struck(theEvent) || _entering.Exists(open => open.Context.HandleEvent(theEvent))
            : _entering.Exists(open => open.Context.HandleEvent(theEvent)) || Struck(theEvent);
        Routed(taken, theEvent, static (below, passed) => below.KeyDown(passed));
    }

    public override void KeyUp(NSEvent theEvent)
        => Routed(_held.Exists(held => held.Host.Released(theEvent.ModifierFlags.KeyModifiers, theEvent.KeyCode)), theEvent, static (below, passed) => below.KeyUp(passed));

    public override void FlagsChanged(NSEvent theEvent)
        => Routed(taken: false, theEvent, static (below, passed) => below.FlagsChanged(passed));

    internal void ModifiersChanged(KeyModifiers modifiers)
        => (_pressed.Map(held => At(held.Event.LocationInWindow)) || _hovered)
            .Iter(at => ignore(Sent(new InputEvent.Hover(at) { Modifiers = modifiers })));

    // --- [COMMANDS]

    private bool Offers(InputAction act) => _spoken.FocusedNode.Exists(node => node.Offers(act));

    public override bool RespondsToSelector(Selector? sel)
        => base.RespondsToSelector(sel) && (sel is null || (s_commands.Find(sel.Handle).Map(Offers)
            || s_revisions.Find(sel.Handle).Map(allowed => Session.Exists(session => !session.ReadOnly && allowed(session)))).IfNone(noneValue: true));

    [Export("copy:")]
    public void Copy(NSObject? _) => Performed(InputAction.Copy);

    [Export("cut:")]
    public void Cut(NSObject? _) => Performed(InputAction.Cut);

    [Export("paste:")]
    public void Paste(NSObject? _) => Performed(InputAction.Paste);

    [Export("delete:")]
    public void Delete(NSObject? _) => Performed(InputAction.Delete);

    [Export("selectAll:")]
    public void SelectAll(NSObject? _) => Performed(InputAction.SelectAll);

    [Export("undo:")]
    public void Undo(NSObject? _) => Revised(KeyModifiers.Primary);

    [Export("redo:")]
    public void Redo(NSObject? _) => Revised(KeyModifiers.Primary | KeyModifiers.Shift);

    private void Performed(InputAction act) => ignore(Sent(new InputEvent.Perform(act, new EventTarget.Focused())));

    private void Revised(KeyModifiers modifiers) => ignore(Sent(new InputEvent.Pressed('z') { Modifiers = modifiers }));

    // --- [SERVICES]

    public override NSObject ValidRequestorForSendType(string? sendType, string? returnType)
        => Session.IsSome && Seq((Kind: sendType, Action: InputAction.Copy), (Kind: returnType, Action: InputAction.Paste))
            .ForAll(asked => string.IsNullOrEmpty(asked.Kind) || (AppKitPasteboard.IsText(asked.Kind) && Offers(asked.Action)))
                ? this : base.ValidRequestorForSendType(sendType, returnType);

    [Export("writeSelectionToPasteboard:types:")]
    public bool WriteSelectionToPasteboard(NSPasteboard pboard, string[] types)
        => types.Any(AppKitPasteboard.IsText) && Session.Filter(static session => !session.Rules.Secret)
            .Exists(session => AppKitPasteboard.Write(pboard, session.Selection.Text[session.Selection.Range.Start..session.Selection.Range.End]));

    [Export("readSelectionFromPasteboard:")]
    public bool ReadSelectionFromPasteboard(NSPasteboard pboard)
        => (from session in Session
            where !session.ReadOnly
            from text in AppKitPasteboard.Written(pboard)
            select Sent(session.Stamp(new InputEvent.Inserted(text)))).IfNone(noneValue: false);

    // --- [POINTER]

    private bool Takes(CGPoint local, Touches needed)
        => _held.Exists(held => held.Pane.Accepts(held.Pane.Staged(new SKPoint((float)local.X, (float)local.Y)), needed));

    internal NSView? Hit(NSView source, CGPoint point, Touches needed)
        => Superview is { } parent && !IsHiddenOrHasHiddenAncestor && _held.Exists(static held => held.Pane.Visible)
            ? HitTest(parent.ConvertPointFromView(point, source)) switch {
                NSView found when !ReferenceEquals(found, this) || Takes(ConvertPointFromView(point, source), needed) => found,
                _ => null,
            }
            : null;

    public override bool AcceptsFirstMouse(NSEvent? theEvent)
        => theEvent is { } press && Takes(ConvertPointFromView(press.LocationInWindow, aView: null), press.Needed);

    public override bool MouseDownCanMoveWindow => false;

    public override void CursorUpdate(NSEvent theEvent) => _held.Iter(static held => held.Host.Pointer.Set());

    public override void MouseDown(NSEvent theEvent) => Pointed(theEvent, EditPhase.Begin, static (below, passed) => below.MouseDown(passed));

    public override void MouseDragged(NSEvent theEvent) => Pointed(theEvent, EditPhase.Step, static (below, passed) => below.MouseDragged(passed));

    public override void MouseUp(NSEvent theEvent) => Pointed(theEvent, EditPhase.Commit, static (below, passed) => below.MouseUp(passed));

    public override void RightMouseDown(NSEvent theEvent) => Pointed(theEvent, EditPhase.Begin, static (below, passed) => below.RightMouseDown(passed));

    public override void RightMouseDragged(NSEvent theEvent) => Pointed(theEvent, EditPhase.Step, static (below, passed) => below.RightMouseDragged(passed));

    public override void RightMouseUp(NSEvent theEvent) => Pointed(theEvent, EditPhase.Commit, static (below, passed) => below.RightMouseUp(passed));

    public override void OtherMouseDown(NSEvent theEvent) => Pointed(theEvent, EditPhase.Begin, static (below, passed) => below.OtherMouseDown(passed));

    public override void OtherMouseDragged(NSEvent theEvent) => Pointed(theEvent, EditPhase.Step, static (below, passed) => below.OtherMouseDragged(passed));

    public override void OtherMouseUp(NSEvent theEvent) => Pointed(theEvent, EditPhase.Commit, static (below, passed) => below.OtherMouseUp(passed));

    public override void MouseEntered(NSEvent theEvent) => Hovered(theEvent, over: true, static (below, passed) => below.MouseEntered(passed));

    public override void MouseMoved(NSEvent theEvent) => Hovered(theEvent, over: true, static (below, passed) => below.MouseMoved(passed));

    public override void MouseExited(NSEvent theEvent) => Hovered(theEvent, over: false, static (below, passed) => below.MouseExited(passed));

    private void Hovered(NSEvent theEvent, bool over, Action<NSResponder, NSEvent> passed) {
        Option<SKPoint> prior = _hovered;
        SKPoint at = At(theEvent.LocationInWindow);
        _hovered = Some(at).Filter(point => over && _held.Exists(held => held.Pane.Accepts(point, Touches.None)));
        Routed((prior.IsSome || _hovered.IsSome) && Sent(new InputEvent.Hover(_hovered) { Modifiers = theEvent.ModifierFlags.KeyModifiers }), theEvent, passed);
    }

    public override void ScrollWheel(NSEvent theEvent)
        => Routed(
            theEvent.Phase is not NSEventPhase.MayBegin && _held.Exists(held => held.Host.Latched(this, theEvent, Sent(new InputEvent.Scroll(
                held.Host.Scrolling(this, theEvent),
                At(theEvent.LocationInWindow),
                new Vector2(-(float)theEvent.ScrollingDeltaX, -(float)theEvent.ScrollingDeltaY)) {
                Coasting = theEvent.MomentumPhase is not NSEventPhase.None,
                Precise = theEvent.HasPreciseScrollingDeltas,
                IsDirectionInvertedFromDevice = theEvent.IsDirectionInvertedFromDevice,
                Modifiers = theEvent.ModifierFlags.KeyModifiers,
            }))),
            theEvent,
            static (below, passed) => below.ScrollWheel(passed));

    public override void MagnifyWithEvent(NSEvent theEvent)
        => Routed(
            Sent(new InputEvent.Magnify(theEvent.GesturePhase, At(theEvent.LocationInWindow), (float)theEvent.Magnification) { Modifiers = theEvent.ModifierFlags.KeyModifiers }),
            theEvent,
            static (below, passed) => below.MagnifyWithEvent(passed));

    public override void RotateWithEvent(NSEvent theEvent)
        => Routed(
            Sent(new InputEvent.Rotate(theEvent.GesturePhase, At(theEvent.LocationInWindow),
                float.DegreesToRadians(theEvent.Rotation)) { Modifiers = theEvent.ModifierFlags.KeyModifiers }),
            theEvent,
            static (below, passed) => below.RotateWithEvent(passed));

    public override void PressureChange(NSEvent pressureChangeEvent) {
        SKPoint at = At(pressureChangeEvent.LocationInWindow);
        KeyModifiers modifiers = pressureChangeEvent.ModifierFlags.KeyModifiers;
        bool deep = pressureChangeEvent.Stage is 2 && pressureChangeEvent.StageTransition > 0;
        bool crossed = deep && !_deep;
        _deep = deep || (_deep && pressureChangeEvent.Stage is 2);
        _pressed = _pressed.Filter(_ => !crossed);
        Routed(
            crossed switch {
                true => ignore(Sent(new InputEvent.Pointer(EditPhase.Cancel, at, PointerButton.Primary, 0) { Modifiers = modifiers }))
                    .Return(Sent(new InputEvent.Perform(InputAction.ShowMenu, new EventTarget.At(at)) { Modifiers = modifiers })),
                false => Stroked(at, modifiers, new Stylus(Fraction.Clamped(pressureChangeEvent.Pressure), Vector2.Zero, _eraser)),
            },
            pressureChangeEvent,
            static (below, passed) => below.PressureChange(passed));
    }

    public override void TabletPoint(NSEvent theEvent)
        => Routed(Stroked(At(theEvent.LocationInWindow), theEvent.ModifierFlags.KeyModifiers, theEvent.Pen(_eraser)), theEvent, static (below, passed) => below.TabletPoint(passed));

    public override void TabletProximity(NSEvent theEvent) {
        _eraser = theEvent.PointingDeviceType is NSPointingDeviceType.Eraser;
        base.TabletProximity(theEvent);
    }

    private SKPoint At(CGPoint windowed) {
        CGPoint local = ConvertPointFromView(windowed, aView: null);
        SKPoint at = new((float)local.X, (float)local.Y);
        return _held.Map(held => held.Pane.Staged(at)).IfNone(at);
    }

    private bool Sent(InputEvent input) => _held.Exists(held => held.Host.Sent(held.Pane.Key, input));

    private bool Stroked(SKPoint at, KeyModifiers modifiers, Stylus stylus)
        => Sent(new InputEvent.Pointer(EditPhase.Step, at, PointerButton.Primary, 0) { Stylus = stylus, Modifiers = modifiers });

    private void Pointed(NSEvent theEvent, EditPhase phase, Action<NSResponder, NSEvent> passed) {
        NSEventSubtype kind = (NSEventSubtype)theEvent.Subtype;
        _eraser = kind is NSEventSubtype.TabletProximity ? theEvent.PointingDeviceType is NSPointingDeviceType.Eraser : _eraser;
        Option<(PointerButton Button, NSEvent Event)> prior = _pressed;
        Option<PointerButton> captured = prior.Filter(held => held.Event.ButtonNumber == theEvent.ButtonNumber).Map(static held => held.Button);
        PointerButton button = captured.Filter(_ => phase != EditPhase.Begin).IfNone(theEvent.Button);
        bool owns = phase == EditPhase.Begin ? prior.IsNone : captured.IsSome;
        _deep = _deep && (!owns || phase == EditPhase.Step);
        _pressed = !owns ? prior : phase == EditPhase.Commit ? None : Some((button, theEvent));
        bool taken = Sent(new InputEvent.Pointer(phase, At(theEvent.LocationInWindow), button, (int)theEvent.ClickCount) {
            Stylus = Some(theEvent).Filter(_ => kind is NSEventSubtype.TabletPoint).Map(pen => pen.Pen(_eraser)),
            Modifiers = theEvent.ModifierFlags.KeyModifiers,
        });
        _pressed = owns && !taken && phase == EditPhase.Begin ? prior : _pressed;
        Routed(taken || captured.IsSome, theEvent, passed);
    }

    internal void CancelInput() {
        Option<(PointerButton Button, NSEvent Event)> pressed = _pressed;
        Option<SKPoint> hovered = _hovered;
        (_pressed, _hovered, _deep) = (None, None, false);
        pressed.Iter(held => ignore(Sent(new InputEvent.Pointer(EditPhase.Cancel, At(held.Event.LocationInWindow), held.Button, 0))));
        hovered.Iter(_ => ignore(Sent(new InputEvent.Hover(None))));
    }

    internal void CancelScroll() => ignore(Sent(new InputEvent.Scroll(EditPhase.Cancel, _hovered.IfNone(SKPoint.Empty), Vector2.Zero)));

    private void Routed(bool taken, NSEvent theEvent, Action<NSResponder, NSEvent> passed)
        => _held.Filter(_ => !taken).Bind(held => held.Host.Below(this, theEvent)).Iter(below => passed(below, theEvent));

    // --- [DRAGGING]

    internal Fin<Unit> Drag(HostRequest.Drag request, Func<Fin<Option<NSImage>>> preview)
        => from pressed in _pressed.ToFin(Fault.Of(SkiaReason.Missing, request.Pane))
           from host in _held.Map(static held => held.Host).ToFin(Fault.Of(SkiaReason.Missing, request.Pane))
           from picture in preview()
           from begun in host.Dragging.Begun(this, pressed.Event, request, picture)
           select ignore(_pressed = None);

    public override NSDragOperation DraggingEntered(INSDraggingInfo sender) => Dropped(sender, EditPhase.Step);

    public override NSDragOperation DraggingUpdated(INSDraggingInfo sender) => Dropped(sender, EditPhase.Step);

    public override void DraggingExited(INSDraggingInfo? sender)
        => CancelDrop(Optional(sender).Map(static drag => drag.DraggingSequenceNumber));

    public override void DraggingEnded(INSDraggingInfo sender) => CancelDrop(sender.DraggingSequenceNumber);

    public override bool PerformDragOperation(INSDraggingInfo sender)
        => Dropped(sender, EditPhase.Commit) is not NSDragOperation.None;

    private void CancelDrop(Option<nint> sequence = default) {
        Option<(nint Sequence, SKPoint At, DataTransfer Transfer)> prior = _drop.Filter(held => sequence.ForAll(value => value == held.Sequence));
        _drop = _drop.Filter(held => sequence.Exists(value => value != held.Sequence));
        prior.Iter(held => ignore(Sent(new InputEvent.Drop(EditPhase.Cancel, held.At, held.Transfer) { Modifiers = NSEvent.CurrentModifierFlags.KeyModifiers })));
        _held.Iter(static held => held.Host.Dragging.Finished());
    }

    private NSDragOperation Dropped(INSDraggingInfo sender, EditPhase phase) {
        nint sequence = sender.DraggingSequenceNumber;
        SKPoint at = At(sender.DraggingLocation);
        bool hit = _held.Exists(held => held.Pane.Accepts(at, Touches.Press));
        if (!hit || _drop.Exists(held => held.Sequence != sequence)) CancelDrop();
        Option<DataTransfer> payload = _held.Filter(_ => hit).Bind(held => held.Host.Dragging.Read(sender));
        _drop = payload.Filter(_ => phase != EditPhase.Commit).Map(transfer => (sequence, at, transfer));
        bool accepted = payload.Exists(transfer => Sent(new InputEvent.Drop(phase, at, transfer) { Modifiers = NSEvent.CurrentModifierFlags.KeyModifiers }));
        if (phase == EditPhase.Commit) _held.Iter(static held => held.Host.Dragging.Finished());
        NSDragOperation allowed = sender.DraggingSourceOperationMask;
        return Seq(NSDragOperation.Copy, NSDragOperation.Move, NSDragOperation.Generic)
            .Find(operation => accepted && allowed.HasFlag(operation)).IfNone(NSDragOperation.None);
    }

    // --- [CLEANUP]

    internal IO<Unit> Released
        => Seq(
            IO.lift(Closed),
            IO.lift(() => _placed.Released).Flatten(),
            IO.lift(RemoveFromSuperview),
            IO.lift(() => MainThread.Post(Dispose))).RunEvery();

    private void Closed() {
        Enter(None);
        _ = _spoken.Clear();
        _glass.Iter(static held => AppKitBackdrop.Removed(held.View));
        (_held, _glass, _drop, _pressed, _hovered) = (None, [], None, None, None);
    }

    protected override void Dispose(bool disposing) {
        if (disposing) Drawn.Dispose();
        base.Dispose(disposing);
    }
}
