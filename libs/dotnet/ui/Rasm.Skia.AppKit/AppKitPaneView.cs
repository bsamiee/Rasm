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
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Rendering;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

[Register]
internal sealed class AppKitPaneView : NSView, INSServicesMenuRequestor, IPaneView {
    private sealed record NativeSlot(NSView Clip, NSView View, IO<Unit> Removed);

    private static readonly HashMap<nint, Func<AppKitPaneView, bool>> s_commands = HashMap<nint, Func<AppKitPaneView, bool>>(
        (Selector.GetHandle("copy:"), static view => view.Offers(InputAction.Copy)),
        (Selector.GetHandle("cut:"), static view => view.Offers(InputAction.Cut)),
        (Selector.GetHandle("paste:"), static view => view.Offers(InputAction.Paste)),
        (Selector.GetHandle("delete:"), static view => view.Offers(InputAction.Delete)),
        (Selector.GetHandle("selectAll:"), static view => view.Offers(InputAction.SelectAll)),
        (Selector.GetHandle("undo:"), static view => view.Session.Exists(static session => session is { ReadOnly: false, CanUndo: true })),
        (Selector.GetHandle("redo:"), static view => view.Session.Exists(static session => session is { ReadOnly: false, CanRedo: true })));

    private readonly AppKitAccessibilityTree _spoken;
    private readonly PlacedControls<NativeSlot> _placed;
    private Option<(AppKitPaneHost Host, PresentedPane Pane)> _held;
    private Seq<(BackdropShape Shape, NSView View)> _glass;
    private Option<(AppKitTextInput Client, NSTextInputContext Context)> _entering;
    private Option<CGRect> _enteredAt;
    private Option<(PointerButton Button, NSEvent Event)> _pressed;
    private Option<(nint Sequence, SKPoint At, DataTransfer Transfer)> _drop;
    private Option<SKPoint> _hovered;
    private Option<bool> _pictured;
    private bool _scrolls;
    private bool _entered;
    private bool _eraser;
    private bool _deep;

    internal AppKitPaneView(AppKitPaneHost host, PresentedPane pane) : base(CGRect.Empty) {
        _held = (host, pane);
        Drawn = new AppKitPaneLayer(() => CanDisplay, update => host.Ticked(this, update));
        (_spoken, _placed, WantsLayer) = (new AppKitAccessibilityTree(this, Sent), Slots(), true);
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

    internal AppKitPaneView(NativeHandle handle) : base(handle) {
        Drawn = new AppKitPaneLayer(static () => false, static update => update.Drawable.Dispose());
        (_spoken, _placed) = (new AppKitAccessibilityTree(this, Sent), Slots());
    }

    internal Option<(NSPanel Panel, AppKitHostView Seat)> Floated { get; init; }

    public PresentedPane Pane => _held.Map(static held => held.Pane).ValueUnsafe() ?? throw new ObjectDisposedException(nameof(AppKitPaneView));

    public Option<PaneRenderer> Renderer => _held.Bind(held => held.Host.Renderer(this));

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
        if (Window is not null) _held.Iter(static held => ignore(held.Host.Pace()));
    }

    // --- [PRESENTING]

    public void Show(PresentedPane pane) {
        PresentedPane prior = Pane;
        _held = _held.Map(held => (held.Host, pane));
        bool pictured = Pictured;
        if (_pictured != Some(pictured) || prior.Backdrops != pane.Backdrops) Back(pictured);
        else if (Samples && (prior.Frame != pane.Frame || prior.Clip != pane.Clip)) Drawn.Invalidate();
        Drawn.Show(pane.Painting, pane.Damage);
    }

    private bool Pictured => _held.Exists(held => held.Host.Pictured(this));

    private bool Samples => _glass.IsEmpty && _held.Exists(static held => held.Pane.Samples);

    private void Back(bool pictured) {
        bool drawn = _glass.IsEmpty;
        _pictured = pictured;
        _glass = AppKitBackdrop.Reconciled(_glass, Pane.Backdrops, Pane.Plane == PanePlane.Window, pictured);
        if (drawn != _glass.IsEmpty || Samples) Drawn.Invalidate();
    }

    internal void Restyle() => _held.Iter(held => {
        Back(Pictured);
        Drawn.Invalidate(releaseSurface: true);
        _ = held.Host.Laid(this);
    });

    public void Underlaid() => _held.Iter(held => {
        bool pictured = Pictured;
        if (_pictured != Some(pictured)) {
            Back(pictured);
            _ = held.Host.Laid(this);
            held.Host.Restack();
        } else if (Samples) {
            Drawn.Invalidate();
        }

        _ = held.Host.Pace();
    });

    public void Invalidate() => _held.Iter(held => {
        Drawn.Invalidate();
        _ = held.Host.Pace();
    });

    internal Unit Laid(NSView seat, Func<SKRect, Option<CGRect>> projected, float scale)
        => _held.Iter(held => {
            SKRect reach = Reach;
            _ = projected(reach).Iter(frame => {
                CGRect aligned = frame.IsEmpty ? frame : seat.BackingAlignedRect(frame, NSAlignmentOptions.AllEdgesOutward);
                NFloat top = seat.IsFlipped ? aligned.Y - frame.Y : frame.Bottom - aligned.Bottom;
                CGRect bounds = new(reach.Left + aligned.X - frame.X, reach.Top + top, aligned.Width, aligned.Height);
                CGSize pixels = new(Math.Round(aligned.Width * scale, MidpointRounding.ToEven), Math.Round(aligned.Height * scale, MidpointRounding.ToEven));
                if (Frame != aligned) Frame = aligned;
                if (Bounds != bounds) Bounds = bounds;
                if (AlphaValue != held.Pane.Opacity) AlphaValue = held.Pane.Opacity;
                Drawn.Sized(bounds, pixels, held.Pane.LocalClip.Native, scale);
            });
            _ = _glass.Iter(glass => projected(glass.Shape.Frame).Iter(frame => {
                float opacity = held.Pane.Opacity * glass.Shape.Opacity;
                glass.View.Hidden = opacity <= 0f || glass.Shape.Visible(held.Pane.LocalClip).IsNone;
                if (glass.View.Frame != frame) glass.View.Frame = frame;
                if (glass.View.AlphaValue != opacity) glass.View.AlphaValue = opacity;
            }));
            _ = _entering.Iter(open => {
                Option<CGRect> screen = this.Screened(Bounds.Skia);
                if (screen != _enteredAt) open.Context.InvalidateCharacterCoordinates();
                _enteredAt = screen;
            });
        });

    // --- [CONTROLS]

    public IO<Unit> Fill(Seq<AccessibilityNotice> notices)
        => IO.lift(() => _held.ToFin(Fault.Of(SkiaReason.Missing, nameof(AppKitPaneView))))
            .Bind(held => IO.lift(() => held.Host.Laid(this)).Bind(_ => _placed.Show(held.Pane)).Bind(_ => IO.lift(() => {
                Option<TextSession> entering = held.Host.Shown.Entering.Filter(session => session.Pane == held.Pane.Key);
                Enter(entering);
                return _spoken.Published(held.Pane.Accessibility, notices, entering, _placed.Controls.Map(static slot => slot.View));
            })));

    internal bool OwnsPlacedResponder(NSResponder responder)
        => responder is NSView view && toSeq(_placed.Controls.Values).Exists(slot => view.IsDescendantOf(slot.Clip));

    private PlacedControls<NativeSlot> Slots()
        => new(
            (key, at, node) => IO.lift(() => _held.ToFin(Fault.Of(SkiaReason.Missing, key))).Bind(held => held.Host.Native(key, node)
                .Transferring(made => IO.lift(NativeSlot () => {
                    NSView clip = new() { ClipsToBounds = true };
                    clip.AddSubview(made.View);
                    AddSubview(clip);
                    NativeSlot slot = new(clip, made.View, Removal(clip, made, held.Host));
                    _ = Slotted(slot, at);
                    return slot;
                }), static made => made.Removed)),
            static (slot, at) => IO.lift(() => Slotted(slot, at)),
            static slot => slot.Removed);

    private static IO<Unit> Removal(NSView clip, (NSView View, IO<Unit> Removed) made, AppKitPaneHost host)
        => Seq(IO.lift(clip.RemoveFromSuperview), IO.lift(made.View.RemoveFromSuperview), made.Removed, IO.lift(clip.Dispose)).RunEvery()
            .Catch(error => IO.lift(() => HostFaults.Recorded(nameof(NativeSlot.Removed), error, host.Faulted))).As();

    private static Unit Slotted(NativeSlot slot, (SKRect Frame, SKRect Clip) at) {
        slot.Clip.Hidden = at.Clip.IsEmpty;
        slot.Clip.Frame = at.Clip.Native;
        slot.View.Frame = new CGRect(at.Frame.Left - at.Clip.Left, at.Clip.Bottom - at.Frame.Bottom, at.Frame.Width, at.Frame.Height);
        return unit;
    }

    // --- [ACCESSIBILITY]

    public override NSObject[]? AccessibilityChildren => [.. _spoken.Children];

    public override NSAccessibilityElement[]? AccessibilityChildrenInNavigationOrder => _spoken.Navigation;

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
            AppKitPaneHost.Main.Post(() => {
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

    private bool Struck(NSEvent theEvent) => _held.Exists(held => held.Host.Struck(theEvent) || held.Host.Left(this, theEvent));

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
            _held.Iter(held => held.Host.Unfocused(this));
        }

        return resigned;
    }

    public override void KeyDown(NSEvent theEvent) {
        bool keypadFirst = MacKeys.Keypad(theEvent.KeyCode).IsSome && Session.Exists(static session => !session.IsComposing);
        bool taken = keypadFirst
            ? Struck(theEvent) || _entering.Exists(open => open.Context.HandleEvent(theEvent))
            : _entering.Exists(open => open.Context.HandleEvent(theEvent)) || Struck(theEvent);
        Routed(taken, theEvent, static (view, input) => view.KeyDown(input));
    }

    public override void KeyUp(NSEvent theEvent) => Routed(_held.Exists(held => held.Host.Released(theEvent)), theEvent, static (view, input) => view.KeyUp(input));

    public override void FlagsChanged(NSEvent theEvent) => Routed(taken: false, theEvent, static (view, input) => view.FlagsChanged(input));

    internal void ModifiersChanged(KeyModifiers modifiers)
        => (_pressed.Map(held => At(held.Event)) || _hovered)
            .Iter(at => ignore(Sent(new InputEvent.Hover(at) { Modifiers = modifiers })));

    // --- [COMMANDS]

    private bool Offers(InputAction act) => _spoken.FocusedNode.Exists(node => node.Offers(act));

    public override bool RespondsToSelector(Selector? sel)
        => base.RespondsToSelector(sel) && (sel is null || s_commands.Find(sel.Handle).ForAll(allowed => allowed(this)));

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

    private void Performed(InputAction act) => ignore(Sent(new InputEvent.Perform(act)));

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
            from text in AppKitPasteboard.Text(pboard)
            select Sent(session.Stamp(new InputEvent.Inserted(text)))).IfNone(noneValue: false);

    // --- [POINTER]

    private bool Takes(CGPoint local, Touches needed)
        => _held.Exists(held => held.Pane.Accepts(held.Pane.Staged(local.Skia), needed));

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

    public override void CursorUpdate(NSEvent theEvent) => _held.Iter(static held => held.Host.Cursor.Set());

    public override void MouseDown(NSEvent theEvent) => Pointed(theEvent, EditPhase.Begin, static (view, input) => view.MouseDown(input));

    public override void MouseDragged(NSEvent theEvent) => Pointed(theEvent, EditPhase.Step, static (view, input) => view.MouseDragged(input));

    public override void MouseUp(NSEvent theEvent) => Pointed(theEvent, EditPhase.Commit, static (view, input) => view.MouseUp(input));

    public override void RightMouseDown(NSEvent theEvent) => Pointed(theEvent, EditPhase.Begin, static (view, input) => view.RightMouseDown(input));

    public override void RightMouseDragged(NSEvent theEvent) => Pointed(theEvent, EditPhase.Step, static (view, input) => view.RightMouseDragged(input));

    public override void RightMouseUp(NSEvent theEvent) => Pointed(theEvent, EditPhase.Commit, static (view, input) => view.RightMouseUp(input));

    public override void OtherMouseDown(NSEvent theEvent) => Pointed(theEvent, EditPhase.Begin, static (view, input) => view.OtherMouseDown(input));

    public override void OtherMouseDragged(NSEvent theEvent) => Pointed(theEvent, EditPhase.Step, static (view, input) => view.OtherMouseDragged(input));

    public override void OtherMouseUp(NSEvent theEvent) => Pointed(theEvent, EditPhase.Commit, static (view, input) => view.OtherMouseUp(input));

    public override void MouseEntered(NSEvent theEvent) => Hovered(theEvent, over: true, static (view, input) => view.MouseEntered(input));

    public override void MouseMoved(NSEvent theEvent) => Hovered(theEvent, over: true, static (view, input) => view.MouseMoved(input));

    public override void MouseExited(NSEvent theEvent) => Hovered(theEvent, over: false, static (view, input) => view.MouseExited(input));

    private void Hovered(NSEvent theEvent, bool over, Action<NSResponder, NSEvent> onward) {
        Option<SKPoint> prior = _hovered;
        SKPoint at = At(theEvent);
        _hovered = Some(at).Filter(point => over && _held.Exists(held => held.Pane.Accepts(point, Touches.None)));
        Routed((prior.IsSome || _hovered.IsSome) && Sent(theEvent, new InputEvent.Hover(_hovered)), theEvent, onward);
    }

    public override void ScrollWheel(NSEvent theEvent) {
        (NSEventPhase gesture, NSEventPhase momentum) = (theEvent.Phase, theEvent.MomentumPhase);
        bool owned = _scrolls && (gesture, momentum) is not ((NSEventPhase.MayBegin or NSEventPhase.Began, _) or (NSEventPhase.None, NSEventPhase.None));
        EditPhase phase = (gesture, momentum) switch {
            (NSEventPhase.Cancelled, _) or (_, NSEventPhase.Cancelled) => EditPhase.Cancel,
            (NSEventPhase.Ended, _) or (_, NSEventPhase.Ended) => EditPhase.Commit,
            (NSEventPhase.Began or NSEventPhase.Changed, NSEventPhase.None) when !owned => EditPhase.Begin,
            _ => EditPhase.Step,
        };
        bool taken = gesture is not NSEventPhase.MayBegin && (owned || momentum is NSEventPhase.None)
            && Sent(theEvent, new InputEvent.Scroll(phase, At(theEvent), new Vector2(-(float)theEvent.ScrollingDeltaX, -(float)theEvent.ScrollingDeltaY)) {
                Coasting = momentum is not NSEventPhase.None,
                Precise = theEvent.HasPreciseScrollingDeltas,
                IsDirectionInvertedFromDevice = theEvent.IsDirectionInvertedFromDevice,
            });
        _scrolls = gesture is not NSEventPhase.Cancelled && momentum is not (NSEventPhase.Cancelled or NSEventPhase.Ended)
            && (owned || (taken && gesture is NSEventPhase.Began or NSEventPhase.Changed));
        Routed(taken || owned, theEvent, static (view, input) => view.ScrollWheel(input));
    }

    public override void MagnifyWithEvent(NSEvent theEvent)
        => Routed(Sent(theEvent, new InputEvent.Magnify(theEvent.GesturePhase, At(theEvent), (float)theEvent.Magnification)), theEvent, static (view, input) => view.MagnifyWithEvent(input));

    public override void RotateWithEvent(NSEvent theEvent)
        => Routed(Sent(theEvent, new InputEvent.Rotate(theEvent.GesturePhase, At(theEvent), float.DegreesToRadians(theEvent.Rotation))), theEvent, static (view, input) => view.RotateWithEvent(input));

    public override void PressureChange(NSEvent pressureChangeEvent) {
        bool deep = pressureChangeEvent.Stage is 2 && pressureChangeEvent.StageTransition > 0;
        bool crossed = deep && !_deep;
        _deep = deep || (_deep && pressureChangeEvent.Stage is 2);
        _pressed = _pressed.Filter(_ => !crossed);
        if (crossed) _ = Sent(pressureChangeEvent, new InputEvent.Pointer(EditPhase.Cancel, At(pressureChangeEvent), PointerButton.Primary, 0));
        Routed(crossed ? Sent(pressureChangeEvent, new InputEvent.Perform(InputAction.ShowMenu) { At = At(pressureChangeEvent) })
            : Stroked(pressureChangeEvent, new Stylus(Fraction.Clamped(pressureChangeEvent.Pressure), Vector2.Zero, _eraser)),
            pressureChangeEvent, static (view, input) => view.PressureChange(input));
    }

    public override void TabletPoint(NSEvent theEvent) => Routed(Stroked(theEvent, theEvent.Pen(_eraser)), theEvent, static (view, input) => view.TabletPoint(input));

    public override void TabletProximity(NSEvent theEvent) {
        _eraser = theEvent.PointingDeviceType is NSPointingDeviceType.Eraser;
        base.TabletProximity(theEvent);
    }

    private SKPoint At(NSEvent theEvent) => At(theEvent.LocationInWindow);

    private SKPoint At(CGPoint windowed) {
        SKPoint at = ConvertPointFromView(windowed, aView: null).Skia;
        return _held.Map(held => held.Pane.Staged(at)).IfNone(at);
    }

    private bool Sent(InputEvent input) => _held.Exists(held => held.Host.Sent(held.Pane.Key, input));

    private bool Sent(NSEvent theEvent, InputEvent input) => Sent(input with { Modifiers = theEvent.ModifierFlags.KeyModifiers });

    private bool Stroked(NSEvent theEvent, Stylus stylus)
        => Sent(theEvent, new InputEvent.Pointer(EditPhase.Step, At(theEvent), PointerButton.Primary, 0) { Stylus = stylus });

    private void Pointed(NSEvent theEvent, EditPhase phase, Action<NSResponder, NSEvent> onward) {
        NSEventSubtype kind = (NSEventSubtype)theEvent.Subtype;
        _eraser = kind is NSEventSubtype.TabletProximity ? theEvent.PointingDeviceType is NSPointingDeviceType.Eraser : _eraser;
        Option<(PointerButton Button, NSEvent Event)> prior = _pressed;
        Option<PointerButton> captured = prior.Filter(held => held.Event.ButtonNumber == theEvent.ButtonNumber).Map(static held => held.Button);
        PointerButton button = captured.Filter(_ => phase != EditPhase.Begin).IfNone(theEvent.Button);
        bool owns = phase == EditPhase.Begin ? prior.IsNone : captured.IsSome;
        _deep = _deep && (!owns || phase == EditPhase.Step);
        _pressed = !owns ? prior : phase == EditPhase.Commit ? None : Some((button, theEvent));
        bool taken = Sent(theEvent, new InputEvent.Pointer(phase, At(theEvent), button, (int)theEvent.ClickCount) {
            Stylus = kind is NSEventSubtype.TabletPoint ? Some(theEvent.Pen(_eraser)) : None,
        });
        _pressed = owns && !taken && phase == EditPhase.Begin ? prior : _pressed;
        Routed(taken || captured.IsSome, theEvent, onward);
    }

    internal void CancelInput() {
        (Option<(PointerButton Button, NSEvent Event)> pressed, Option<SKPoint> hovered, bool scrolls) = (_pressed, _hovered, _scrolls);
        (_pressed, _hovered, _scrolls, _deep) = (None, None, false, false);
        if (scrolls) _ = Sent(new InputEvent.Scroll(EditPhase.Cancel, hovered.IfNone(SKPoint.Empty), Vector2.Zero));
        pressed.Iter(held => ignore(Sent(new InputEvent.Pointer(EditPhase.Cancel, At(held.Event), held.Button, 0))));
        hovered.Iter(_ => ignore(Sent(new InputEvent.Hover(None))));
    }

    private void Routed(bool taken, NSEvent theEvent, Action<NSResponder, NSEvent> onward)
        => _held.Filter(_ => !taken).Bind(held => held.Host.Below(this, theEvent) || Optional(NextResponder)).Iter(view => onward(view, theEvent));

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

    public IO<Unit> Closed
        => (Seq(IO.lift(Emptied), _placed.Released, IO.lift(RemoveFromSuperview), IO.lift(() => AppKitPaneHost.Main.Post(Dispose)))
            + Floated.ToSeq().Bind(static floated => Seq(
                IO.lift(() => Optional(floated.Panel.ParentWindow).Iter(parent => parent.RemoveChildWindow(floated.Panel))),
                IO.lift(floated.Panel.Close),
                IO.lift(() => AppKitPaneHost.Main.Post(() => {
                    floated.Panel.ContentView = null;
                    floated.Seat.Dispose();
                    floated.Panel.Dispose();
                }))))).RunEvery();

    private void Emptied() {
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
