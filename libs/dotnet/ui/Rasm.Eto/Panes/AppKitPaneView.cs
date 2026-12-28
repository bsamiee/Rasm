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
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Eto.Accessibility;
using Rasm.Eto.Input;
using Rasm.Eto.Rendering;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Parts;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Eto.Panes;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
[Register]
internal sealed class AppKitPaneView : NSView {
    private sealed class DisplayLinkProxy(WeakReference<AppKitPaneView> owner) : CAMetalDisplayLinkDelegate {
        public override void NeedsUpdate(CAMetalDisplayLink link, CAMetalDisplayLinkUpdate update) {
            if (owner.TryGetTarget(out AppKitPaneView? pane)) {
                pane.DisplayLinkUpdated(update);
                return;
            }

            update.Drawable.Dispose();
            link.Paused = true;
        }
    }

    private sealed record NativeSlot(Control Control, NSView Clip, NSView View);

    private const int MaxDamageRects = 16;

    private static readonly HashMap<nint, InputAction> s_commands = HashMap(
        (Selector.GetHandle("copy:"), InputAction.Copy), (Selector.GetHandle("cut:"), InputAction.Cut), (Selector.GetHandle("paste:"), InputAction.Paste),
        (Selector.GetHandle("delete:"), InputAction.Delete), (Selector.GetHandle("selectAll:"), InputAction.SelectAll));

    private static readonly HashMap<nint, Func<TextSession, bool>> s_revisions = HashMap<nint, Func<TextSession, bool>>(
        (Selector.GetHandle("undo:"), static session => session.CanUndo), (Selector.GetHandle("redo:"), static session => session.CanRedo));

    private readonly Option<(AppKitPaneHost Host, Key Key)> _held;
    private readonly CAMetalLayer _metal = new() { FramebufferOnly = false, Opaque = false, PresentsWithTransaction = false, ContentsGravity = CALayer.GravityTopLeft.ToString() };
    private readonly CALayer _mask = new() { BackgroundColor = new CGColor(0, 1) };
    private Option<CALayer> _fallbackLayer;
    private Option<(CAMetalDisplayLink Link, DisplayLinkProxy Proxy)> _metalLink;
    private readonly RetainedSurface _surface = new();
    private PlacedControls<NativeSlot> _placed;
    private Option<(Painting Painting, ResourceLease Lease)> _pending;
    private Option<(Painting Painting, ResourceLease Lease)> _current;
    private Option<AppKitBackdrop> _backdrop;
    private AppKitAccessibilityTree? _accessibility;
    private AppKitAccessibilityTree Accessibility => _accessibility ??= new(this, Sent);
    private Option<(AppKitTextInput Client, NSTextInputContext Context)> _entering;
    private Option<(PointerButton Button, NSEvent Event)> _dragged;
    private Option<(nint Sequence, SKPoint At, Transfer Transfer)> _drop;
    private Option<SKPoint> _hovered;
    private Seq<BackdropShape> _shapes;
    private Seq<BackdropShape> _sampling;
    private Seq<SKRect> _damage;
    private SKRect _frame;
    private SKRect _clip;
    private float _opacity = 1f;
    private float _scale = 1f;
    private bool _extended;
    private bool _fullDamage = true;
    private bool _wasHidden = true;
    private bool _contextActive;
    private Option<CGRect> _inputScreen;
    private bool _eraser;
    private bool _deep;
    private bool _presenting;
    private bool _dirty;
    private bool _released;
    private int _references = 1;

    internal bool Focused { get; set; }

    internal bool RasterFallback { get; private set; }

    internal AppKitPaneView(AppKitPaneHost host, Key key) : base(CGRect.Empty) {
        (_held, _placed, WantsLayer) = ((host, key), Slots(), true);
        PressureConfiguration = new NSPressureConfiguration(NSPressureBehavior.PrimaryDeepClick);
        using NSTrackingArea tracked = new(
            CGRect.Empty,
            NSTrackingAreaOptions.MouseEnteredAndExited | NSTrackingAreaOptions.MouseMoved
                | NSTrackingAreaOptions.CursorUpdate | NSTrackingAreaOptions.ActiveAlways | NSTrackingAreaOptions.InVisibleRect,
            this,
            userInfo: null);
        AddTrackingArea(tracked);
    }

    internal AppKitPaneView(NativeHandle handle) : base(handle) => _placed = Slots();

    internal bool HasMetalLink => _metalLink.IsSome && !RasterFallback && CanDisplay;

    internal bool CanDisplay
        => !_released && _opacity > 0f && !_clip.IsEmpty && !VisibleRect().IsEmpty
            && !IsHiddenOrHasHiddenAncestor
            && Window is { IsVisible: true, IsMiniaturized: false } window
            && window.OcclusionState.HasFlag(NSWindowOcclusionState.Visible);

    internal bool Stale {
        get {
            CGSize size = _metal.DrawableSize;
            return _dirty && !_presenting && (_pending.IsSome || _current.IsSome) && CanDisplay && size.Width >= 1 && size.Height >= 1;
        }
    }

    internal NSView Root => _backdrop.Map(static NSView (held) => held.View).IfNone(this);

    internal bool Focusable => _accessibility?.Tree.Flattened.Exists(static node => node.Focusable) is true;

    internal float Spacing => _backdrop.Map(static held => held.Spacing).IfNone(0f);

    internal IO<Unit> Released
        => IO.lift(() => {
            PlacedControls<NativeSlot> retired = _placed;
            _placed = Slots();
            return retired.Released;
        }).Flatten();

    internal SKRect Area {
        get {
            SKRect reach = Reach;
            return SKRect.Create(_frame.Left + reach.Left, _frame.Top + reach.Top, reach.Width, reach.Height);
        }
    }

    private SKRect Reach
        => (_pending || _current).Filter(_ => _backdrop.IsNone).Map(static held => held.Painting.Bounds).IfNone(() => SKRect.Create(_frame.Size));

    public override bool IsFlipped => true;

    public override bool WantsUpdateLayer => true;

    public override CALayer MakeBackingLayer() => _metal;

    // --- [BACKING]

    public override void ViewDidMoveToWindow() {
        base.ViewDidMoveToWindow();
        DetachMetalLink();
        if (Window is not null && !_released && !RasterFallback && OperatingSystem.IsMacOSVersionAtLeast(14, 0))
            _metalLink = GraphiteDevice.Shared.ToOption().Bind(TryAttachMetalLink);

        if (Window is null) {
            _wasHidden = true;
            InvalidateBacking(releaseSurfaces: false);
        } else {
            _held.Iter(static held => ignore(held.Host.SyncPacing()));
        }
    }

    [SupportedOSPlatform("macos14.0")]
    private unsafe Option<(CAMetalDisplayLink Link, DisplayLinkProxy Proxy)> TryAttachMetalLink(GraphiteDevice device)
        => Optional(NSRunLoopMode.Common.GetConstant()).Bind(mode => Try.lift(() => {
            NSRunLoop loop = NSRunLoop.Main;
            Selector schedule = new("addToRunLoop:forMode:");
            _metal.Device = device.Device;
            CAMetalDisplayLink link = new(_metal) { PreferredFrameLatency = 1f, Paused = true };
            DisplayLinkProxy proxy = new(new WeakReference<AppKitPaneView>(this));
            link.Delegate = proxy;
            delegate* unmanaged<nint, nint, nint, nint, void> add = (delegate* unmanaged<nint, nint, nint, nint, void>)link.GetMethodForSelector(schedule);
            add(link.Handle, schedule.Handle, loop.Handle, mode.Handle);
            GC.KeepAlive(mode);
            GC.KeepAlive(loop);
            return (link, proxy);
        }).Run().ToOption());

    private void DetachMetalLink() {
        _metalLink.Iter(static held => {
            held.Link.Paused = true;
            held.Link.Delegate = null;
            held.Link.Invalidate();
            held.Link.Dispose();
            held.Proxy.Dispose();
        });
        _metalLink = None;
    }

    internal Unit SyncClock(bool hostRunning) {
        bool visible = CanDisplay;
        if (visible && _wasHidden) {
            _wasHidden = false;
            InvalidateBacking(releaseSurfaces: false);
        } else if (!visible) {
            _wasHidden = true;
        }

        bool shouldRun = visible && !_presenting && !RasterFallback && (_dirty || hostRunning) && (_pending.IsSome || _current.IsSome || hostRunning);
        _metalLink.Iter(held => held.Link.Paused = !shouldRun);
        return unit;
    }

    private void DisplayLinkUpdated(CAMetalDisplayLinkUpdate update) {
        if (_released || RasterFallback || !CanDisplay || _presenting) {
            update.Drawable.Dispose();
            _metalLink.Iter(static held => held.Link.Paused = true);
            return;
        }

        _held.Match(
            Some: held => held.Host.MetalLinkTick(this, update),
            None: update.Drawable.Dispose);
    }

    internal Unit DisplayChanged(bool floating, bool hasUnderlay) {
        _ = Backed(_shapes, floating, hasUnderlay);
        InvalidateBacking(releaseSurfaces: true);
        return unit;
    }

    internal Unit InvalidateBacking(bool releaseSurfaces) {
        _fullDamage = true;
        _damage = [];
        _dirty |= _pending.IsSome || _current.IsSome;
        if (releaseSurfaces) ReleaseBackings();
        else _surface.Invalidate();

        return unit;
    }

    private void ReleaseBackings() => GraphiteDevice.ReleaseSurface(_surface);

    internal Unit EnterRasterFallback(Error error, Option<Action<Error>> faulted) {
        if (!RasterFallback) {
            _ = PaneHost.Recorded(nameof(AppKitPaneView), error, faulted);
            RasterFallback = true;
            DetachMetalLink();
            InvalidateBacking(releaseSurfaces: true);
        }

        return unit;
    }

    // --- [CHANGES]

    internal Unit Moved(SKRect frame, SKRect clip, float opacity) {
        if (!_sampling.IsEmpty && (_frame != frame || _clip != clip))
            InvalidateBacking(releaseSurfaces: false);
        if (_opacity <= 0f && opacity > 0f)
            InvalidateBacking(releaseSurfaces: false);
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
        _fallbackLayer.Iter(layer => {
            layer.Frame = _metal.Bounds;
            layer.ContentsScale = scale;
        });
        if (resized) {
            _scale = scale;
            _metal.ContentsScale = scale;
            _metal.DrawableSize = pixels;
            InvalidateBacking(releaseSurfaces: false);
        }

        _entering.Iter(open => {
            Option<CGRect> screen = Optional(Window).Map(window => window.ConvertRectToScreen(ConvertRectToView(bounds, aView: null)));
            if (resized || screen != _inputScreen) open.Context.InvalidateCharacterCoordinates();
            _inputScreen = screen;
        });
        return unit;
    }

    internal void Painted(Painting painting, Seq<SKRect> damage) {
        if ((_pending.IsNone && _current.IsNone) || painting.Extended != _extended) {
            _extended = painting.Extended;
            (MTLPixelFormat pixels, NSString space, _) = AppKitPixels.Format(painting.Extended);
            using CGColorSpace? colors = CGColorSpace.CreateWithName(space);
            _metal.PixelFormat = pixels;
            _metal.ColorSpace = colors;
            _metal.WantsExtendedDynamicRangeContent = painting.Extended;
            InvalidateBacking(releaseSurfaces: false);
        }

        (Painting Painting, ResourceLease Lease) next = (painting, painting.Retain());
        Option<(Painting Painting, ResourceLease Lease)> prior = _pending;
        _pending = Some(next);
        prior.Iter(static stale => stale.Lease.Dispose());
        AccumulateDamage(damage);
        _dirty = true;
    }

    private void AccumulateDamage(Seq<SKRect> incoming) {
        if (incoming.IsEmpty || _fullDamage || !_surface.Initialized) {
            _fullDamage = true;
            _damage = [];
            return;
        }

        Seq<SKRect> merged = (_damage + incoming).Strict();
        if (merged.Count > MaxDamageRects) {
            _fullDamage = true;
            _damage = [];
        } else {
            _damage = merged;
        }
    }

    internal Unit Backed(Seq<BackdropShape> shapes, bool floating, bool hasUnderlay) {
        bool hadNative = _backdrop.IsSome;
        _shapes = shapes;
        _backdrop = AppKitBackdrop.Reconciled(_backdrop, shapes, _frame.Size, this, floating, hasUnderlay);
        _sampling = _backdrop.IsSome ? [] : shapes.Filter(static shape => shape.Backdrop is Backdrop.Blur or Backdrop.Glass).Strict();
        if (hadNative != _backdrop.IsSome || !_sampling.IsEmpty)
            InvalidateBacking(releaseSurfaces: false);
        else
            _dirty = true;
        return unit;
    }

    internal void RedrawBackdrop() {
        if (!_sampling.IsEmpty) InvalidateBacking(releaseSurfaces: false);
    }

    internal bool Takes(CGPoint at, Touches needed)
        => _held.Exists(held => held.Host.Takes(held.Key, this, new SKPoint((float)at.X, (float)at.Y), needed));

    internal NSView? Hit(NSView source, CGPoint point, Touches needed)
        => Superview is { } parent && !IsHiddenOrHasHiddenAncestor
            ? HitTest(parent.ConvertPointFromView(point, source)) switch {
                NSView found when !ReferenceEquals(found, this) || Takes(ConvertPointFromView(point, source), needed) => found,
                _ => null,
            }
            : null;

    internal bool OwnsPlacedResponder(NSResponder responder)
        => responder is NSView view && toSeq(_placed.Controls.Values).Exists(slot => ReferenceEquals(view, slot.Control.View) || view.IsDescendantOf(slot.Control.Clip));

    // --- [PRESENTATION]

    internal Fin<Option<GraphiteDevice.FrameWork>> PrepareGpuFrame(
        GraphiteDevice device,
        Option<ICAMetalDrawable> suppliedDrawable,
        Func<bool, Painter> painter,
        Func<SKRect, Option<(SKImage Image, SKRect Frame)>> underlay)
        => Try.lift(Option<GraphiteDevice.FrameWork> () => {
            ICAMetalDrawable? acquired = suppliedDrawable.ValueUnsafe();
            try {
                if (!Stale) return None;
                if (!device.Device.Equals(_metal.Device)) _metal.Device = device.Device;

                CGSize expected = _metal.DrawableSize;
                if (expected.Width <= 0 || expected.Height <= 0) return None;
                acquired ??= _metal.NextDrawable();
                if (acquired is not { } drawable) return None;
                int width = (int)drawable.Texture.Width;
                int height = (int)drawable.Texture.Height;
                if (width != (int)expected.Width || height != (int)expected.Height) {
                    InvalidateBacking(releaseSurfaces: false);
                    return None;
                }

                CGRect bounds = Bounds;
                if (bounds.Width <= 0 || bounds.Height <= 0 || PromoteSnapshot().Map(static held => held.Painting).ValueUnsafe() is not { } painting)
                    return None;

                SKImageInfo format = AppKitPixels.Format(painting.Extended, new SKSizeI(width, height)).Image;

                Fin<Seq<ResourceLease>> Record(SKCanvas drawableCanvas) {
                    SKRect localClip = SKRect.Create(_clip.Location - _frame.Location, _clip.Size);
                    Seq<SKRect> areas = _sampling.Choose(shape => shape.Sampling(localClip)).Strict();
                    Option<(SKImage Image, SKRect Frame)> backdrop =
                        from area in areas.Head.Map(first => areas.Tail.Fold(first, SKRect.Union))
                        from held in underlay(SKRect.Create(area.Location + _frame.Location, area.Size))
                        select (held.Image, SKRect.Create(held.Frame.Location - _frame.Location, held.Frame.Size));
                    using SKImage? backdropImage = backdrop.Map(static held => held.Image).ValueUnsafe();
                    ResourceLease snapshot = painting.Retain();
                    return Try.lift(Fin<ResourceLease> () => PaintFrame(painting, format, bounds, painter, device.Generation,
                        info => SKSurface.Create(device.Recorder, info), backdrop, surface => {
                            using SKPaint copy = new() { BlendMode = SKBlendMode.Src };
                            drawableCanvas.Clear(SKColors.Transparent);
                            surface.Draw(drawableCanvas, 0f, 0f, copy);
                            return unit;
                        })).Run().Map(drawn => Seq(snapshot, drawn)).MapFail(error => fun(snapshot.Dispose)().Return(error));
                }

                GraphiteDevice.FrameWork owned = new(drawable, format.ColorType, format.ColorSpace, Record, Shown, failed => {
                    Finished(failed);
                    _held.Iter(static held => ignore(held.Host.SyncPacing()));
                });
                acquired = null;
                return Some(owned);
            } finally {
                acquired?.Dispose();
            }
        }).Run();

    internal Fin<Unit> PresentRaster(Func<bool, Painter> painter) {
        if (!Stale) return unit;
        CGRect bounds = Bounds;
        int width = (int)_metal.DrawableSize.Width;
        int height = (int)_metal.DrawableSize.Height;
        if (width <= 0 || height <= 0 || bounds.Width <= 0 || bounds.Height <= 0) return unit;
        if (PromoteSnapshot().Map(static held => held.Painting).ValueUnsafe() is not { } painting) return unit;
        using ResourceLease snapshot = painting.Retain();
        SKImageInfo format = AppKitPixels.Format(painting.Extended, new SKSizeI(width, height)).Image;
        return PaintFrame(painting, format, bounds, painter, 0L, static info => SKSurface.Create(info), None,
            surface => AppKitPixels.Read(surface, painting.Extended, Published))
            .Map(lease => {
                lease.Dispose();
                (_dirty, _fullDamage, _damage) = (false, false, []);
                return unit;
            });

        Unit Published(CGImage image) {
            CALayer layer = _fallbackLayer.IfNone(() => {
                CALayer created = new() { ContentsGravity = CALayer.GravityTopLeft.ToString() };
                _metal.InsertSublayer(created, 0);
                _fallbackLayer = Some(created);
                return created;
            });
            layer.Frame = _metal.Bounds;
            layer.ContentsScale = _scale;
            layer.Contents = image;
            return unit;
        }
    }

    private Fin<ResourceLease> PaintFrame(
        Painting painting, SKImageInfo format, CGRect bounds, Func<bool, Painter> painter,
        long generation, Func<SKImageInfo, SKSurface?> create, Option<(SKImage Image, SKRect Frame)> backdrop,
        Func<SKSurface, Fin<Unit>> present)
        => _surface.Present(generation, format, new SKRect((float)bounds.Left, (float)bounds.Top, (float)bounds.Right, (float)bounds.Bottom),
            _fullDamage ? [] : _damage, create,
            (canvas, damage) => painter(painting.Extended).DrawRetained(canvas, painting, damage, backdrop, _backdrop.IsSome).RunSafe(), present);

    private Option<(Painting Painting, ResourceLease Lease)> PromoteSnapshot() {
        _pending.Iter(next => {
            _current.Iter(static prior => prior.Lease.Dispose());
            _current = Some(next);
            _pending = None;
        });
        return _current;
    }

    internal void Shown() {
        _references++;
        (_dirty, _fullDamage, _damage, _presenting) = (false, false, [], true);
        _metalLink.Iter(static held => held.Link.Paused = true);
    }

    internal void Finished(bool failed) {
        _presenting = false;
        if (failed) {
            _dirty = true;
            _fullDamage = true;
            _damage = [];
        }

        Relinquish();
    }

    internal void Relinquish() {
        if (--_references is 0) Dispose();
    }

    // --- [ACCESSIBILITY]

    internal Unit PublishAccessibility(AccessibilityTree tree, Seq<AccessibilityNotice> notices)
        => Accessibility.Publish(tree, notices, _entering.Bind(static held => held.Client.Session),
            toHashMap(_placed.Controls.AsIterable().Select(static entry => (entry.Key, entry.Value.Control.View))));

    public override NSObject[]? AccessibilityChildren {
        get => [.. Accessibility.Children];
        set => base.AccessibilityChildren = value;
    }

    public override NSAccessibilityElement[]? AccessibilityChildrenInNavigationOrder {
        get => Accessibility.Navigation;
        set => base.AccessibilityChildrenInNavigationOrder = value;
    }

    public override NSObject GetAccessibilityHitTest(CGPoint point)
        => Accessibility.HitTest(point).IfNone(() => base.GetAccessibilityHitTest(point));

    public override NSObject GetAccessibilityFocusedUIElement()
        => Accessibility.Focused.IfNone(base.GetAccessibilityFocusedUIElement);

    // --- [CONTROLS]

    internal IO<Unit> Placed(PaneChange.Placed? change = null, Option<AccessibilityTree> speech = default)
        => IO.lift(() => _placed).Bind(prior => {
            IO<(PlacedControls<NativeSlot> Next, Option<Error> Cleanup)> placement = change is { } pieces
                ? prior.Settled(pieces, speech || Some(Accessibility.Tree), Adopted)
                : prior.Repositioned(SKPoint.Empty, SKRect.Create(_clip.Location - _frame.Location, _clip.Size), Adopted);
            return placement.Bind(settled => IO.lift(() => {
                if (!_released && !ReferenceEquals(prior, settled.Next) && ReferenceEquals(_placed, settled.Next))
                    _ = PublishAccessibility(Accessibility.Tree, []);
            }).Ensuring(IO.lift(() => settled.Cleanup.Iter(error => _held.Iter(held => held.Host.ReportFailure(error))))));

            IO<Unit> Adopted(PlacedControls<NativeSlot> next)
                => IO.lift(() => Fault.Unless(!_released && ReferenceEquals(_placed, prior), SkiaReason.Refused, this)
                    .Map(_ => ignore(_placed = next)));
        });

    private PlacedControls<NativeSlot> Slots()
        => new(
            (slot, at, node) => IO.lift(() => _held.ToFin(Fault.Of(SkiaReason.Missing, slot))).Bind(held => held.Host.Native(slot, node))
                .Bind(control => IO.lift(() => new NSView { ClipsToBounds = true }).Transferring(clip => IO.lift(() => {
                    return Fault.Unless(!_released, SkiaReason.Refused, slot).Bind(_ => {
                        control.AttachNative();
                        return Optional(Runtime.GetNSObject<NSView>(control.NativeHandle)).ToFin(Fault.Of(SkiaReason.Refused, slot));
                    }).Map(view => {
                        clip.AddSubview(view);
                        AddSubview(clip);
                        return Slotted(new NativeSlot(control, clip, view), at);
                    });
                }), clip => Detached(control, clip))),
            (slot, at) => IO.lift(() => _released ? slot : Slotted(slot, at)),
            static slot => Detached(slot.Control, slot.Clip));

    private static IO<Unit> Detached(Control control, NSView clip)
        => IO.lift(clip.RemoveFromSuperview)
            .Ensuring(IO.lift(() => toSeq(clip.Subviews).Iter(static view => view.RemoveFromSuperview())))
            .Ensuring(IO.lift(control.DetachNative))
            .Ensuring(IO.lift(clip.Dispose));

    private static NativeSlot Slotted(NativeSlot slot, (SKRect Frame, SKRect Clip) at) {
        slot.Clip.Hidden = at.Clip.IsEmpty;
        slot.Clip.Frame = new CGRect(at.Clip.Left, at.Clip.Top, at.Clip.Width, at.Clip.Height);
        slot.View.Frame = new CGRect(at.Frame.Left - at.Clip.Left, at.Clip.Bottom - at.Frame.Bottom, at.Frame.Width, at.Frame.Height);
        return slot;
    }

    // --- [TEXT]

    internal Unit Entered(Option<TextSession> session) {
        Option<(AppKitTextInput Client, NSTextInputContext Context)> previous = _entering;
        Option<(AppKitTextInput Client, NSTextInputContext Context)> kept = previous.Filter(open => session.Exists(next =>
            open.Client.Session.Exists(prior => prior.Field == next.Field && prior.Rules.Secret == next.Rules.Secret && prior.ReadOnly == next.ReadOnly)));
        _entering = kept;
        previous.Filter(_ => kept.IsNone).Iter(open => {
            open.Client.Detached();
            open.Context.DiscardMarkedText();
            if (_contextActive) open.Context.Deactivate();
            _contextActive = false;
            _inputScreen = None;
            open.Context.Dispose();
            open.Client.Dispose();
        });
        _entering = session.Map(next => kept.Match(
            Some: open => {
                Option<TextSession> old = open.Client.Session;
                if (open.Client.Followed(next)) open.Context.DiscardMarkedText();
                open.Context.InvalidateCharacterCoordinates();
                if (OperatingSystem.IsMacOSVersionAtLeast(15, 4) && old.ForAll(prior => prior.Selection != next.Selection))
                    NotifySelectionUpdated(open.Context);
                return open;
            },
            None: () => {
                AppKitTextInput client = new(this, next, Sent, Struck);
                return (client, new NSTextInputContext(client));
            }));
        SyncInputContext(Equals(Window?.FirstResponder, this));
        return session.IsSome ? Accessibility.SyncText(session) : _accessibility?.SyncText(None) ?? unit;
    }

    [SupportedOSPlatform("macos15.4")]
    private static void NotifySelectionUpdated(NSTextInputContext context) => context.TextInputClientDidUpdateSelection();

    private void SyncInputContext(bool active) {
        if (active == _contextActive) return;
        _entering.Iter(open => {
            if (active) open.Context.Activate();
            else open.Context.Deactivate();
            _contextActive = active;
        });
    }

    // --- [KEYS]

    internal static KeyModifiers Modifiers(NSEventModifierMask flags)
        => (flags.HasFlag(NSEventModifierMask.CommandKeyMask) ? KeyModifiers.Primary : KeyModifiers.None)
            | (flags.HasFlag(NSEventModifierMask.AlternateKeyMask) ? KeyModifiers.Option : KeyModifiers.None)
            | (flags.HasFlag(NSEventModifierMask.ShiftKeyMask) ? KeyModifiers.Shift : KeyModifiers.None)
            | (flags.HasFlag(NSEventModifierMask.ControlKeyMask) ? KeyModifiers.Control : KeyModifiers.None);

    private bool Struck(NSEvent theEvent) => _held.Exists(held => held.Host.Chorded(theEvent) || held.Host.Left(held.Key, theEvent));

    public override bool AcceptsFirstResponder() => Focused || _entering.IsSome;

    public override bool BecomeFirstResponder() {
        bool became = base.BecomeFirstResponder();
        if (became) SyncInputContext(active: true);
        return became;
    }

    public override bool ResignFirstResponder() {
        bool resigned = base.ResignFirstResponder();
        if (resigned) {
            SyncInputContext(active: false);
            _held.Iter(held => held.Host.Unfocused(held.Key, this));
        }

        return resigned;
    }

    public override NSTextInputContext? InputContext => _entering.Map(static held => held.Context).ValueUnsafe();

    public override void KeyDown(NSEvent theEvent) {
        bool keypadFirst = KeyGuardContext.Keypad(theEvent).IsSome && _entering.Exists(static held => held.Client.Session.ForAll(static session => !session.IsComposing));
        bool taken = keypadFirst
            ? Struck(theEvent) || _entering.Exists(held => held.Context.HandleEvent(theEvent))
            : _entering.Exists(held => held.Context.HandleEvent(theEvent)) || Struck(theEvent);
        Routed(taken, theEvent, static (below, held) => below.KeyDown(held));
    }

    public override void KeyUp(NSEvent theEvent)
        => Routed(_held.Exists(held => held.Host.Released(Modifiers(theEvent.ModifierFlags), theEvent.KeyCode)), theEvent, static (below, held) => below.KeyUp(held));

    internal void ModifiersChanged(KeyModifiers modifiers)
        => (_dragged.Map(held => At(held.Event.LocationInWindow)) || _hovered)
            .Iter(at => ignore(Sent(new InputEvent.Hover(at) { Modifiers = modifiers })));

    public override void FlagsChanged(NSEvent theEvent)
        => Routed(taken: false, theEvent, static (below, held) => below.FlagsChanged(held));

    // --- [COMMANDS]

    public override bool RespondsToSelector(Selector? sel)
        => base.RespondsToSelector(sel) && (sel is null || (s_commands.Find(sel.Handle).Map(act => FocusedNode.Exists(node => node.Offers(act)))
            || s_revisions.Find(sel.Handle).Map(allowed => _entering.Bind(static held => held.Client.Session).Exists(session => !session.ReadOnly && allowed(session))))
            .IfNone(noneValue: true));

    private Option<AccessibilityNode> FocusedNode
        => Optional(_accessibility).Bind(static held => held.Entering.Bind(session => held.Tree.Find(session.Field))
            || held.Tree.Flattened.Find(static node => node.Phase.Has(StyleState.Focused)));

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

    // --- [POINTER]

    public override bool AcceptsFirstMouse(NSEvent? theEvent)
        => theEvent is { } press && (press.Type switch {
            NSEventType.LeftMouseDown => Takes(ConvertPointFromView(press.LocationInWindow, aView: null), PointerButton.Primary.Takes),
            NSEventType.RightMouseDown => Takes(ConvertPointFromView(press.LocationInWindow, aView: null), PointerButton.Secondary.Takes),
            NSEventType.OtherMouseDown => Takes(ConvertPointFromView(press.LocationInWindow, aView: null), PointerButton.Auxiliary.Takes),
            _ => false,
        });

    public override bool MouseDownCanMoveWindow => false;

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
                    .Return(Sent(new InputEvent.Perform(InputAction.ShowMenu, new EventTarget.At(at)) { Modifiers = modifiers })),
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

    private bool Sent(InputEvent input) => _held.Exists(held => held.Host.Sent(held.Key, this, input));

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

    // --- [DRAGGING]

    internal Fin<Unit> Lifted(PaneChange.Lifted lifted, AppKitTransfer transfer, Option<NSImage> preview) {
        using NSImage? image = preview.ValueUnsafe();
        return _dragged.ToFin(Fault.Of(SkiaReason.Missing, lifted.Pane)).Bind(dragged =>
            transfer.Begun(this, dragged.Event, lifted, preview).Map(_ => ignore(_dragged = None)));
    }

    public override NSDragOperation DraggingEntered(INSDraggingInfo sender) => Dropped(sender, EditPhase.Begin);

    public override NSDragOperation DraggingUpdated(INSDraggingInfo sender) => Dropped(sender, EditPhase.Step);

    public override void DraggingExited(INSDraggingInfo? sender)
        => CancelDrop(Optional(sender).Map(static drag => drag.DraggingSequenceNumber));

    public override void DraggingEnded(INSDraggingInfo sender) => CancelDrop(sender.DraggingSequenceNumber);

    public override bool PerformDragOperation(INSDraggingInfo sender)
        => Dropped(sender, EditPhase.Commit) is not NSDragOperation.None;

    private void CancelDrop(Option<nint> sequence = default) {
        Option<(nint Sequence, SKPoint At, Transfer Transfer)> prior = _drop.Filter(held => sequence.ForAll(value => value == held.Sequence));
        _drop = _drop.Filter(held => sequence.Exists(value => value != held.Sequence));
        prior.Iter(held => ignore(Sent(new InputEvent.Drop(EditPhase.Cancel, held.At, held.Transfer) { Modifiers = Modifiers(NSEvent.CurrentModifierFlags) })));
        _held.Iter(static held => held.Host.Transfer.ClearDragCache());
    }

    private NSDragOperation Dropped(INSDraggingInfo sender, EditPhase phase) {
        nint sequence = sender.DraggingSequenceNumber;
        CGPoint local = ConvertPointFromView(sender.DraggingLocation, aView: null);
        bool hit = Takes(local, Touches.Press);
        if (!hit || _drop.Exists(held => held.Sequence != sequence)) CancelDrop();

        Option<Transfer> payload = from held in _held
                                   where hit
                                   from transfer in held.Host.Transfer.Read(sender)
                                   select transfer;
        SKPoint at = new((float)local.X, (float)local.Y);
        EditPhase action = phase == EditPhase.Step && _drop.IsNone ? EditPhase.Begin : phase;
        _drop = phase == EditPhase.Commit ? None : payload.Map(transfer => (sequence, at, transfer));
        bool accepted = payload.Exists(transfer => Sent(new InputEvent.Drop(action, at, transfer) { Modifiers = Modifiers(NSEvent.CurrentModifierFlags) }));
        if (phase == EditPhase.Commit) _held.Iter(static held => held.Host.Transfer.ClearDragCache());
        NSDragOperation allowed = sender.DraggingSourceOperationMask;
        return (accepted, allowed) switch {
            (true, var mask) when mask.HasFlag(NSDragOperation.Copy) => NSDragOperation.Copy,
            (true, var mask) when mask.HasFlag(NSDragOperation.Move) => NSDragOperation.Move,
            (true, var mask) when mask.HasFlag(NSDragOperation.Generic) => NSDragOperation.Generic,
            _ => NSDragOperation.None,
        };
    }

    // --- [CLEANUP]

    internal Unit Close() {
        _released = true;
        DetachMetalLink();
        _drop = None;
        ignore(Entered(None));
        _pending.Iter(static held => held.Lease.Dispose());
        _pending = None;
        _accessibility?.Clear();
        return unit;
    }

    protected override void Dispose(bool disposing) {
        if (disposing) {
            _released = true;
            DetachMetalLink();
            ignore(Entered(None));
            _pending.Iter(static held => held.Lease.Dispose());
            _current.Iter(static held => held.Lease.Dispose());
            ReleaseBackings();
            _fallbackLayer.Iter(static layer => {
                layer.RemoveFromSuperLayer();
                layer.Dispose();
            });
            _accessibility?.Clear();
            _backdrop.Iter(static held => held.Dispose());
            (_entering, _backdrop, _pending, _current, _fallbackLayer) = (None, None, None, None, None);
            (_damage, _shapes, _sampling) = ([], [], []);
        }

        base.Dispose(disposing);
    }
}
