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
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Eto.Input;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Rendering;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class AppKitPaneView : NSView {

    // --- [MODELS]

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

    // --- [STATE]

    private const int MaxDamageRects = 16;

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
    private readonly CAMetalLayer _metal = new() { FramebufferOnly = false, Opaque = false, ContentsGravity = CALayer.GravityTopLeft.ToString() };
    private readonly CALayer _mask = new() { BackgroundColor = new CGColor(0, 1) };
    private Option<CALayer> _fallbackLayer;
    private Option<(CAMetalDisplayLink Link, DisplayLinkProxy Proxy)> _metalLink;
    private Option<GraphiteDevice.SceneBacking> _gpuBacking;
    private Option<(GraphiteDevice.BackingKey Key, SKSurface Surface, bool Initialized)> _cpuBacking;
    private PlacedControls<(Control Control, NSView Clip, NSView View)> _placed;
    private Seq<TouchShape> _touches;
    private Option<(Painting Painting, ResourceLease Lease)> _pending;
    private Option<(Painting Painting, ResourceLease Lease)> _current;
    private Option<AppKitBackdrop> _backdrop;
    private Option<AccessibilityTree> _tree;
    private HashMap<Key, AppKitAccessibility> _elements;
    private Seq<NSObject> _spoken;
    private Seq<NSAccessibilityElement> _spokenOrdered;
    private Option<(AppKitTextInput Client, NSTextInputContext Context)> _entering;
    private Option<(PointerButton Button, NSEvent Event)> _dragged;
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
    private bool _eraser;
    private bool _deep;
    private bool _presenting;
    private bool _dirty;
    private bool _released;
    private int _references = 1;

    internal AppKitPaneView(AppKitPaneHost host, Key key) : base(CGRect.Empty) {
        (_held, _placed, WantsLayer) = ((host, key), Slots(), true);
        PressureConfiguration = new NSPressureConfiguration(NSPressureBehavior.PrimaryDeepClick);
    }

    internal AppKitPaneView(NativeHandle handle) : base(handle) => _placed = Slots();

    internal bool Focused { get; set; }

    internal bool RasterFallback { get; private set; }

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

    internal float Spacing => _backdrop.Map(static held => held.Spacing).IfNone(0f);

    internal IO<Unit> Released => _placed.Released;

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

    internal static (MTLPixelFormat Pixels, NSString Space, SKColorType Color, SKColorSpace? Skia) Formatted(bool extended)
        => extended switch {
            false => (MTLPixelFormat.BGRA8Unorm, CGColorSpaceNames.DisplayP3, SKColorType.Bgra8888, s_displayP3),
            true => (MTLPixelFormat.RGBA16Float, CGColorSpaceNames.ExtendedLinearDisplayP3, SKColorType.RgbaF16, s_linearP3),
        };

    // --- [CLOCK_AND_BACKING]

    public override void ViewDidMoveToWindow() {
        base.ViewDidMoveToWindow();
        DetachMetalLink();
        if (Window is not null && !_released && !RasterFallback && OperatingSystem.IsMacOSVersionAtLeast(14, 0))
            _metalLink = TryAttachMetalLink();

        if (Window is null) {
            _wasHidden = true;
            InvalidateBacking(releaseSurfaces: false);
        } else {
            _held.Iter(static held => ignore(held.Host.SyncPacing()));
        }
    }

    [SupportedOSPlatform("macos14.0")]
    private unsafe Option<(CAMetalDisplayLink Link, DisplayLinkProxy Proxy)> TryAttachMetalLink()
        => Optional(NSRunLoopMode.Common.GetConstant()).Bind(mode => Try.lift(() => {
            NSRunLoop loop = NSRunLoop.Main;
            Selector schedule = new("addToRunLoop:forMode:");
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
        if (releaseSurfaces) {
            ReleaseBackings();
        } else {
            _gpuBacking.Iter(static backing => backing.Initialized = false);
            _cpuBacking = _cpuBacking.Map(static backing => (backing.Key, backing.Surface, false));
        }

        return unit;
    }

    private void ReleaseBackings() {
        Option<GraphiteDevice.SceneBacking> gpu = _gpuBacking;
        _gpuBacking = None;
        _ = GraphiteDevice.ReleaseBacking(gpu);
        _cpuBacking.Iter(static backing => backing.Surface.Dispose());
        _cpuBacking = None;
    }

    internal Unit EnterRasterFallback(Error error, Option<Action<Error>> faulted) {
        if (!RasterFallback) {
            _ = PaneHost.Recorded(nameof(AppKitPaneView), error, faulted);
            RasterFallback = true;
            DetachMetalLink();
            Option<GraphiteDevice.SceneBacking> gpu = _gpuBacking;
            _gpuBacking = None;
            _ = GraphiteDevice.ReleaseBacking(gpu);
            InvalidateBacking(releaseSurfaces: false);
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

        return unit;
    }

    internal void Painted(Painting painting, Seq<SKRect> damage) {
        if ((_pending.IsNone && _current.IsNone) || painting.Extended != _extended) {
            _extended = painting.Extended;
            (MTLPixelFormat pixels, NSString space, _, _) = Formatted(painting.Extended);
            using CGColorSpace? colors = CGColorSpace.CreateWithName(space);
            _metal.PixelFormat = pixels;
            _metal.ColorSpace = colors;
            _metal.WantsExtendedDynamicRangeContent = painting.Extended;
            InvalidateBacking(releaseSurfaces: false);
        }

        (Painting Painting, ResourceLease Lease) next = (painting, painting.Retain());
        _pending.Iter(static stale => stale.Lease.Dispose());
        _pending = Some(next);
        AccumulateDamage(damage);
        _dirty = true;
    }

    private void AccumulateDamage(Seq<SKRect> incoming) {
        bool hasInitialized = RasterFallback
            ? _cpuBacking.Exists(static held => held.Initialized)
            : _gpuBacking.Exists(static held => held.Initialized);
        if (incoming.IsEmpty || _fullDamage || !hasInitialized) {
            _fullDamage = true;
            _damage = [];
            return;
        }

        SKRect localClip = SKRect.Create(_clip.Location - _frame.Location, _clip.Size);
        Seq<SKRect> dependent = _sampling.Choose(shape => shape.Sampling(localClip)
            .Filter(sampled => incoming.Exists(rect => rect.IntersectsWith(sampled)))
            .Map(_ => shape.Frame)).Strict();
        Seq<SKRect> merged = (_damage + incoming + dependent).Strict();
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

    internal bool OwnsPlacedResponder(NSResponder responder)
        => responder is NSView view && toSeq(_placed.Controls.Values).Exists(slot => ReferenceEquals(view, slot.Control.View) || view.IsDescendantOf(slot.Control.Clip));

    internal Unit Close() {
        _released = true;
        DetachMetalLink();
        ignore(Entered(None));
        _pending.Iter(static held => held.Lease.Dispose());
        _pending = None;
        _elements.Iter(static (_, held) => held.Dispose());
        _elements = [];
        (_spoken, _spokenOrdered) = ([], []);
        return unit;
    }

    // --- [PRESENTATION]

    internal Option<GraphiteDevice.FrameWork> PrepareGpuFrame(
        GraphiteDevice device,
        Option<ICAMetalDrawable> suppliedDrawable,
        Func<bool, Painter> painter,
        Func<SKRect, Option<(SKImage Image, SKRect Frame)>> underlay) {
        if (!Stale) {
            suppliedDrawable.Iter(static drawable => drawable.Dispose());
            return None;
        }

        if (!device.Device.Equals(_metal.Device)) _metal.Device = device.Device;
        _metal.PresentsWithTransaction = false;

        int expectedWidth = (int)_metal.DrawableSize.Width;
        int expectedHeight = (int)_metal.DrawableSize.Height;
        if (expectedWidth <= 0 || expectedHeight <= 0) {
            suppliedDrawable.Iter(static drawable => drawable.Dispose());
            return None;
        }

        Option<ICAMetalDrawable> acquired = suppliedDrawable.Match(
            Some: drawable => (int)drawable.Texture.Width == expectedWidth && (int)drawable.Texture.Height == expectedHeight
                ? Some(drawable)
                : fun(() => {
                    drawable.Dispose();
                    InvalidateBacking(releaseSurfaces: false);
                })().Return(Option<ICAMetalDrawable>.None),
            None: () => Optional(_metal.NextDrawable()));

        return acquired.Bind(drawable => {
            int width = (int)drawable.Texture.Width;
            int height = (int)drawable.Texture.Height;
            CGRect bounds = Bounds;
            if (width <= 0 || height <= 0 || bounds.Width <= 0 || bounds.Height <= 0) {
                drawable.Dispose();
                return Option<GraphiteDevice.FrameWork>.None;
            }

            if (PromoteSnapshot().Map(static held => held.Painting).ValueUnsafe() is not { } painting) {
                drawable.Dispose();
                return None;
            }

            (_, NSString spaceName, SKColorType color, SKColorSpace? space) = Formatted(painting.Extended);
            bool nativeBackdrop = _backdrop.IsSome;
            Seq<SKRect> drawDamage = _fullDamage ? [] : _damage;
            float scaleX = width / (float)bounds.Width;
            float scaleY = height / (float)bounds.Height;
            SKRect localClip = SKRect.Create(_clip.Location - _frame.Location, _clip.Size);
            SKPoint frameLocation = _frame.Location;
            Seq<SKRect> areas = _sampling.Choose(shape => shape.Sampling(localClip)).Strict();
            GraphiteDevice.BackingKey backingKey = new(device.Generation, width, height, color, spaceName.ToString(), painting.Extended, nativeBackdrop);
            Painter activePainter = painter(painting.Extended);

            Fin<Seq<ResourceLease>> Record(GraphiteDevice currentDevice, SKCanvas drawableCanvas) {
                Option<(SKImage Image, SKRect Frame)> backdrop =
                    from area in areas.Head.Map(first => areas.Tail.Fold(first, SKRect.Union))
                    from held in underlay(SKRect.Create(area.Location + frameLocation, area.Size))
                    select (held.Image, SKRect.Create(held.Frame.Location - frameLocation, held.Frame.Size));
                using SKImage? backdropImage = backdrop.Map(static held => held.Image).ValueUnsafe();
                ResourceLease snapshot = painting.Retain();
                return currentDevice.AcquireBacking(_gpuBacking, backingKey, space).Bind(Prepared).MapFail(error => {
                    snapshot.Dispose();
                    return error;
                });

                Fin<Seq<ResourceLease>> Prepared(GraphiteDevice.SceneBacking backing) {
                    _gpuBacking = Some(backing);
                    Seq<SKRect> effectiveDamage = backing.Initialized ? drawDamage : [];
                    return backing.Surface.ToFin(Fault.Of(PresentationReason.Refused, backingKey)).Bind(Painted);

                    Fin<Seq<ResourceLease>> Painted(SKSurface surface) {
                        SKCanvas canvas = surface.Canvas;
                        using SKAutoCanvasRestore restored = new(canvas);
                        canvas.Scale(scaleX, scaleY);
                        canvas.Translate(-(float)bounds.X, -(float)bounds.Y);
                        return activePainter.DrawRetained(canvas, painting, effectiveDamage, backdrop, nativeBackdrop).RunSafe().Bind(Blit);

                        Fin<Seq<ResourceLease>> Blit(ResourceLease drawn) {
                            return Try.lift(Copied).Run().MapFail(error => {
                                drawn.Dispose();
                                return error;
                            });

                            Seq<ResourceLease> Copied() {
                                using SKPaint copy = new() { BlendMode = SKBlendMode.Src };
                                drawableCanvas.Clear(SKColors.Transparent);
                                surface.Draw(drawableCanvas, 0f, 0f, copy);
                                backing.Initialized = true;
                                return Seq(snapshot, drawn);
                            }
                        }
                    }
                }
            }

            return Some(new GraphiteDevice.FrameWork(
                drawable,
                color,
                space,
                Record,
                Shown,
                failed => {
                    Finished(failed);
                    _held.Iter(static held => ignore(held.Host.SyncPacing()));
                }));
        });
    }

    internal Fin<Unit> PresentRaster(Func<bool, Painter> painter) {
        if (!Stale) return unit;
        CGRect bounds = Bounds;
        int width = (int)_metal.DrawableSize.Width;
        int height = (int)_metal.DrawableSize.Height;
        if (width <= 0 || height <= 0 || bounds.Width <= 0 || bounds.Height <= 0) return unit;
        if (PromoteSnapshot().Map(static held => held.Painting).ValueUnsafe() is not { } painting) return unit;
        using ResourceLease snapshotLease = painting.Retain();
        (_, NSString spaceName, SKColorType color, SKColorSpace? space) = Formatted(painting.Extended);
        bool nativeBackdrop = _backdrop.IsSome;
        GraphiteDevice.BackingKey key = new(0L, width, height, color, spaceName.ToString(), painting.Extended, nativeBackdrop);
        (SKSurface backing, bool initialized) = _cpuBacking
            .Filter(held => held.Key == key)
            .Map(static held => (held.Surface, held.Initialized))
            .IfNone(() => {
                _cpuBacking.Iter(static old => old.Surface.Dispose());
                SKSurface created = SKSurface.Create(new SKImageInfo(width, height, color, SKAlphaType.Premul, space))
                    ?? throw new InvalidOperationException(nameof(SKSurface.Create));
                _cpuBacking = Some((key, created, false));
                return (created, false);
            });
        Seq<SKRect> effectiveDamage = _fullDamage || !initialized ? [] : _damage;
        float scaleX = width / (float)bounds.Width;
        float scaleY = height / (float)bounds.Height;
        using (new SKAutoCanvasRestore(backing.Canvas)) {
            backing.Canvas.Scale(scaleX, scaleY);
            backing.Canvas.Translate(-(float)bounds.X, -(float)bounds.Y);
            return painter(painting.Extended).DrawRetained(backing.Canvas, painting, effectiveDamage, None, nativeBackdrop).RunSafe()
                .Bind<Unit>(drawLease => {
                    using (drawLease) {
                        _cpuBacking = Some((key, backing, true));
                        using SKPixmap? pixmap = backing.PeekPixels();
                        using CGColorSpace? colors = CGColorSpace.CreateWithName(spaceName);
                        if (pixmap is null || colors is null) return Fault.Of(PresentationReason.Refused, key);
                        using CGImage cg = CreateCgImage(pixmap, colors, painting.Extended);
                        CALayer layer = _fallbackLayer.IfNone(() => {
                            CALayer created = new() { Frame = _metal.Bounds, ContentsScale = _scale, ContentsGravity = CALayer.GravityTopLeft.ToString() };
                            _metal.InsertSublayer(created, 0);
                            _fallbackLayer = Some(created);
                            return created;
                        });
                        layer.Frame = _metal.Bounds;
                        layer.ContentsScale = _scale;
                        layer.Contents = cg;
                        (_dirty, _fullDamage, _damage) = (false, false, []);
                        return unit;
                    }
                });
        }
    }

    internal static CGImage CreateCgImage(SKPixmap pixels, CGColorSpace colors, bool extended) {
        (int component, int pixel, CGBitmapFlags flags) = extended switch {
            false => (8, 32, CGBitmapFlags.PremultipliedFirst | CGBitmapFlags.ByteOrder32Little),
            true => (16, 64, CGBitmapFlags.PremultipliedLast | CGBitmapFlags.FloatComponents | CGBitmapFlags.ByteOrder16Little),
        };
        using NSData bytes = NSData.FromBytes(pixels.GetPixels(), (nuint)pixels.BytesSize64);
        using CGDataProvider provider = new(bytes);
        return new CGImage(pixels.Width, pixels.Height, component, pixel, pixels.RowBytes,
            colors, flags, provider, decode: null, shouldInterpolate: false, CGColorRenderingIntent.Default);
    }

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

    internal Unit Spoke(AccessibilityTree tree, Seq<AccessibilityNotice> notices) {
        Seq<AccessibilityNode> nodes = tree.Flattened.Strict();
        Option<NSView> NativeOf(AccessibilityNode node)
            => (node.NativeControl.Bind(_placed.Controls.Find) || _placed.Controls.Find(node.Key).Filter(_ => node.IsNative))
                .Map(static slot => slot.Control.View);

        HashMap<Key, AppKitAccessibility> kept = toHashMap(nodes
            .Filter(node => NativeOf(node).IsNone)
            .DistinctBy(static node => node.FullPath)
            .Select(node => (
                node.FullPath,
                _elements.Find(node.FullPath).Filter(existing => existing.Matches(node.Role))
                    .IfNone(() => new AppKitAccessibility(this, node.FullPath, node.Role, Sent)))));

        NSObject ElementOf(AccessibilityNode node)
            => NativeOf(node).Map(static NSObject (view) => view)
                .IfNone(() => kept.Find(node.FullPath).Map(static NSObject (held) => held).IfNone(this));

        HashMap<Key, AccessibilityNode> nodesByPath = toHashMap(nodes.DistinctBy(static node => node.FullPath).Select(static node => (node.FullPath, node)));
        HashMap<Key, AccessibilityNode> nodesByKey = toHashMap(nodes.DistinctBy(static node => node.Key).Select(static node => (node.Key, node)));
        HashMap<Key, AccessibilityNode> parentsByPath = toHashMap(nodes.Bind(static node => node.Children.Map(child => (child.FullPath, node))));
        HashMap<Key, NSObject> byKey = toHashMap(nodes.DistinctBy(static node => node.Key).Select(node => (node.Key, ElementOf(node))));

        Option<NSObject> ResolveElement(Key key)
            => nodesByPath.Find(key).Map(ElementOf) || byKey.Find(key);

        Option<AccessibilityNode> ResolveNode(Key key)
            => nodesByPath.Find(key) || nodesByKey.Find(key);

        HashMap<Key, Seq<AccessibilityNode>> titledByPath = toHashMap(nodes
            .Choose(node => node.Spoken.LabelledBy.Bind(ResolveNode).Map(label => (Label: label.FullPath, Node: node)))
            .GroupBy(static held => held.Label)
            .Select(static group => (group.Key, toSeq(group.Select(static held => held.Node)).Strict())));

        Option<TextSession> entering = _entering.Bind(static held => held.Client.Session);
        _elements.Filter((path, existing) => !kept.Find(path).Exists(next => ReferenceEquals(next, existing)))
            .Iter(static (_, gone) => gone.Dispose());

        (_tree, _elements, _spoken, _spokenOrdered) = (
            tree,
            kept,
            tree.Roots.Map(ElementOf).Strict(),
            toSeq(tree.Roots.OrderBy(static root => root.LogicalOrder))
                .Choose(root => kept.Find(root.FullPath).Map(static NSAccessibilityElement (held) => held)).Strict());

        nodes.Iter(node => kept.Find(node.FullPath).Iter(element => {
            Seq<NSObject> children = node.Children.Map(ElementOf).Strict();
            Seq<NSAccessibilityElement> navChildren = toSeq(node.Children.OrderBy(static child => child.LogicalOrder))
                .Choose(child => kept.Find(child.FullPath).Map(static NSAccessibilityElement (held) => held)).Strict();
            Option<NSObject> title = node.Spoken.LabelledBy.Bind(ResolveElement);
            Seq<NSObject> titles = titledByPath.Find(node.FullPath).IfNone([]).Map(ElementOf).Strict();
            Seq<NSObject> linked = node.Spoken.Relations.ToSeq().Bind(static rel =>
                rel.Controls.ToSeq() + rel.DescribedBy.ToSeq() + rel.ErrorMessage.ToSeq() + rel.Owns)
                .Choose(ResolveElement).Distinct().Strict();
            Seq<NSObject> sharedFocus = node.Spoken.Relations.Bind(static rel => rel.ActiveDescendant).Bind(ResolveElement).ToSeq().Strict();
            Seq<NSObject> selectedChildren = node.Children
                .Filter(static child => child.Phase.Has(StyleState.Chosen) || child.Spoken.Collection.Exists(static col => col.Selected))
                .Map(ElementOf).Strict();
            Seq<AccessibilityNode> rowNodes = node.Role == AccessRole.Grid
                ? node.Children.Filter(static child => child.Role == AccessRole.Row).Strict()
                : [];
            Seq<NSObject> rows = rowNodes.Map(ElementOf).Strict();
            Seq<NSObject> visibleRows = rowNodes.Filter(static row => row.VisibleFrame.IsSome).Map(ElementOf).Strict();
            Seq<NSObject> selectedRows = rowNodes
                .Filter(static row => row.Phase.Has(StyleState.Chosen) || row.Spoken.Collection.Exists(static col => col.Selected))
                .Map(ElementOf).Strict();
            Seq<AccessibilityNode> gridCells = node.Role == AccessRole.Grid
                ? rowNodes.Bind(static row => row.Children).Strict()
                : [];
            Seq<NSObject> columnHeaders = gridCells
                .Filter(static cell => cell.Spoken.Grid.Exists(static grid => grid.IsHeader && grid.RowIndex == Some(0)))
                .Map(ElementOf).Strict();
            Seq<NSObject> rowHeaders = gridCells
                .Filter(static cell => cell.Spoken.Grid.Exists(static grid => grid.IsHeader && grid.ColumnIndex == Some(0)))
                .Map(ElementOf).Strict();
            Func<int, int, Option<NSObject>> cellAt = node.Role == AccessRole.Grid
                ? (col, row) => (rowNodes.At(row).Bind(held => held.Children.At(col))
                    || gridCells.Find(cell => cell.Spoken.Grid.Exists(grid => grid.RowIndex == Some(row) && grid.ColumnIndex == Some(col))))
                    .Map(ElementOf)
                : static (_, _) => None;
            AppKitAccessibility.Context context = new(
                parentsByPath.Find(node.FullPath).Map(ElementOf).IfNone(this),
                children,
                navChildren,
                title,
                titles,
                linked,
                sharedFocus,
                selectedChildren,
                rows,
                visibleRows,
                selectedRows,
                columnHeaders,
                rowHeaders,
                cellAt,
                entering,
                tree.Format);
            _ = element.Voiced(node, context);
        }));

        return notices.Iter(notice => ignore(AppKitAccessibility.Posted(notice, this, ResolveElement, ResolveNode)));
    }

    public override NSObject[]? AccessibilityChildren {
        get => [.. _spoken];
        set => base.AccessibilityChildren = value;
    }

    public override NSAccessibilityElement[]? AccessibilityChildrenInNavigationOrder {
        get => [.. _spokenOrdered];
        set => base.AccessibilityChildrenInNavigationOrder = value;
    }

    public override NSObject GetAccessibilityHitTest(CGPoint point) {
        if (Window is not { } window) return base.GetAccessibilityHitTest(point);
        CGPoint local = ConvertPointFromView(window.ConvertPointFromScreen(point), aView: null);
        SKPoint panePoint = new((float)local.X, (float)local.Y);
        return _spoken.Rev().Choose(child => child switch {
            AppKitAccessibility ax => ax.HitTest(panePoint, point),
            NSView native when !native.IsHiddenOrHasHiddenAncestor && native.Bounds.Contains(native.ConvertPointFromView(local, this))
                => Optional(native.GetAccessibilityHitTest(point)) || Some<NSObject>(native),
            _ => Option<NSObject>.None,
        }).Head.IfNone(() => base.GetAccessibilityHitTest(point));
    }

    // --- [PLACED_AND_TEXT]

    internal IO<Unit> Placed(PaneChange.Placed placed) => _placed.Reconciled(placed, _tree).Bind(next => IO.lift(() => {
        bool changed = _placed.Controls.Count != next.Controls.Count || next.Controls.Exists((key, _) => !_placed.Controls.ContainsKey(key));
        _placed = next;
        return _tree.Filter(_ => changed).Iter(tree => ignore(Spoke(tree, [])));
    }));

    internal Unit Entered(Option<TextSession> session) {
        Option<(AppKitTextInput Client, NSTextInputContext Context)> kept = _entering.Filter(open => session.Exists(next =>
            open.Client.Session.Exists(prior => prior.Field == next.Field)));
        _entering.Filter(_ => kept.IsNone).Iter(open => {
            open.Client.Detached();
            open.Context.DiscardMarkedText();
            if (_contextActive) {
                open.Context.Deactivate();
                _contextActive = false;
            }

            open.Context.Dispose();
            open.Client.Dispose();
        });
        _entering = session.Map(next => kept.Match(
            Some: open => {
                if (open.Client.Followed(next)) open.Context.DiscardMarkedText();
                open.Context.InvalidateCharacterCoordinates();
                if (OperatingSystem.IsMacOSVersionAtLeast(15, 4)) NotifySelectionUpdated(open.Context);
                return open;
            },
            None: () => {
                AppKitTextInput client = new(this, next, Sent, Struck);
                NSTextInputContext context = new(client);
                if (Equals(Window?.FirstResponder, this)) {
                    context.Activate();
                    _contextActive = true;
                }

                return (client, context);
            }));
        return unit;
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

    internal Fin<Unit> Lifted(PaneChange.Lifted lifted, AppKitTransfer transfer, Option<NSImage> preview) {
        using NSImage? image = preview.ValueUnsafe();
        return _dragged.ToFin(Fault.Of(PresentationReason.Missing, lifted.Pane)).Bind(dragged => transfer.Begun(this, dragged.Event, lifted, preview));
    }

    private PlacedControls<(Control Control, NSView Clip, NSView View)> Slots()
        => new(
            (slot, at, node) => IO.lift(() => _held.ToFin(Fault.Of(PresentationReason.Missing, slot))).Bind(held => held.Host.Native(slot, node)).Bind(control => IO.lift(() => {
                control.AttachNative();
                return Optional(Runtime.GetNSObject<NSView>(control.NativeHandle)).ToFin(Fault.Of(PresentationReason.Refused, slot))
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

    public override void DraggingExited(INSDraggingInfo? sender) {
        ignore(Optional(sender).Map(info => Dropped(info, EditPhase.Cancel)));
        _held.Iter(static held => ignore(held.Host.Transfer.ClearDragCache()));
    }

    public override bool PerformDragOperation(INSDraggingInfo sender) {
        NSDragOperation result = Dropped(sender, EditPhase.Commit);
        _held.Iter(static held => ignore(held.Host.Transfer.ClearDragCache()));
        return result is not NSDragOperation.None;
    }

    private NSDragOperation Dropped(INSDraggingInfo sender, EditPhase phase)
        => (from held in _held
            from transfer in held.Host.Transfer.Read(sender)
            let local = ConvertPointFromView(sender.DraggingLocation, aView: null)
            where (phase == EditPhase.Cancel || Takes(local, Touches.Press)) &&
                Sent(new InputEvent.Drop(phase, new SKPoint((float)local.X, (float)local.Y), transfer) { Modifiers = Modifiers(NSEvent.CurrentModifierFlags) })
            select sender.DraggingSourceOperationMask & (NSDragOperation.Copy | NSDragOperation.Move | NSDragOperation.Generic)).IfNone(NSDragOperation.None);

    // --- [RELEASE]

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
            _elements.Iter(static (_, held) => held.Dispose());
            _backdrop.Iter(static held => held.Dispose());
            (_entering, _backdrop, _pending, _current, _fallbackLayer) = (None, None, None, None, None);
            _elements = [];
            (_spoken, _spokenOrdered, _damage, _shapes, _sampling) = ([], [], [], [], []);
        }

        base.Dispose(disposing);
    }
}
