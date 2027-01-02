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
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

[Register]
internal sealed class AppKitPaneView : NSView, INSServicesMenuRequestor, ICAMetalDisplayLinkDelegate, IPaneView {
    private sealed record NativeSlot(NSView Clip, NSView View, IO<Unit> Removed);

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

    internal Option<(NSPanel Panel, AppKitHostView Seat)> Floated { get; init; }
    internal AppKitPaneLayer Drawn { get; }

    internal AppKitPaneView(AppKitPaneHost host, PresentedPane pane) : base(CGRect.Empty) {
        _held = (host, pane);
        Drawn = new AppKitPaneLayer(this);
        (_spoken, _placed, WantsLayer) = (new AppKitAccessibilityTree(this, Sent), Slots(), true);
        using NSPressureConfiguration pressure = new(NSPressureBehavior.PrimaryDeepClick);
        PressureConfiguration = pressure;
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
        Drawn = new AppKitPaneLayer(this);
        (_spoken, _placed) = (new AppKitAccessibilityTree(this, Sent), Slots());
    }

    private (AppKitPaneHost Host, PresentedPane Pane) Current {
        get {
            Option<(AppKitPaneHost Host, PresentedPane Pane)> held = _held;
            ObjectDisposedException.ThrowIf(held.IsNone, this);
            return held.ValueUnsafe();
        }
    }

    public PresentedPane Pane => Current.Pane;
    public Option<PaneRenderer> Renderer => _held.Bind(held => held.Host.Renderer(this));
    public float Scale => Current.Host.ScaleOf(this);
    public override bool IsFlipped => true;
    public override bool WantsUpdateLayer => true;
    internal Seq<NSView> Glass => _glass.Map(static held => held.View);
    internal float Spacing => _glass.Map(static held => held.Shape.Spacing).Max(0f);
    internal SKRect Reach => Drawn.Reach(_held.Map(static held => held.Pane.Frame.Size).IfNone(SKSize.Empty));
    internal bool Focusable => _spoken.Tree.Flattened.Exists(static node => node.Focusable);

    internal bool CanDisplay
        => _held.Exists(static held => held.Pane.Visible) && !VisibleRect().IsEmpty && !IsHiddenOrHasHiddenAncestor
            && Window is { IsVisible: true, IsMiniaturized: false } window
            && window.OcclusionState.HasFlag(NSWindowOcclusionState.Visible);

    private Option<TextSession> Session => _entering.Bind(static open => open.Client.Session);

    public override CALayer MakeBackingLayer() => Drawn.Layer;

    [Export("metalDisplayLink:needsUpdate:")]
    public void NeedsUpdate(CAMetalDisplayLink link, CAMetalDisplayLinkUpdate update)
        => _held.Filter(_ => Drawn.Accepts(link)).Match(
            Some: held => held.Host.Ticked(this, update),
            None: () => {
                update.Drawable.Dispose();
                link.Paused = true;
            });

    public override void ViewDidMoveToWindow() {
        base.ViewDidMoveToWindow();
        Drawn.Attached(Window is not null);
        if (Window is not null) _held.Iter(static held => ignore(held.Host.Pace()));
    }

    private bool Offers(InputAction act) => _spoken.FocusedNode.Exists(node => node.Offers(act));
    private bool Struck(NSEvent theEvent) => _held.Exists(held => held.Host.Struck(theEvent) || held.Host.Left(this, theEvent));
    private bool Sent(InputEvent input) => _held.Exists(held => held.Host.Sent(held.Pane.Key, input));
    private bool Sent(NSEvent theEvent, InputEvent input) => Sent(input with { Modifiers = theEvent.ModifierFlags.KeyModifiers });
    private SKPoint At(NSEvent theEvent) => At(theEvent.LocationInWindow);

    private SKPoint At(CGPoint windowed) {
        SKPoint at = ConvertPointFromView(windowed, aView: null).Skia;
        return _held.Map(held => held.Pane.Staged(at)).IfNone(at);
    }

    // --- [PRESENTING]

    public void Show(PresentedPane pane) {
        (AppKitPaneHost host, PresentedPane prior) = Current;
        _held = (host, pane);
        if (!Back(prior.Backdrops != pane.Backdrops) && _glass.IsEmpty && pane.Samples && (prior.Frame != pane.Frame || prior.Clip != pane.Clip)) Drawn.Invalidate();
        Drawn.Show(pane.Painting, pane.Damage);
    }

    public void Underlaid() => _held.Iter(held => {
        if (Back()) {
            _ = held.Host.Laid(this);
            held.Host.Restack();
        } else if (_glass.IsEmpty && held.Pane.Samples) {
            Drawn.Invalidate();
        }

        _ = held.Host.Pace();
    });

    public void Invalidate() => _held.Iter(held => {
        Drawn.Invalidate();
        _ = held.Host.Pace();
    });

    internal void Restyle() => _held.Iter(held => {
        _ = Back(force: true);
        Drawn.Invalidate(releaseSurface: true);
        _ = held.Host.Laid(this);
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

    private bool Back(bool force = false) {
        (AppKitPaneHost host, PresentedPane pane) = Current;
        if (_glass.IsEmpty && pane.Backdrops.IsEmpty) return false;
        bool pictured = host.Pictured(this);
        if (!force && _pictured == Some(pictured)) return false;
        Seq<(BackdropShape Shape, NSView View)> prior = _glass;
        bool supported = !DisplayChoice.Current.Contains(DisplayChoice.LessTransparency) && pane.Backdrops.ForAll(shape =>
            shape.Corners.Uniform.Exists(uniform => uniform is 0f || shape.Curve == CornerCurve.Continuous) && shape.Backdrop switch {
                Backdrop.Glass { Filters.IsEmpty: true, Sheet.IsNone: true } glass => glass.Style == GlassStyle.Regular || glass.Style == GlassStyle.Clear,
                Backdrop.Blur { Filters.IsEmpty: true } => !pictured,
                Backdrop.Solid or Backdrop.Blur or Backdrop.Glass => false,
            });
        _glass = supported ? pane.Backdrops.Map((shape, index) => Configured(shape, index).Map(view => (shape, view))).Strict()
            .Traverse(static effect => effect).As().BracketFail().Run() : [];
        _pictured = pictured;
        _ = prior.Choose((index, held) => index < _glass.Count && ReferenceEquals(held.View, _glass[index].View) ? None : Some(IO.lift(() => Removed(held.View))))
            .RunEvery().Run();
        if (prior.IsEmpty != _glass.IsEmpty || (_glass.IsEmpty && pane.Samples)) Drawn.Invalidate();
        return true;

        IO<NSView> Configured(BackdropShape shape, int index) {
            NSView? previous = prior.At(index).Map(static held => held.View).ValueUnsafe();
            float radius = shape.Corners.Uniform.IfNone(0f);
            if (shape.Backdrop is Backdrop.Glass glass)
                return Reused(static () => new NSGlassEffectView()).Map<NSView>(view => {
                    view.Style = glass.Style == GlassStyle.Clear ? NSGlassEffectViewStyle.Clear : NSGlassEffectViewStyle.Regular;
                    view.CornerRadius = radius;
                    using NSColor? tint = shape.Tint.Alpha.A is > 0d and < 1d ? AppKitAppearance.Tint(shape.Tint) : null;
                    view.TintColor = tint;
                    return view;
                });

            (NSVisualEffectMaterial material, NSVisualEffectState state) = host.Blur(shape);
            return Reused(static () => new NSVisualEffectView()).Map<NSView>(blur => {
                (blur.WantsLayer, blur.Material, blur.State) = (true, material, state);
                blur.BlendingMode = pane.Plane == PanePlane.Window ? NSVisualEffectBlendingMode.BehindWindow : NSVisualEffectBlendingMode.WithinWindow;
                Optional(blur.Layer).Iter(layer => (layer.CornerRadius, layer.CornerCurve, layer.MasksToBounds) = (radius, CACornerCurve.Continuous, radius > 0f));
                return blur;
            });

            IO<T> Reused<T>(Func<T> create) where T : NSView => previous is T view ? IO.pure(view) : use(create);
        }
    }

    private static void Removed(NSView view) {
        using (view) view.RemoveFromSuperview();
    }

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
            (key, at, node) => (from held in IO.lift(() => _held.ToFin(Fault.Of(SkiaReason.Missing, key)))
                                from clip in use(static () => new NSView(), Removed)
                                from made in use(held.Host.Native(key, node), static made => Seq(IO.lift(made.View.RemoveFromSuperview), made.Removed).RunEvery())
                                let slot = new NativeSlot(clip, made.View, Removal(clip, made, held.Host))
                                from placed in IO.lift(() => {
                                    clip.ClipsToBounds = true;
                                    clip.AddSubview(made.View);
                                    AddSubview(clip);
                                    return Slotted(slot, at);
                                })
                                select slot).BracketFail(),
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

    public override NSObject[]? AccessibilityChildren => _spoken.Children;
    public override NSAccessibilityElement[]? AccessibilityChildrenInNavigationOrder => AppKitAccessibilityTree.NavigationFor(_spoken.Children);

    public override NSObject GetAccessibilityHitTest(CGPoint point)
        => _spoken.HitTest(point).IfNone(() => base.GetAccessibilityHitTest(point));

    public override NSObject GetAccessibilityFocusedUIElement()
        => _spoken.Focused.IfNone(base.GetAccessibilityFocusedUIElement);

    // --- [TEXT]

    public override NSTextInputContext? InputContext => _entering.Map(static open => open.Context).ValueUnsafe();

    private void Enter(Option<TextSession> session) {
        if (!_entering.Exists(open => session.Exists(next => open.Client.Followed(open.Context, next)))) {
            _entering.Iter(open => {
                bool active = _entered;
                (_entering, _entered, _enteredAt) = (None, false, None);
                _ = Seq(IO.lift(open.Client.Detached), IO.lift(open.Context.DiscardMarkedText), active ? IO.lift(open.Context.Deactivate) : unitIO,
                    IO.lift(() => Posted(IO.lift(open.Context.Dispose), IO.lift(open.Client.Dispose)))).RunEvery().Run();
            });
            _entering = session.Map(next => use(() => new AppKitTextInput(this, next, Sent, Struck))
                .Map(client => (client, new NSTextInputContext(client))).BracketFail().Run());
        }

        Activate(Equals(Window?.FirstResponder, this));
    }

    private void Activate(bool active) {
        if (active == _entered || InputContext is not { } context) return;
        _entered = active;
        if (active) context.Activate();
        else context.Deactivate();
    }

    // --- [KEYS]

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
        bool taken = (keypadFirst && Struck(theEvent)) || InputContext?.HandleEvent(theEvent) is true || (!keypadFirst && Struck(theEvent));
        Below(theEvent, taken)?.KeyDown(theEvent);
    }

    public override void KeyUp(NSEvent theEvent) => Below(theEvent, _held.Exists(held => held.Host.Released(theEvent)))?.KeyUp(theEvent);
    public override void FlagsChanged(NSEvent theEvent) => Below(theEvent)?.FlagsChanged(theEvent);

    internal void ModifiersChanged(KeyModifiers modifiers)
        => (_pressed.Map(held => At(held.Event)) || _hovered)
            .Iter(at => ignore(Sent(new InputEvent.Hover(at) { Modifiers = modifiers })));

    // --- [COMMANDS]

    public override bool RespondsToSelector(Selector? sel)
        => base.RespondsToSelector(sel) && (sel is null || AppKitTextInput.Commands.Find(sel.Handle)
            .ForAll(command => command is InputEvent.Perform action ? Offers(action.Action)
                : command is InputEvent.TextInput edit && AppKitTextInput.Revision(Session, edit).IsSome));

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
    public void Undo(NSObject? _) => ignore(AppKitTextInput.Revision(Session, new InputEvent.TextInput.Undo()).Exists(Sent));

    [Export("redo:")]
    public void Redo(NSObject? _) => ignore(AppKitTextInput.Revision(Session, new InputEvent.TextInput.Redo()).Exists(Sent));

    private void Performed(InputAction act) => ignore(Sent(new InputEvent.Perform(act)));

    // --- [SERVICES]

    public override NSObject ValidRequestorForSendType(string? sendType, string? returnType)
        => Session.IsSome && Seq((Kind: sendType, Action: InputAction.Copy), (Kind: returnType, Action: InputAction.Paste))
            .ForAll(asked => string.IsNullOrEmpty(asked.Kind) || (AppKitPasteboard.IsText(asked.Kind) && Offers(asked.Action)))
                ? this : base.ValidRequestorForSendType(sendType, returnType);

    [Export("writeSelectionToPasteboard:types:")]
    public bool WriteSelectionToPasteboard(NSPasteboard pboard, string[] types)
        => types.Any(AppKitPasteboard.IsText) && Session.Exists(session => !session.Rules.Secret && session.Selection.HasSelection
            && AppKitPasteboard.Write(pboard, session.Selection.Selected));

    [Export("readSelectionFromPasteboard:")]
    public bool ReadSelectionFromPasteboard(NSPasteboard pboard)
        => (from session in Session
            where !session.ReadOnly
            from text in AppKitPasteboard.Text(pboard)
            select Sent(session.Stamp(new InputEvent.TextInput.Paste(text)))).IfNone(noneValue: false);

    // --- [POINTER]

    public override bool MouseDownCanMoveWindow => false;

    public override bool AcceptsFirstMouse(NSEvent? theEvent)
        => theEvent is { } press && Takes(ConvertPointFromView(press.LocationInWindow, aView: null), press.Needed);

    public override void CursorUpdate(NSEvent theEvent) => _held.Iter(static held => held.Host.Cursor.Set());

    public override void MouseDown(NSEvent theEvent) => Pointed(theEvent, EditPhase.Begin)?.MouseDown(theEvent);
    public override void MouseDragged(NSEvent theEvent) => Pointed(theEvent, EditPhase.Step)?.MouseDragged(theEvent);
    public override void MouseUp(NSEvent theEvent) => Pointed(theEvent, EditPhase.Commit)?.MouseUp(theEvent);
    public override void MouseCancelled(NSEvent mouseEvent) => Below(mouseEvent, CancelPress(mouseEvent))?.MouseCancelled(mouseEvent);

    public override void RightMouseDown(NSEvent theEvent) => Pointed(theEvent, EditPhase.Begin)?.RightMouseDown(theEvent);
    public override void RightMouseDragged(NSEvent theEvent) => Pointed(theEvent, EditPhase.Step)?.RightMouseDragged(theEvent);
    public override void RightMouseUp(NSEvent theEvent) => Pointed(theEvent, EditPhase.Commit)?.RightMouseUp(theEvent);

    public override void OtherMouseDown(NSEvent theEvent) => Pointed(theEvent, EditPhase.Begin)?.OtherMouseDown(theEvent);
    public override void OtherMouseDragged(NSEvent theEvent) => Pointed(theEvent, EditPhase.Step)?.OtherMouseDragged(theEvent);
    public override void OtherMouseUp(NSEvent theEvent) => Pointed(theEvent, EditPhase.Commit)?.OtherMouseUp(theEvent);

    public override void MouseEntered(NSEvent theEvent) => Hovered(theEvent)?.MouseEntered(theEvent);
    public override void MouseMoved(NSEvent theEvent) => Hovered(theEvent)?.MouseMoved(theEvent);
    public override void MouseExited(NSEvent theEvent) => Hovered(theEvent)?.MouseExited(theEvent);

    public override void ScrollWheel(NSEvent theEvent) {
        (NSEventPhase gesture, NSEventPhase momentum) = (theEvent.Phase, theEvent.MomentumPhase);
        bool owned = _scrolls && (gesture, momentum) is not ((NSEventPhase.MayBegin or NSEventPhase.Began, _) or (NSEventPhase.None, NSEventPhase.None));
        EditPhase phase = (gesture, momentum) switch {
            (NSEventPhase.Cancelled, _) or (_, NSEventPhase.Cancelled) => EditPhase.Cancel,
            (_, NSEventPhase.Began) => EditPhase.Begin,
            (NSEventPhase.Ended, _) or (_, NSEventPhase.Ended) => EditPhase.Commit,
            _ when owned => EditPhase.Preview,
            (NSEventPhase.Began or NSEventPhase.Changed, NSEventPhase.None) => EditPhase.Begin,
            _ => EditPhase.Step,
        };
        bool taken = gesture is not NSEventPhase.MayBegin && (owned || momentum is NSEventPhase.None)
            && Sent(theEvent, new InputEvent.Scroll(phase, At(theEvent), new Vector2(-(float)theEvent.ScrollingDeltaX, -(float)theEvent.ScrollingDeltaY)) {
                Coasting = momentum is not NSEventPhase.None || gesture is NSEventPhase.Ended,
                Precise = theEvent.HasPreciseScrollingDeltas,
                IsDirectionInvertedFromDevice = theEvent.IsDirectionInvertedFromDevice,
            });
        _scrolls = gesture is not NSEventPhase.Cancelled && momentum is not (NSEventPhase.Cancelled or NSEventPhase.Ended)
            && (owned || (taken && gesture is NSEventPhase.Began or NSEventPhase.Changed));
        Below(theEvent, taken || owned)?.ScrollWheel(theEvent);
    }

    public override void MagnifyWithEvent(NSEvent theEvent)
        => Below(theEvent, Sent(theEvent, new InputEvent.Magnify(theEvent.GesturePhase, At(theEvent), (float)theEvent.Magnification)))?.MagnifyWithEvent(theEvent);

    public override void RotateWithEvent(NSEvent theEvent)
        => Below(theEvent, Sent(theEvent, new InputEvent.Rotate(theEvent.GesturePhase, At(theEvent), float.DegreesToRadians(theEvent.Rotation))))?.RotateWithEvent(theEvent);

    public override void SmartMagnify(NSEvent withEvent) => Below(withEvent)?.SmartMagnify(withEvent);
    public override void SwipeWithEvent(NSEvent theEvent) => Below(theEvent)?.SwipeWithEvent(theEvent);

    public override void PressureChange(NSEvent pressureChangeEvent) {
        bool deep = pressureChangeEvent.Stage is 2 && pressureChangeEvent.StageTransition > 0 && _pressed.Exists(static held => held.Button == PointerButton.Primary);
        if (deep) _ = CancelPress(pressureChangeEvent);
        bool taken = deep ? _held.Exists(held => Sent(pressureChangeEvent, new InputEvent.Perform(held.Host.DeepClick) { At = At(pressureChangeEvent) }))
            : Stroked(pressureChangeEvent, new Stylus(Fraction.Clamped(pressureChangeEvent.Pressure), Vector2.Zero, Eraser: false));
        Below(pressureChangeEvent, taken)?.PressureChange(pressureChangeEvent);
    }

    public override void TabletPoint(NSEvent theEvent) => Below(theEvent, Stroked(theEvent, theEvent.Pen(_eraser)))?.TabletPoint(theEvent);

    public override void TabletProximity(NSEvent theEvent) {
        _eraser = theEvent.Erasing;
        Below(theEvent)?.TabletProximity(theEvent);
    }

    internal NSView? Hit(NSView source, CGPoint point, Touches needed)
        => _held.Exists(static held => held.Pane.Visible) && ReferenceEquals(Superview, source) && !IsHiddenOrHasHiddenAncestor
            ? HitTest(point) switch {
                NSView found when !ReferenceEquals(found, this) || Takes(ConvertPointFromView(point, source), needed) => found,
                _ => null,
            }
            : null;

    internal void CancelInput() {
        (Option<SKPoint> hovered, bool scrolls) = (_hovered, _scrolls);
        (_hovered, _scrolls, _eraser) = (None, false, false);
        _ = CancelPress();
        CancelDrop();
        if (scrolls) _ = Sent(new InputEvent.Scroll(EditPhase.Cancel, hovered.IfNone(SKPoint.Empty), Vector2.Zero));
        hovered.Iter(_ => ignore(Sent(new InputEvent.Hover(None))));
    }

    private bool CancelPress(NSEvent? current = null) {
        Option<(PointerButton Button, NSEvent Event)> pressed = _pressed;
        _pressed = None;
        pressed.Iter(held => ignore(Sent(new InputEvent.Pointer(EditPhase.Cancel, At(current ?? held.Event), held.Button, 0) {
            Modifiers = current?.ModifierFlags.KeyModifiers ?? KeyModifiers.None,
        })));
        return pressed.IsSome;
    }

    private bool Takes(CGPoint local, Touches needed)
        => _held.Exists(held => held.Pane.Accepts(held.Pane.Staged(local.Skia), needed));

    private NSResponder? Hovered(NSEvent theEvent) {
        Option<SKPoint> prior = _hovered;
        _hovered = theEvent.Type is NSEventType.MouseExited ? None : Some(At(theEvent)).Filter(point => _held.Exists(held => held.Pane.Accepts(point, Touches.None)));
        return Below(theEvent, (prior.IsSome || _hovered.IsSome) && Sent(theEvent, new InputEvent.Hover(_hovered)));
    }

    private bool Stroked(NSEvent theEvent, Stylus stylus)
        => _pressed.Exists(held => Sent(theEvent, new InputEvent.Pointer(EditPhase.Step, At(theEvent), held.Button, 0) { Stylus = stylus }));

    private NSResponder? Pointed(NSEvent theEvent, EditPhase phase) {
        NSEventSubtype kind = (NSEventSubtype)theEvent.Subtype;
        if (kind is NSEventSubtype.TabletProximity) _eraser = theEvent.Erasing;
        Option<(PointerButton Button, NSEvent Event)> prior = _pressed;
        Option<PointerButton> captured = prior.Filter(held => held.Event.ButtonNumber == theEvent.ButtonNumber).Map(static held => held.Button);
        PointerButton button = captured.Filter(_ => phase != EditPhase.Begin).IfNone(theEvent.Button);
        bool owns = phase == EditPhase.Begin ? prior.IsNone : captured.IsSome;
        _pressed = !owns ? prior : phase == EditPhase.Commit ? None : Some((button, theEvent));
        bool taken = Sent(theEvent, new InputEvent.Pointer(phase, At(theEvent), button, (int)theEvent.ClickCount) {
            Stylus = kind is NSEventSubtype.TabletPoint ? Some(theEvent.Pen(_eraser)) : None,
        });
        _pressed = owns && !taken && phase == EditPhase.Begin ? prior : _pressed;
        return Below(theEvent, taken || captured.IsSome);
    }

    private NSResponder? Below(NSEvent theEvent, bool taken = false)
        => taken ? null : _held.Bind(held => held.Host.Below(this, theEvent) || Optional(NextResponder)).ValueUnsafe();

    // --- [DRAGGING]

    public override NSDragOperation DraggingEntered(INSDraggingInfo sender) => Dropped(sender, EditPhase.Step);
    public override NSDragOperation DraggingUpdated(INSDraggingInfo sender) => Dropped(sender, EditPhase.Step);

    public override void DraggingExited(INSDraggingInfo? sender)
        => CancelDrop(Optional(sender).Map(static drag => drag.DraggingSequenceNumber));

    public override void DraggingEnded(INSDraggingInfo sender) => CancelDrop(sender.DraggingSequenceNumber);

    public override bool PerformDragOperation(INSDraggingInfo sender)
        => Dropped(sender, EditPhase.Commit) is not NSDragOperation.None;

    internal Fin<Unit> Drag(HostRequest.Drag request, Func<Fin<Option<NSImage>>> preview)
        => from pressed in _pressed.ToFin(Fault.Of(SkiaReason.Missing, request.Pane))
           from host in _held.Map(static held => held.Host).ToFin(Fault.Of(SkiaReason.Missing, request.Pane))
           from picture in preview()
           from begun in host.Dragging.Begun(this, pressed.Event, request, picture)
           select ignore(_pressed = None);

    private void CancelDrop(Option<nint> sequence = default)
        => _drop.Filter(held => sequence.ForAll(value => value == held.Sequence)).Iter(held => {
            _drop = None;
            _held.Iter(owner => owner.Host.Dragging.Finished(held.Sequence));
            _ = Sent(new InputEvent.Drop(EditPhase.Cancel, held.At, held.Transfer) { Modifiers = NSEvent.CurrentModifierFlags.KeyModifiers });
        });

    private NSDragOperation Dropped(INSDraggingInfo sender, EditPhase phase) {
        nint sequence = sender.DraggingSequenceNumber;
        SKPoint at = At(sender.DraggingLocation);
        if (_drop.Exists(held => held.Sequence != sequence)) CancelDrop();
        NSDragOperation allowed = sender.DraggingSourceOperationMask & (NSDragOperation.Copy | NSDragOperation.Move | NSDragOperation.Generic);
        KeyModifiers modifiers = NSEvent.CurrentModifierFlags.KeyModifiers;
        Option<DataTransfer> payload = _held.Filter(held => allowed is not NSDragOperation.None && held.Pane.Accepts(at, Touches.Press))
            .Bind(held => held.Host.Dragging.Read(sequence, sender.DraggingPasteboard));
        return payload.Match(
            Some: transfer => {
                _drop = phase == EditPhase.Commit ? None : Some((sequence, at, transfer));
                if (phase == EditPhase.Commit) _held.Iter(held => held.Host.Dragging.Finished(sequence));
                if (!Sent(new InputEvent.Drop(phase, at, transfer) { Modifiers = modifiers })) return NSDragOperation.None;
                bool move = allowed.HasFlag(NSDragOperation.Move);
                bool copy = allowed.HasFlag(NSDragOperation.Copy) && (!move || modifiers.HasFlag(KeyModifiers.Option) || transfer is not CarriedItems);
                return copy ? NSDragOperation.Copy : move ? NSDragOperation.Move : NSDragOperation.Generic;
            },
            None: () => {
                CancelDrop(sequence);
                return NSDragOperation.None;
            });
    }

    // --- [CLEANUP]

    public IO<Unit> Closed
        => (Seq(IO.lift(Emptied), _placed.Released, IO.lift(RemoveFromSuperview), IO.lift(() => Posted(IO.lift(Dispose))))
            + Floated.ToSeq().Bind(static floated => Seq(
                IO.lift(() => Optional(floated.Panel.ParentWindow).Iter(parent => parent.RemoveChildWindow(floated.Panel))),
                IO.lift(floated.Panel.Close),
                IO.lift(() => Posted(IO.lift(() => { floated.Panel.ContentView = null; }), IO.lift(floated.Seat.Dispose), IO.lift(floated.Panel.Dispose)))))).RunEvery();

    private static void Posted(params Seq<IO<Unit>> steps)
        => AppKitPaneHost.Main.Post(() => ignore(HostFaults.Observed(steps.RunEvery().RunSafe(), nameof(Closed), None)));

    private void Emptied() {
        Seq<IO<Unit>> releases = Seq(IO.lift(() => Enter(None)), IO.lift(_spoken.Clear)) + Glass.Map(static view => IO.lift(() => Removed(view)));
        _drop.Iter(held => _held.Iter(owner => owner.Host.Dragging.Finished(held.Sequence)));
        (_held, _glass, _drop, _pressed, _hovered) = (None, [], None, None, None);
        _ = releases.RunEvery().Run();
    }

    protected override void Dispose(bool disposing) {
        try {
            if (disposing) Drawn.Dispose();
        } finally {
            base.Dispose(disposing);
        }
    }
}
