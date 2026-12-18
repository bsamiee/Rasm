using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Eto.Forms;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Eto.Input;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitPaneView : NSView {

    // --- [STATE]

    private static readonly SKColorSpace s_displayP3 = SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Srgb, SKColorSpaceXyz.DisplayP3);
    private static readonly SKColorSpace s_linearP3 = SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Linear, SKColorSpaceXyz.DisplayP3);

    private static readonly HashMap<char, ConsoleKey> s_named = HashMap(
        ('\r', ConsoleKey.Enter), ('\u0003', ConsoleKey.Enter), ('\t', ConsoleKey.Tab), ('\u0019', ConsoleKey.Tab), ('\u001b', ConsoleKey.Escape), (' ', ConsoleKey.Spacebar),
        ('\u007f', ConsoleKey.Backspace), ((char)NSFunctionKey.Delete, ConsoleKey.Delete),
            ((char)NSFunctionKey.Insert, ConsoleKey.Insert), ((char)NSFunctionKey.Home, ConsoleKey.Home),
        ((char)NSFunctionKey.End, ConsoleKey.End), ((char)NSFunctionKey.PageUp, ConsoleKey.PageUp), ((char)NSFunctionKey.PageDown, ConsoleKey.PageDown),
        ((char)NSFunctionKey.LeftArrow, ConsoleKey.LeftArrow), ((char)NSFunctionKey.RightArrow, ConsoleKey.RightArrow), ((char)NSFunctionKey.UpArrow, ConsoleKey.UpArrow),
        ((char)NSFunctionKey.DownArrow, ConsoleKey.DownArrow));

    private readonly Option<(AppKitPaneHost Host, Key Key)> _held;
    private readonly CAMetalLayer _metal = new() { FramebufferOnly = false, Opaque = false };
    private readonly CALayer _mask = new() { BackgroundColor = new CGColor(0, 1) };
    private PlacedControls<(Control Control, NSView Clip, NSView View)> _placed;
    private Seq<TouchShape> _touches;
    private Option<Painting> _painting;
    private Option<AppKitBackdrop> _backdrop;
    private Option<AccessibilityTree> _tree;
    private HashMap<Key, AppKitAccessibility> _elements;
    private Seq<NSObject> _spoken;
    private Option<(AppKitTextInput Client, NSTextInputContext Context)> _entering;
    private Option<(PointerButton Button, NSEvent Event)> _dragged;
    private Option<SKPoint> _hovered;
    private SKRect _frame;
    private SKRect _clip;
    private float _opacity = 1f;
    private Seq<BackdropShape> _sampling;
    private bool _eraser;
    private bool _deep;
    private bool _presenting;
    private bool _dirty;
    private int _references = 1;

    internal AppKitPaneView(AppKitPaneHost host, Key key) : base(CGRect.Empty) {
        (_held, _placed, WantsLayer) = ((host, key), Slots(), true);
        PressureConfiguration = new NSPressureConfiguration(NSPressureBehavior.PrimaryDeepClick);
    }

    internal AppKitPaneView(NativeHandle handle) : base(handle) => _placed = Slots();

    internal bool Focused { get; set; }

    internal bool Stale => _dirty && !_presenting && _painting.IsSome && _opacity > 0f && !_clip.IsEmpty && !VisibleRect().IsEmpty
        && !IsHiddenOrHasHiddenAncestor && Window is { IsVisible: true, IsMiniaturized: false } window
        && window.OcclusionState.HasFlag(NSWindowOcclusionState.Visible);

    internal bool Shifted { get; private set; }

    internal NSView Root => _backdrop.Map(static NSView (held) => held.View).IfNone(this);

    internal float Spacing => _backdrop.Map(static held => held.Spacing).IfNone(0f);

    internal IO<Unit> Released => _placed.Released;

    internal SKRect Area {
        get {
            SKRect reach = Reach;
            return SKRect.Create(_frame.Left + reach.Left, _frame.Top + reach.Top, reach.Width, reach.Height);
        }
    }

    private SKRect Reach => _painting.Filter(_ => _backdrop.IsNone).Map(static painting => painting.Bounds).IfNone(() => SKRect.Create(_frame.Size));

    public override bool IsFlipped => true;

    public override bool WantsUpdateLayer => true;

    public override CALayer MakeBackingLayer() => _metal;

    internal static (MTLPixelFormat Pixels, NSString Space, SKColorType Color, SKColorSpace? Skia) Formatted(bool extended)
        => extended switch {
            false => (MTLPixelFormat.BGRA8Unorm, CGColorSpaceNames.DisplayP3, SKColorType.Bgra8888, s_displayP3),
            true => (MTLPixelFormat.RGBA16Float, CGColorSpaceNames.ExtendedLinearDisplayP3, SKColorType.RgbaF16, s_linearP3),
        };

    // --- [CHANGES]

    internal Unit Moved(SKRect frame, SKRect clip, float opacity) {
        _dirty |= !_sampling.IsEmpty && (_frame != frame || _clip != clip);
        (_frame, _clip, _opacity) = (frame, clip, opacity);
        return unit;
    }

    internal Unit Laid(NSView seat, CGRect frame, float scale) {
        SKRect reach = Reach;
        NSView root = Root;
        bool embedded = !ReferenceEquals(root, this);
        CGRect aligned = embedded || frame.IsEmpty ? frame : seat.BackingAlignedRect(frame, NSAlignmentOptions.AllEdgesOutward);
        NFloat top = seat.IsFlipped ? aligned.Y - frame.Y : frame.Bottom - aligned.Bottom;
        CGRect bounds = new(reach.Left + aligned.X - frame.X, reach.Top + top, aligned.Width, aligned.Height);
        CGSize pixels = embedded
            ? new(Math.Ceiling(aligned.Width * scale), Math.Ceiling(aligned.Height * scale))
            : new(Math.Round(aligned.Width * scale, MidpointRounding.ToEven), Math.Round(aligned.Height * scale, MidpointRounding.ToEven));
        bool resized = Bounds != bounds || _metal.DrawableSize != pixels || _metal.ContentsScale != scale;
        if (root.Frame != aligned) root.Frame = aligned;
        if (root.AlphaValue != _opacity) root.AlphaValue = _opacity;
        if (embedded) {
            if (AlphaValue != 1f) AlphaValue = 1f;
            if (Frame != root.Bounds) Frame = root.Bounds;
        }

        if (Bounds != bounds) Bounds = bounds;
        CGRect clip = new(_clip.Left - _frame.Left, _clip.Top - _frame.Top, _clip.Width, _clip.Height);
        if (_mask.Frame != clip) _mask.Frame = clip;
        _metal.Mask = _mask;
        if (resized) {
            _metal.ContentsScale = scale;
            _metal.DrawableSize = pixels;
            InvalidateGeometry();
        }

        return unit;
    }

    private void InvalidateGeometry() => (_dirty, Shifted) = (true, true);

    internal void Painted(Painting painting) {
        Some(painting.Extended).Filter(extended => _painting.ForAll(prior => prior.Extended != extended)).Iter(extended => {
            (MTLPixelFormat pixels, NSString space, _, _) = Formatted(extended);
            using CGColorSpace? colors = CGColorSpace.CreateWithName(space);
            _metal.PixelFormat = pixels;
            _metal.ColorSpace = colors;
            _metal.WantsExtendedDynamicRangeContent = extended;
            InvalidateGeometry();
        });
        (_painting, _dirty) = (painting, true);
    }

    internal Unit Backed(Seq<BackdropShape> shapes) {
        _backdrop = AppKitBackdrop.Reconciled(_backdrop, shapes, _frame.Size, this);
        _sampling = _backdrop.IsSome ? [] : shapes.Filter(static shape => shape.Backdrop is Backdrop.Blur or Backdrop.Glass).Strict();
        _dirty = true;
        return unit;
    }

    internal void RedrawBackdrop() => _dirty |= !_sampling.IsEmpty;

    internal Unit Touched(Seq<TouchShape> shapes) => ignore(_touches = shapes);

    internal bool Takes(CGPoint at, Touches needed)
        => _opacity > 0f && _clip.Contains((float)at.X + _frame.Left, (float)at.Y + _frame.Top)
            && _touches.Exists(shape => shape.Takes.HasFlag(needed) && shape.Holds(new SKPoint((float)at.X, (float)at.Y)));

    internal NSView? Hit(NSView source, CGPoint point, Touches needed)
        => Superview is { } parent && !IsHiddenOrHasHiddenAncestor
            ? HitTest(parent.ConvertPointFromView(point, source)) switch {
                NSView found when !ReferenceEquals(found, this) || Takes(ConvertPointFromView(point, source), needed) => found,
                _ => null,
            }
            : null;

    internal Unit Spoke(AccessibilityTree tree, Seq<AccessibilityNotice> notices) {
        Seq<AccessibilityNode> nodes = tree.Flattened.Strict();
        HashMap<Key, AppKitAccessibility> kept = toHashMap(nodes.Map(node =>
            (node.Key, _elements.Find(node.Key).IfNone(() => new AppKitAccessibility(this, node.Key, Sent)))));
        Func<AccessibilityNode, NSObject> element = node => _placed.Controls.Find(node.Key).Map(static NSObject (slot) => slot.Control.View).IfNone(() => kept[node.Key]);
        HashMap<Key, AccessibilityNode> parents = tree.Parents;
        HashMap<Key, AccessibilityNode> keyed = toHashMap(nodes.Map(static node => (node.Key, node)));
        HashMap<Key, Seq<AccessibilityNode>> titled = toHashMap(nodes.Choose(static node => node.Spoken.LabelledBy.Map(label => (Label: label, Node: node)))
            .GroupBy(static held => held.Label).Select(static group => (group.Key, toSeq(group.Select(static held => held.Node)))));
        Option<TextSession> entering = _entering.Bind(static held => held.Client.Session);
        _elements.Filter((key, _) => !kept.ContainsKey(key)).Iter(static (_, gone) => gone.Dispose());
        (_tree, _elements, _spoken) = (tree, kept, tree.Roots.Map(element));
        nodes.Iter(node => {
            kept[node.Key].Voiced(node, parents.Find(node.Key).Map(element).IfNone(this), node.Children.Map(element), node.Spoken.LabelledBy.Bind(keyed.Find).Map(element),
                titled.Find(node.Key).IfNone([]).Map(element), entering, tree.Format);
        });
        return notices.Iter(notice => ignore(AppKitAccessibility.Posted(notice, this, key => kept.Find(key).Map(static NSObject (held) => held))));
    }

    internal IO<Unit> Placed(PaneChange.Placed placed) => _placed.Reconciled(placed, _tree).Bind(next => IO.lift(() => {
        bool changed = _placed.Controls.Count != next.Controls.Count || next.Controls.Exists((key, _) => !_placed.Controls.ContainsKey(key));
        _placed = next;
        return _tree.Filter(_ => changed).Iter(tree => ignore(Spoke(tree, [])));
    }));

    internal Unit Entered(Option<TextSession> session) {
        Option<(AppKitTextInput Client, NSTextInputContext Context)> kept = _entering.Filter(open => session.Exists(next =>
            open.Client.Session.Exists(prior => prior.Field == next.Field)));
        _entering.Filter(_ => kept.IsNone).Iter(static open => {
            open.Client.Detached();
            open.Context.DiscardMarkedText();
            open.Context.Deactivate();
            open.Context.Dispose();
            open.Client.Dispose();
        });
        _entering = session.Map(next => kept.Match(
            Some: open => {
                if (open.Client.Followed(next)) open.Context.DiscardMarkedText();
                open.Context.InvalidateCharacterCoordinates();
                return open;
            },
            None: () => {
                AppKitTextInput client = new(this, next, Sent, Struck);
                return (client, new NSTextInputContext(client));
            }));
        return unit;
    }

    internal Fin<Unit> Lifted(PaneChange.Lifted lifted, AppKitTransfer transfer, Option<NSImage> preview) {
        using NSImage? image = preview.ValueUnsafe();
        return _dragged.ToFin(Fault.Of(UIReason.Missing, lifted.Pane)).Bind(dragged => transfer.Begun(this, dragged.Event, lifted, preview));
    }

    internal Option<(AppKitPaneView Pane, ICAMetalDrawable Drawable, SKColorType Color, SKColorSpace? Space, Action<SKCanvas> Paint)> Framed(IMTLDevice device,
        Func<bool, Painter> painter, Func<SKRect, Option<(SKImage Image, SKRect Frame)>> underlay) {
        if (!device.Equals(_metal.Device)) _metal.Device = device;
        _metal.PresentsWithTransaction = Shifted;
        return _painting.Bind(painting => Optional(_metal.NextDrawable()).Map(drawable => {
            CGRect bounds = Bounds;
            float scaleX = drawable.Texture.Width / (float)bounds.Width;
            float scaleY = drawable.Texture.Height / (float)bounds.Height;
            (_, _, SKColorType color, SKColorSpace? space) = Formatted(painting.Extended);
            Action<SKCanvas> paint = canvas => {
                canvas.Scale(scaleX, scaleY);
                canvas.Translate(-(float)bounds.X, -(float)bounds.Y);
                SKRect clip = SKRect.Create(_clip.Location - _frame.Location, _clip.Size);
                Seq<SKRect> areas = _sampling.Choose(shape => shape.Sampling(clip)).Strict();
                Option<(SKImage Image, SKRect Frame)> backdrop =
                    from area in areas.Head.Map(first => areas.Tail.Fold(first, SKRect.Union))
                    from held in underlay(SKRect.Create(area.Location + _frame.Location, area.Size))
                    select (held.Image, SKRect.Create(held.Frame.Location - _frame.Location, held.Frame.Size));
                using SKImage? image = backdrop.Map(static held => held.Image).ValueUnsafe();
                painter(painting.Extended).Draw(canvas, painting, [], backdrop, _backdrop.IsSome).Run();
            };
            return (this, drawable, color, space, paint);
        }));
    }

    internal void Shown() {
        _references++;
        (_dirty, Shifted, _presenting) = (false, false, true);
    }

    internal void Finished(bool failed) {
        _presenting = false;
        _dirty |= failed;
        Relinquish();
    }

    internal void Relinquish() {
        if (--_references is 0) Dispose();
    }

    private PlacedControls<(Control Control, NSView Clip, NSView View)> Slots()
        => new(
            (slot, at, node) => IO.lift(() => _held.ToFin(Fault.Of(UIReason.Missing, slot))).Bind(held => held.Host.Native(slot, node)).Bind(control => IO.lift(() => {
                control.AttachNative();
                return Optional(Runtime.GetNSObject<NSView>(control.NativeHandle)).ToFin(Fault.Of(UIReason.Refused, slot))
                    .MapFail(error => fun(control.DetachNative)().Return(error)).Map(view => {
                        NSView clip = new() { ClipsToBounds = true };
                        clip.AddSubview(view);
                        AddSubview(clip);
                        return Slotted((control, clip, view), at);
                    });
            })),
            static (slot, at) => IO.lift(() => Slotted(slot, at)),
            static slot => IO.lift(() => {
                slot.Clip.RemoveFromSuperview();
                slot.Control.DetachNative();
                slot.Clip.Dispose();
            }));

    private static (Control Control, NSView Clip, NSView View) Slotted((Control Control, NSView Clip, NSView View) slot, (SKRect Frame, SKRect Clip) at) {
        slot.Clip.Frame = new CGRect(at.Clip.Left, at.Clip.Top, at.Clip.Width, at.Clip.Height);
        slot.View.Frame = new CGRect(at.Frame.Left - at.Clip.Left, at.Clip.Bottom - at.Frame.Bottom, at.Frame.Width, at.Frame.Height);
        return slot;
    }

    // --- [KEYS]

    internal static KeyModifiers Modifiers(NSEventModifierMask flags)
        => (flags.HasFlag(NSEventModifierMask.CommandKeyMask) ? KeyModifiers.Primary : KeyModifiers.None)
            | (flags.HasFlag(NSEventModifierMask.AlternateKeyMask) ? KeyModifiers.Option : KeyModifiers.None)
            | (flags.HasFlag(NSEventModifierMask.ShiftKeyMask) ? KeyModifiers.Shift : KeyModifiers.None)
            | (flags.HasFlag(NSEventModifierMask.ControlKeyMask) ? KeyModifiers.Control : KeyModifiers.None);

    internal static Option<(KeyName Key, KeyModifiers Modifiers)> Keyed(NSEvent theEvent)
        => theEvent.CharactersIgnoringModifiers switch {
            [var written, ..] => Some(((NSFunctionKey)written switch {
                >= NSFunctionKey.F1 and <= NSFunctionKey.F24 => ConsoleKey.F1 + (written - (char)NSFunctionKey.F1),
                _ => s_named.Find(written).Match(Some: static KeyName (named) => named, None: () => written),
            }, Modifiers(theEvent.ModifierFlags))),
            _ => None,
        };

    private bool Struck(NSEvent theEvent) => _held.Exists(held => held.Host.Chorded(theEvent));

    public override bool AcceptsFirstResponder() => Focused || _entering.IsSome;

    public override bool ResignFirstResponder() {
        bool resigned = base.ResignFirstResponder();
        _held.Filter(_ => resigned).Iter(held => held.Host.Unfocused(held.Key, this));
        return resigned;
    }

    public override NSTextInputContext? InputContext => _entering.Map(static held => held.Context).ValueUnsafe();

    public override void KeyDown(NSEvent theEvent) => Routed(_entering.Exists(held => held.Context.HandleEvent(theEvent)) || Struck(theEvent), theEvent, static (below, held) => below.KeyDown(held));

    public override void KeyUp(NSEvent theEvent)
        => Routed(_held.Exists(held => held.Host.Released(Modifiers(theEvent.ModifierFlags), theEvent.KeyCode)), theEvent, static (below, held) => below.KeyUp(held));

    public override void FlagsChanged(NSEvent theEvent) {
        _hovered.Iter(at => ignore(Sent(new InputEvent.Hover(at) { Modifiers = Modifiers(theEvent.ModifierFlags) })));
        Routed(taken: false, theEvent, static (below, held) => below.FlagsChanged(held));
    }

    // --- [POINTER]

    public override bool AcceptsFirstMouse(NSEvent? theEvent)
        => theEvent is { } press && (press.Type switch {
            NSEventType.LeftMouseDown => Takes(ConvertPointFromView(press.LocationInWindow, aView: null), PointerButton.Primary.Takes),
            NSEventType.RightMouseDown => Takes(ConvertPointFromView(press.LocationInWindow, aView: null), PointerButton.Secondary.Takes),
            NSEventType.OtherMouseDown => Takes(ConvertPointFromView(press.LocationInWindow, aView: null), PointerButton.Auxiliary.Takes),
            _ => false,
        });

    public override void UpdateTrackingAreas() {
        base.UpdateTrackingAreas();
        toSeq(TrackingAreas()).Filter(area => ReferenceEquals(area.Owner, this)).Iter(area => {
            RemoveTrackingArea(area);
            area.Dispose();
        });
        using NSTrackingArea tracked = new(
            Bounds,
            NSTrackingAreaOptions.MouseEnteredAndExited | NSTrackingAreaOptions.MouseMoved
                | NSTrackingAreaOptions.CursorUpdate | NSTrackingAreaOptions.ActiveAlways | NSTrackingAreaOptions.InVisibleRect,
            this,
            userInfo: null);
        AddTrackingArea(tracked);
    }

    public override void CursorUpdate(NSEvent theEvent) => _held.Iter(static held => held.Host.Pointer.Set());

    public override void MouseDown(NSEvent theEvent) => Pointed(theEvent, EditPhase.Begin, PointerButton.Primary, static (below, held) => below.MouseDown(held));

    public override void MouseDragged(NSEvent theEvent) => Pointed(theEvent, EditPhase.Step, PointerButton.Primary, static (below, held) => below.MouseDragged(held));

    public override void MouseUp(NSEvent theEvent) => Pointed(theEvent, EditPhase.Commit, PointerButton.Primary, static (below, held) => below.MouseUp(held));

    public override void RightMouseDown(NSEvent theEvent) => Pointed(theEvent, EditPhase.Begin, PointerButton.Secondary, static (below, held) => below.RightMouseDown(held));

    public override void RightMouseDragged(NSEvent theEvent) => Pointed(theEvent, EditPhase.Step, PointerButton.Secondary, static (below, held) => below.RightMouseDragged(held));

    public override void RightMouseUp(NSEvent theEvent) => Pointed(theEvent, EditPhase.Commit, PointerButton.Secondary, static (below, held) => below.RightMouseUp(held));

    public override void OtherMouseDown(NSEvent theEvent) => Pointed(theEvent, EditPhase.Begin, PointerButton.Auxiliary, static (below, held) => below.OtherMouseDown(held));

    public override void OtherMouseDragged(NSEvent theEvent) => Pointed(theEvent, EditPhase.Step, PointerButton.Auxiliary, static (below, held) => below.OtherMouseDragged(held));

    public override void OtherMouseUp(NSEvent theEvent) => Pointed(theEvent, EditPhase.Commit, PointerButton.Auxiliary, static (below, held) => below.OtherMouseUp(held));

    public override void MouseEntered(NSEvent theEvent) => Hovered(theEvent, At(theEvent.LocationInWindow), static (below, held) => below.MouseEntered(held));

    public override void MouseMoved(NSEvent theEvent) => Hovered(theEvent, At(theEvent.LocationInWindow), static (below, held) => below.MouseMoved(held));

    public override void MouseExited(NSEvent theEvent) => Hovered(theEvent, None, static (below, held) => below.MouseExited(held));

    private void Hovered(NSEvent theEvent, Option<SKPoint> at, Action<NSResponder, NSEvent> passed) {
        Option<SKPoint> prior = _hovered;
        _hovered = at.Filter(point => Takes(new CGPoint(point.X, point.Y), Touches.None));
        Routed((prior.IsSome || _hovered.IsSome) && Sent(new InputEvent.Hover(_hovered) { Modifiers = Modifiers(theEvent.ModifierFlags) }), theEvent, passed);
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
                Modifiers = Modifiers(theEvent.ModifierFlags),
            }))),
            theEvent,
            static (below, held) => below.ScrollWheel(held));

    public override void MagnifyWithEvent(NSEvent theEvent)
        => Routed(
            Sent(new InputEvent.Magnify(Phased(theEvent.Phase), At(theEvent.LocationInWindow), (float)theEvent.Magnification) { Modifiers = Modifiers(theEvent.ModifierFlags) }),
            theEvent,
            static (below, held) => below.MagnifyWithEvent(held));

    public override void RotateWithEvent(NSEvent theEvent)
        => Routed(
            Sent(new InputEvent.Rotate(Phased(theEvent.Phase), At(theEvent.LocationInWindow),
                float.DegreesToRadians(theEvent.Rotation)) { Modifiers = Modifiers(theEvent.ModifierFlags) }),
            theEvent,
            static (below, held) => below.RotateWithEvent(held));

    public override void PressureChange(NSEvent pressureChangeEvent) {
        SKPoint at = At(pressureChangeEvent.LocationInWindow);
        KeyModifiers modifiers = Modifiers(pressureChangeEvent.ModifierFlags);
        bool deep = pressureChangeEvent.Stage is 2 && pressureChangeEvent.StageTransition > 0;
        bool crossed = deep && !_deep;
        _deep = deep || (_deep && pressureChangeEvent.Stage is 2);
        _dragged = _dragged.Filter(_ => !crossed);
        Routed(
            crossed switch {
                true => ignore(Sent(new InputEvent.Pointer(EditPhase.Cancel, at, PointerButton.Primary, 0) { Modifiers = modifiers }))
                    .Return(Sent(new InputEvent.Perform(Act.ShowMenu, new Target.At(at)) { Modifiers = modifiers })),
                false => Stroked(at, modifiers, pressureChangeEvent.Pressure, Vector2.Zero),
            },
            pressureChangeEvent,
            static (below, held) => below.PressureChange(held));
    }

    public override void TabletPoint(NSEvent theEvent)
        => Routed(
            Stroked(At(theEvent.LocationInWindow), Modifiers(theEvent.ModifierFlags), theEvent.Pressure, new Vector2((float)theEvent.Tilt.X, (float)theEvent.Tilt.Y)),
            theEvent,
            static (below, held) => below.TabletPoint(held));

    public override void TabletProximity(NSEvent theEvent) {
        _eraser = theEvent.PointingDeviceType is NSPointingDeviceType.Eraser;
        base.TabletProximity(theEvent);
    }

    private static EditPhase Phased(NSEventPhase phase)
        => phase switch {
            NSEventPhase.Began or NSEventPhase.MayBegin => EditPhase.Begin,
            NSEventPhase.Ended => EditPhase.Commit,
            NSEventPhase.Cancelled => EditPhase.Cancel,
            _ => EditPhase.Step,
        };

    private SKPoint At(CGPoint windowed) {
        CGPoint local = ConvertPointFromView(windowed, aView: null);
        return new((float)local.X, (float)local.Y);
    }

    private bool Sent(InputEvent input) => _held.Exists(held => held.Host.Sent(new HostSignal.Received(held.Key, input)));

    private bool Stroked(SKPoint at, KeyModifiers modifiers, float pressure, Vector2 tilt)
        => Sent(new InputEvent.Pointer(EditPhase.Step, at, PointerButton.Primary, 0) { Stylus = new Stylus(Fraction.Clamped(pressure), tilt, _eraser), Modifiers = modifiers });

    private void Pointed(NSEvent theEvent, EditPhase phase, PointerButton button, Action<NSResponder, NSEvent> passed) {
        NSEventSubtype kind = (NSEventSubtype)theEvent.Subtype;
        _eraser = kind switch { NSEventSubtype.TabletProximity => theEvent.PointingDeviceType is NSPointingDeviceType.Eraser, _ => _eraser };
        Option<(PointerButton Button, NSEvent Event)> prior = _dragged;
        bool captured = prior.Exists(held => held.Button == button);
        bool owns = phase == EditPhase.Begin ? prior.IsNone : captured;
        _deep = _deep && (!owns || phase == EditPhase.Step);
        _dragged = (owns, phase) switch {
            (false, _) => prior,
            (true, var ending) when ending == EditPhase.Commit => None,
            (true, _) => Some((button, theEvent)),
        };
        bool taken = Sent(new InputEvent.Pointer(phase, At(theEvent.LocationInWindow), button, (int)theEvent.ClickCount) {
            Stylus = kind switch {
                NSEventSubtype.TabletPoint => new Stylus(Fraction.Clamped(theEvent.Pressure), new Vector2((float)theEvent.Tilt.X, (float)theEvent.Tilt.Y), _eraser),
                _ => Option<Stylus>.None,
            },
            Modifiers = Modifiers(theEvent.ModifierFlags),
        });
        _dragged = owns && !taken && phase == EditPhase.Begin ? prior : _dragged;
        Routed(taken || captured, theEvent, passed);
    }

    internal void CancelInput() {
        Option<(PointerButton Button, NSEvent Event)> drag = _dragged;
        Option<SKPoint> hover = _hovered;
        (_dragged, _hovered, _deep) = (None, None, false);
        drag.Iter(held => ignore(Sent(new InputEvent.Pointer(EditPhase.Cancel, At(held.Event.LocationInWindow), held.Button, 0))));
        hover.Iter(_ => ignore(Sent(new InputEvent.Hover(None))));
    }

    internal void CancelScroll() => ignore(Sent(new InputEvent.Scroll(EditPhase.Cancel, _hovered.IfNone(SKPoint.Empty), Vector2.Zero)));

    private void Routed(bool taken, NSEvent theEvent, Action<NSResponder, NSEvent> passed)
        => _held.Filter(_ => !taken).Bind(held => held.Host.Covered(this, theEvent)).Iter(below => passed(below, theEvent));

    // --- [DROPS]

    public override NSDragOperation DraggingEntered(INSDraggingInfo sender) => Dropped(sender, EditPhase.Begin);

    public override NSDragOperation DraggingUpdated(INSDraggingInfo sender) => Dropped(sender, EditPhase.Step);

    public override void DraggingExited(INSDraggingInfo? sender) => ignore(Optional(sender).Map(info => Dropped(info, EditPhase.Cancel)));

    public override bool PerformDragOperation(INSDraggingInfo sender) => Dropped(sender, EditPhase.Commit) is not NSDragOperation.None;

    private NSDragOperation Dropped(INSDraggingInfo sender, EditPhase phase)
        => (from held in _held
            from transfer in held.Host.Transfer.Read(sender.DraggingPasteboard)
            let local = ConvertPointFromView(sender.DraggingLocation, aView: null)
            where (phase == EditPhase.Cancel || Takes(local, Touches.Press)) &&
                Sent(new InputEvent.Drop(phase, new SKPoint((float)local.X, (float)local.Y), transfer) { Modifiers = Modifiers(NSEvent.CurrentModifierFlags) })
            select sender.DraggingSourceOperationMask & (NSDragOperation.Copy | NSDragOperation.Move | NSDragOperation.Generic)).IfNone(NSDragOperation.None);

    // --- [ACCESSIBILITY]

    public override NSObject[]? AccessibilityChildren {
        get => [.. _spoken];
        set => base.AccessibilityChildren = value;
    }

    // --- [RELEASE]

    protected override void Dispose(bool disposing) {
        if (disposing) ignore(Entered(None));
        _elements.Filter(_ => disposing).Iter(static (_, held) => held.Dispose());
        _backdrop.Filter(_ => disposing).Iter(static held => held.Dispose());
        (_entering, _backdrop) = (None, None);
        _elements = [];
        base.Dispose(disposing);
    }
}
