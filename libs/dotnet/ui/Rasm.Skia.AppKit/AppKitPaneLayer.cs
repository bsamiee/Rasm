using System.ComponentModel;
using CoreAnimation;
using CoreGraphics;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class AppKitPaneLayer : IDisposable {
    private sealed class DisplayLinkProxy(WeakReference<AppKitPaneLayer> owner) : CAMetalDisplayLinkDelegate {
        public override void NeedsUpdate(CAMetalDisplayLink link, CAMetalDisplayLinkUpdate update) {
            if (owner.TryGetTarget(out AppKitPaneLayer? layer) && layer is { _released: false, _presenting: false, RasterFallback: false } && layer._visible()) {
                layer._tick(update);
                return;
            }

            update.Drawable.Dispose();
            link.Paused = true;
        }
    }

    private const int MaxDamageRects = 16;

    private readonly Func<bool> _visible;
    private readonly Action<CAMetalDisplayLinkUpdate> _tick;
    private readonly CALayer _mask = new() { BackgroundColor = new CGColor(0, 1) };
    private Option<CALayer> _fallback;
    private Option<(CAMetalDisplayLink Link, DisplayLinkProxy Proxy)> _link;
    private Option<(Painting Painting, ResourceLease Lease)> _shown;
    private Option<(long Generation, SKImageInfo Format, SKSurface Surface)> _surface;
    private Seq<SKRect> _damage;
    private CGRect _bounds;
    private float _scale = 1f;
    private bool _extended;
    private bool _fullDamage = true;
    private bool _wasHidden = true;
    private bool _presenting;
    private bool _dirty;
    private bool _released;

    internal AppKitPaneLayer(Func<bool> visible, Action<CAMetalDisplayLinkUpdate> tick) => (_visible, _tick) = (visible, tick);

    internal CAMetalLayer Layer { get; } =
        new() { FramebufferOnly = false, Opaque = false, PresentsWithTransaction = false, ContentsGravity = CALayer.GravityTopLeft.ToString() };

    internal bool RasterFallback { get; private set; }

    internal bool HasLink => _link.IsSome && !RasterFallback && _visible();

    internal bool Stale
        => _dirty && !_presenting && _shown.IsSome && _visible() && Layer.DrawableSize is { Width: var width, Height: var height } && width >= 1 && height >= 1;

    internal SKRect Reach(SKSize size) => _shown.Map(static held => held.Painting.Bounds).IfNone(SKRect.Create(size));

    // --- [CHANGES]

    internal void Show(Painting painting, Option<(Painting Since, Seq<SKRect> Area)> damage) {
        Option<(Painting Painting, ResourceLease Lease)> prior = _shown;
        if (prior.Exists(held => ReferenceEquals(held.Painting, painting))) return;
        _shown = Some((painting, painting.Retain()));
        prior.Iter(static held => held.Lease.Dispose());
        if (prior.IsNone || painting.Extended != _extended) {
            _extended = painting.Extended;
            (MTLPixelFormat pixels, NSString space, _) = AppKitPixels.Format(_extended);
            using CGColorSpace? colors = CGColorSpace.CreateWithName(space);
            (Layer.PixelFormat, Layer.ColorSpace, Layer.WantsExtendedDynamicRangeContent) = (pixels, colors, _extended);
            Invalidate();
        }

        Seq<SKRect> area = damage.Filter(held => prior.Exists(last => ReferenceEquals(last.Painting, held.Since))).Map(static held => held.Area).IfNone([]);
        _fullDamage |= area.IsEmpty || _damage.Count + area.Count > MaxDamageRects;
        _damage = _fullDamage ? [] : (_damage + area).Strict();
        _dirty = true;
    }

    internal void Sized(CGRect bounds, CGSize pixels, CGRect clip, float scale) {
        bool resized = _bounds != bounds || Layer.DrawableSize != pixels || _scale != scale;
        (_bounds, _scale) = (bounds, scale);
        if (_mask.Frame != clip) _mask.Frame = clip;
        Layer.Mask = _mask;
        _fallback.Iter(layer => (layer.Frame, layer.ContentsScale) = (Layer.Bounds, scale));
        if (!resized) return;
        (Layer.ContentsScale, Layer.DrawableSize) = (scale, pixels);
        Invalidate();
    }

    internal void Invalidate(bool releaseSurface = false) {
        (_fullDamage, _damage) = (true, []);
        _dirty |= _shown.IsSome;
        if (releaseSurface) Abandon();
    }

    private void Abandon() {
        _surface.Iter(static held => GraphiteDevice.ReleaseSurface(held.Surface));
        _surface = None;
    }

    internal bool EnterRasterFallback() {
        if (RasterFallback) return false;
        RasterFallback = true;
        Unlink();
        Invalidate(releaseSurface: true);
        return true;
    }

    // --- [CLOCK]

    internal void Attached(bool windowed) {
        Unlink();
        _wasHidden |= !windowed;
        if (windowed && !_released && !RasterFallback) _link = GraphiteDevice.Shared.ToOption().Bind(Linked);
    }

    private unsafe Option<(CAMetalDisplayLink Link, DisplayLinkProxy Proxy)> Linked(GraphiteDevice device)
        => Optional(NSRunLoopMode.Common.GetConstant()).Bind(mode => Try.lift(() => {
            NSRunLoop loop = NSRunLoop.Main;
            Selector schedule = new("addToRunLoop:forMode:");
            Layer.Device = device.Device;
            CAMetalDisplayLink link = new(Layer) { PreferredFrameLatency = 1f, Paused = true };
            DisplayLinkProxy proxy = new(new WeakReference<AppKitPaneLayer>(this));
            link.Delegate = proxy;
            delegate* unmanaged<nint, nint, nint, nint, void> add = (delegate* unmanaged<nint, nint, nint, nint, void>)link.GetMethodForSelector(schedule);
            add(link.Handle, schedule.Handle, loop.Handle, mode.Handle);
            GC.KeepAlive(mode);
            GC.KeepAlive(loop);
            return (link, proxy);
        }).Run().ToOption());

    private void Unlink() {
        _link.Iter(static held => {
            held.Link.Paused = true;
            held.Link.Delegate = null;
            held.Link.Invalidate();
            held.Link.Dispose();
            held.Proxy.Dispose();
        });
        _link = None;
    }

    internal void Synchronize(bool animates) {
        bool visible = _visible();
        if (visible && _wasHidden) Invalidate();
        _wasHidden = !visible;
        bool runs = visible && !_presenting && !RasterFallback && (animates || (_dirty && _shown.IsSome));
        _link.Iter(held => held.Link.Paused = !runs);
    }

    // --- [PRESENTATION]

    [Description("Work of one frame for a layer that is stale, on the drawable its link supplied or the next one")]
    internal Fin<Option<GraphiteDevice.FrameWork>> Prepared(
        GraphiteDevice device, Option<ICAMetalDrawable> supplied, Func<bool, PaneRenderer> renderer, Func<PaneBackdrop> backdrop, Action settled) {
        Option<ICAMetalDrawable> acquired = supplied;
        Fin<Option<GraphiteDevice.FrameWork>> frame = Try.lift(() => {
            if (!device.Device.Equals(Layer.Device)) Layer.Device = device.Device;
            acquired = supplied || _shown.Bind(_ => Optional(Layer.NextDrawable()));
            return from shown in _shown
                   from drawable in acquired
                   let texture = drawable.Texture
                   let size = new SKSizeI((int)texture.Width, (int)texture.Height)
                   where size == Pixels
                   let format = AppKitPixels.Format(shown.Painting.Extended, size).Image
                   select new GraphiteDevice.FrameWork(drawable, texture, format, drawn => Recorded(drawn, shown.Painting, format), Submitted, failed => {
                       Finished(failed);
                       settled();
                   });
        }).Run();
        if (frame.ToOption().Flatten().IsNone) acquired.Iter(drawable => {
            drawable.Dispose();
            Invalidate();
        });
        return frame;

        Fin<Seq<ResourceLease>> Recorded(SKCanvas drawn, Painting painting, SKImageInfo format) {
            PaneBackdrop beneath = backdrop();
            ResourceLease snapshot = painting.Retain();
            return Painted(painting, format, renderer, beneath, device.Generation, info => SKSurface.Create(device.Recorder, info), surface => {
                using SKPaint copy = new() { BlendMode = SKBlendMode.Src };
                drawn.Clear(SKColors.Transparent);
                surface.Draw(drawn, 0f, 0f, copy);
                return unit;
            }).Map(lease => Seq(snapshot, lease)).MapFail(error => fun(snapshot.Dispose)().Return(error));
        }
    }

    internal Fin<Unit> PresentRaster(Func<bool, PaneRenderer> renderer, PaneBackdrop backdrop) {
        return _shown.Filter(_ => Stale).Map(static shown => shown.Painting).Map(painting =>
            Painted(painting, AppKitPixels.Format(painting.Extended, Pixels).Image, renderer, backdrop, 0L, static info => SKSurface.Create(info),
                surface => AppKitPixels.Read(surface, painting.Extended, Published)).Map(lease => {
                    lease.Dispose();
                    (_dirty, _fullDamage, _damage) = (false, false, []);
                    return unit;
                })).IfNone(unit);

        Unit Published(CGImage image) {
            CALayer layer = _fallback.IfNone(() => {
                CALayer created = new() { ContentsGravity = CALayer.GravityTopLeft.ToString() };
                Layer.InsertSublayer(created, 0);
                _fallback = Some(created);
                return created;
            });
            (layer.Frame, layer.ContentsScale, layer.Contents) = (Layer.Bounds, _scale, image);
            return unit;
        }
    }

    private SKSizeI Pixels => new((int)Layer.DrawableSize.Width, (int)Layer.DrawableSize.Height);

    private Fin<ResourceLease> Painted(Painting painting, SKImageInfo format, Func<bool, PaneRenderer> renderer, PaneBackdrop backdrop,
        long generation, Func<SKImageInfo, SKSurface?> create, Func<SKSurface, Fin<Unit>> present)
        => Try.lift(Fin<ResourceLease> () => {
            if (!_surface.Exists(held => held.Generation == generation && held.Format.Equals(format))) {
                Abandon();
                (_surface, _fullDamage) = (Optional(create(format)).Map(made => (generation, format, made)), true);
            }

            return _surface.ToFin(Fault.Of(SkiaReason.Refused, format)).Bind(held => {
                SKCanvas canvas = held.Surface.Canvas;
                using SKAutoCanvasRestore restored = new(canvas);
                canvas.Scale(format.Width / (float)_bounds.Width, format.Height / (float)_bounds.Height);
                canvas.Translate(-(float)_bounds.Left, -(float)_bounds.Top);
                return renderer(painting.Extended).Render(canvas, painting, backdrop, Some<Seq<SKRect>>(_fullDamage ? [] : _damage)).RunSafe()
                    .Bind(lease => Try.lift(Fin<Unit> () => present(held.Surface)).Run().Map(_ => lease).MapFail(error => fun(lease.Dispose)().Return(error)));
            });
        }).Run().MapFail(error => fun(() => Invalidate())().Return(error));

    private void Submitted() {
        (_dirty, _fullDamage, _damage, _presenting) = (false, false, [], true);
        _link.Iter(static held => held.Link.Paused = true);
    }

    private void Finished(bool failed) {
        _presenting = false;
        if (failed) Invalidate();
        if (_released) Relinquish();
    }

    // --- [CLEANUP]

    private void Relinquish() {
        _shown.Iter(static held => held.Lease.Dispose());
        Abandon();
        _fallback.Iter(static layer => {
            layer.RemoveFromSuperLayer();
            layer.Dispose();
        });
        (_shown, _fallback) = (None, None);
        _mask.Dispose();
        Layer.Dispose();
    }

    public void Dispose() {
        if (_released) return;
        _released = true;
        Unlink();
        if (!_presenting) Relinquish();
    }
}
