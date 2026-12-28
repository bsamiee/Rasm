using CoreAnimation;
using CoreGraphics;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class RetainedSurface : IDisposable {
    private Option<(long Generation, SKImageInfo Format, SKSurface Surface)> _current;
    internal bool Initialized { get; private set; }

    internal void Invalidate() => Initialized = false;

    internal Fin<ResourceLease> Present(
        long generation, SKImageInfo format, SKRect bounds, Seq<SKRect> damage,
        Func<SKImageInfo, SKSurface?> create,
        Func<SKCanvas, Seq<SKRect>, Fin<ResourceLease>> draw, Func<SKSurface, Fin<Unit>> present) {
        Fin<SKSurface> storage = _current.Filter(held => held.Generation == generation && held.Format.Equals(format)).Map(static held => held.Surface)
            .Match(Some: static held => held, None: () => Try.lift(() => Optional(create(format))).Run()
                .Bind(surface => surface.ToFin(Fault.Of(SkiaReason.Refused, format))).Map(surface => {
                    Option<(long Generation, SKImageInfo Format, SKSurface Surface)> prior = _current;
                    (_current, Initialized) = (Some((generation, format, surface)), false);
                    prior.Iter(static held => held.Surface.Dispose());
                    return surface;
                }));
        return storage.Bind(surface => Try.lift(Fin<ResourceLease> () => {
            SKCanvas canvas = surface.Canvas;
            using SKAutoCanvasRestore restored = new(canvas);
            canvas.Scale(format.Width / bounds.Width, format.Height / bounds.Height);
            canvas.Translate(-bounds.Left, -bounds.Top);
            return draw(canvas, Initialized ? damage : []).Bind(lease =>
                Try.lift(Fin<Unit> () => present(surface)).Run().Map(_ => {
                    Initialized = true;
                    return lease;
                }).MapFail(error => fun(lease.Dispose)().Return(error)));
        }).Run()).MapFail(error => {
            Invalidate();
            return error;
        });
    }

    public void Dispose() {
        Option<(long Generation, SKImageInfo Format, SKSurface Surface)> prior = _current;
        (_current, Initialized) = (None, false);
        prior.Iter(static held => held.Surface.Dispose());
    }
}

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
    private readonly RetainedSurface _surface = new();
    private Option<CALayer> _fallback;
    private Option<(CAMetalDisplayLink Link, DisplayLinkProxy Proxy)> _link;
    private Option<(Painting Painting, ResourceLease Lease)> _pending;
    private Option<(Painting Painting, ResourceLease Lease)> _current;
    private Seq<SKRect> _damage;
    private CGRect _bounds;
    private float _scale = 1f;
    private bool _extended;
    private bool _fullDamage = true;
    private bool _wasHidden = true;
    private bool _presenting;
    private bool _dirty;
    private bool _released;
    private int _references = 1;

    internal AppKitPaneLayer(Func<bool> visible, Action<CAMetalDisplayLinkUpdate> tick) => (_visible, _tick) = (visible, tick);

    internal CAMetalLayer Layer { get; } =
        new() { FramebufferOnly = false, Opaque = false, PresentsWithTransaction = false, ContentsGravity = CALayer.GravityTopLeft.ToString() };

    internal bool RasterFallback { get; private set; }

    internal bool HasLink => _link.IsSome && !RasterFallback && _visible();

    internal bool Stale
        => _dirty && !_presenting && Latest.IsSome && _visible() && Layer.DrawableSize is { Width: var width, Height: var height } && width >= 1 && height >= 1;

    private Option<(Painting Painting, ResourceLease Lease)> Latest => _pending || _current;

    internal SKRect Reach(SKSize size) => Latest.Map(static held => held.Painting.Bounds).IfNone(SKRect.Create(size));

    // --- [CHANGES]

    internal bool Show(Painting painting, Option<(Painting Since, Seq<SKRect> Area)> damage) {
        Option<(Painting Painting, ResourceLease Lease)> latest = Latest;
        if (latest.Exists(held => ReferenceEquals(held.Painting, painting))) return false;
        if (latest.IsNone || painting.Extended != _extended) {
            _extended = painting.Extended;
            (MTLPixelFormat pixels, NSString space, _) = AppKitPixels.Format(_extended);
            using CGColorSpace? colors = CGColorSpace.CreateWithName(space);
            (Layer.PixelFormat, Layer.ColorSpace, Layer.WantsExtendedDynamicRangeContent) = (pixels, colors, _extended);
            Invalidate();
        }

        Option<(Painting Painting, ResourceLease Lease)> stale = _pending;
        _pending = Some((painting, painting.Retain()));
        stale.Iter(static held => held.Lease.Dispose());
        Seq<SKRect> merged = damage.Filter(held => latest.Exists(prior => ReferenceEquals(prior.Painting, held.Since)))
            .Map(held => (_damage + held.Area).Strict()).IfNone(() => {
                _fullDamage = true;
                return [];
            });
        _fullDamage |= merged.Count > MaxDamageRects || !_surface.Initialized;
        _damage = _fullDamage ? [] : merged;
        _dirty = true;
        return true;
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
        _dirty |= Latest.IsSome;
        if (releaseSurface) GraphiteDevice.ReleaseSurface(_surface);
        else _surface.Invalidate();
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
        bool runs = visible && !_presenting && !RasterFallback && (animates || (_dirty && Latest.IsSome));
        _link.Iter(held => held.Link.Paused = !runs);
    }

    // --- [PRESENTATION]

    internal Fin<Option<GraphiteDevice.FrameWork>> Prepared(
        GraphiteDevice device, Option<ICAMetalDrawable> supplied, Func<bool, PaneRenderer> renderer, Func<PaneBackdrop> backdrop, Action settled)
        => Try.lift(Option<GraphiteDevice.FrameWork> () => {
            ICAMetalDrawable? acquired = supplied.ValueUnsafe();
            try {
                if (!Stale) return None;
                if (!device.Device.Equals(Layer.Device)) Layer.Device = device.Device;
                acquired ??= Layer.NextDrawable();
                if (acquired is not { } drawable) return None;
                SKSizeI size = new((int)drawable.Texture.Width, (int)drawable.Texture.Height);
                if (size != new SKSizeI((int)Layer.DrawableSize.Width, (int)Layer.DrawableSize.Height)) {
                    Invalidate();
                    return None;
                }

                if (_bounds.IsEmpty || Promoted.ValueUnsafe() is not { } painting) return None;
                SKImageInfo format = AppKitPixels.Format(painting.Extended, size).Image;

                Fin<Seq<ResourceLease>> Record(SKCanvas drawn) {
                    PaneBackdrop beneath = backdrop();
                    ResourceLease snapshot = painting.Retain();
                    return Try.lift(Fin<ResourceLease> () => Painted(painting, format, renderer, beneath, device.Generation,
                        info => SKSurface.Create(device.Recorder, info), surface => {
                            using SKPaint copy = new() { BlendMode = SKBlendMode.Src };
                            drawn.Clear(SKColors.Transparent);
                            surface.Draw(drawn, 0f, 0f, copy);
                            return unit;
                        })).Run().Map(lease => Seq(snapshot, lease)).MapFail(error => fun(snapshot.Dispose)().Return(error));
                }

                GraphiteDevice.FrameWork owned = new(drawable, format.ColorType, format.ColorSpace, Record, Submitted, failed => {
                    Finished(failed);
                    settled();
                });
                acquired = null;
                return Some(owned);
            } finally {
                acquired?.Dispose();
            }
        }).Run();

    internal Fin<Unit> PresentRaster(Func<bool, PaneRenderer> renderer, PaneBackdrop backdrop) {
        SKSizeI size = new((int)Layer.DrawableSize.Width, (int)Layer.DrawableSize.Height);
        if (!Stale || _bounds.IsEmpty || Promoted.ValueUnsafe() is not { } painting) return unit;
        using ResourceLease snapshot = painting.Retain();
        return Painted(painting, AppKitPixels.Format(painting.Extended, size).Image, renderer, backdrop, 0L, static info => SKSurface.Create(info),
            surface => AppKitPixels.Read(surface, painting.Extended, Published)).Map(lease => {
                lease.Dispose();
                (_dirty, _fullDamage, _damage) = (false, false, []);
                return unit;
            });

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

    private Fin<ResourceLease> Painted(Painting painting, SKImageInfo format, Func<bool, PaneRenderer> renderer, PaneBackdrop backdrop,
        long generation, Func<SKImageInfo, SKSurface?> create, Func<SKSurface, Fin<Unit>> present)
        => _surface.Present(generation, format, new SKRect((float)_bounds.Left, (float)_bounds.Top, (float)_bounds.Right, (float)_bounds.Bottom),
            _fullDamage ? [] : _damage, create, (canvas, damage) => renderer(painting.Extended).Render(canvas, painting, backdrop, Some(damage)).RunSafe(), present);

    private Option<Painting> Promoted {
        get {
            _pending.Iter(next => {
                _current.Iter(static prior => prior.Lease.Dispose());
                (_current, _pending) = (Some(next), None);
            });
            return _current.Map(static held => held.Painting);
        }
    }

    private void Submitted() {
        _references++;
        (_dirty, _fullDamage, _damage, _presenting) = (false, false, [], true);
        _link.Iter(static held => held.Link.Paused = true);
    }

    private void Finished(bool failed) {
        _presenting = false;
        if (failed) Invalidate();
        Relinquished();
    }

    // --- [CLEANUP]

    private void Relinquished() {
        if (--_references is not 0) return;
        _current.Iter(static held => held.Lease.Dispose());
        GraphiteDevice.ReleaseSurface(_surface);
        _fallback.Iter(static layer => {
            layer.RemoveFromSuperLayer();
            layer.Dispose();
        });
        (_current, _fallback) = (None, None);
        _mask.Dispose();
        Layer.Dispose();
    }

    public void Dispose() {
        if (_released) return;
        _released = true;
        Unlink();
        _pending.Iter(static held => held.Lease.Dispose());
        _pending = None;
        Relinquished();
    }
}
