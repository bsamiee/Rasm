using System.Reactive.Disposables;
using CoreAnimation;
using CoreGraphics;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.Skia.Figures;
using Rasm.Skia.Rendering;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class AppKitPaneLayer : IDisposable {
    private sealed class Snapshot(Painting painting) : IDisposable {
        private readonly RefCountDisposable _lease = new(painting.Retain());

        internal Painting Painting { get; } = painting;
        internal IDisposable Retain() => _lease.GetDisposable();
        public void Dispose() => _lease.Dispose();
    }

    private static readonly SKPaint s_copy = new() { BlendMode = SKBlendMode.Src };

    private readonly AppKitPaneView _view;
    private readonly CALayer _mask = new();
    private Option<CALayer> _fallback;
    private Option<CAMetalDisplayLink> _link;
    private Snapshot? _shown;
    private Option<(PaneRenderer Renderer, SKImageInfo Format, SKSurface Surface, IDisposable Owner)> _surface;
    private Option<Seq<SKRect>> _damage;
    private Option<Seq<SKRect>> _painting;
    private CGRect _bounds;
    private bool _wasHidden = true;
    private bool _releaseSurface;
    private bool _released;

    internal CAMetalLayer Layer { get; } =
        new() { FramebufferOnly = false, Opaque = false, PresentsWithTransaction = false, ContentsGravity = CALayer.GravityTopLeft.ToString() };

    internal bool RasterFallback { get; private set; }
    internal bool Extended { get; private set; }

    internal AppKitPaneLayer(AppKitPaneView view) {
        _view = view;
        using CGColor opaque = new(0, 1);
        _mask.BackgroundColor = opaque;
    }

    internal bool HasLink => _link.IsSome && _view.CanDisplay;

    private bool Available => !_released && _painting.IsNone && _view.CanDisplay;
    internal bool Accepts(CAMetalDisplayLink link) => Available && _link.Exists(link.Equals);

    internal bool Stale
        => Available && _damage.IsSome && _shown is not null
            && _bounds.Skia is { Width: > 0f, Height: > 0f } bounds && Figure.Placeable(bounds)
            && Layer.DrawableSize is { Width: var width, Height: var height } && width >= 1 && height >= 1 && width <= int.MaxValue && height <= int.MaxValue;

    internal SKRect Reach(SKSize size) => _shown?.Painting.Bounds ?? SKRect.Create(size);

    private void Abandon() {
        Option<IDisposable> prior = _surface.Map(static held => held.Owner);
        (_surface, _releaseSurface) = (None, false);
        prior.Iter(static owner => owner.Dispose());
    }

    private void Unlink() {
        Option<CAMetalDisplayLink> prior = _link;
        _link = None;
        prior.Iter(Detached);
    }

    private static void Detached(CAMetalDisplayLink link)
        => Seq(IO.lift(() => { link.Delegate = null; }), IO.lift(link.Invalidate), IO.lift(link.Dispose)).RunEvery().Run();

    // --- [CHANGES]

    internal void Show(Painting painting, Option<(Painting Since, Seq<SKRect> Area)> damage) {
        if (ReferenceEquals(_shown?.Painting, painting)) return;
        Snapshot next = new(painting);
        using Snapshot? prior = _shown;
        _shown = next;
        bool extended = painting.Extended;
        if (prior is null || extended != Extended) {
            Extended = extended;
            (MTLPixelFormat pixels, NSString space, _) = AppKitPixels.Format(extended);
            using CGColorSpace? colors = CGColorSpace.CreateWithName(space);
            (Layer.PixelFormat, Layer.ColorSpace, Layer.WantsExtendedDynamicRangeContent) = (pixels, colors, extended);
            Invalidate();
        }

        _damage = Some(damage.Filter(held => !_wasHidden && _damage.ForAll(static pending => !pending.IsEmpty)
                && ReferenceEquals(prior?.Painting, held.Since) && !held.Area.IsEmpty && !held.Area.Exists(rect => rect.Contains(painting.Bounds)))
            .Map(held => (_damage.IfNone([]) + held.Area).Distinct().Strict()).IfNone([]));
    }

    internal void Sized(CGRect bounds, CGSize pixels, CGRect clip, float scale) {
        if (_mask.Frame != clip) _mask.Frame = clip;
        if (!ReferenceEquals(Layer.Mask, _mask)) Layer.Mask = _mask;
        if (_bounds == bounds && Layer.DrawableSize == pixels && Layer.ContentsScale == scale) return;
        _bounds = bounds;
        _fallback.Iter(layer => (layer.Frame, layer.ContentsScale) = (Layer.Bounds, scale));
        (Layer.ContentsScale, Layer.DrawableSize) = (scale, pixels);
        Invalidate();
    }

    internal void Invalidate(bool releaseSurface = false) {
        _damage = Some(Seq<SKRect>());
        if (!releaseSurface) return;
        if (_painting.IsSome) _releaseSurface = true;
        else Abandon();
    }

    internal bool EnterRasterFallback() {
        if (_released || RasterFallback) return false;
        RasterFallback = true;
        _ = Seq(IO.lift(Unlink), IO.lift(() => Invalidate(releaseSurface: true))).RunEvery().Run();
        return true;
    }

    // --- [PACING]

    internal void Attached(bool windowed) {
        Unlink();
        _wasHidden |= !windowed;
        if (windowed && !_released && !RasterFallback) _link = GraphiteDevice.Shared.ToOption().Bind(Linked);
    }

    internal void Synchronize(bool animates) {
        bool visible = _view.CanDisplay;
        if (visible && _wasHidden) Invalidate();
        _wasHidden = !visible;
        _link.Iter(link => link.Paused = !(animates ? Available : Stale));
    }

    private unsafe Option<CAMetalDisplayLink> Linked(GraphiteDevice device)
        => Optional(NSRunLoopMode.Common.GetConstant()).Bind(mode => use(() => {
            Layer.Device = device.Device;
            return new CAMetalDisplayLink(Layer);
        }, Detached).Map(link => {
            NSRunLoop loop = NSRunLoop.Main;
            Selector schedule = new("addToRunLoop:forMode:");
            (link.PreferredFrameLatency, link.Paused, link.Delegate) = (1f, true, _view);
            delegate* unmanaged<nint, nint, nint, nint, void> add = (delegate* unmanaged<nint, nint, nint, nint, void>)link.GetMethodForSelector(schedule);
            add(link.Handle, schedule.Handle, loop.Handle, mode.Handle);
            GC.KeepAlive(mode);
            GC.KeepAlive(loop);
            return link;
        }).BracketFail().RunSafe().ToOption());

    // --- [PRESENTING]

    private SKSizeI Pixels => new((int)Layer.DrawableSize.Width, (int)Layer.DrawableSize.Height);

    internal Fin<Option<GraphiteDevice.Frame>> Prepared(
        GraphiteDevice device, Option<ICAMetalDrawable> supplied, Func<bool, PaneRenderer> renderer, Func<PaneBackdrop> backdrop) {
        Option<ICAMetalDrawable> acquired = supplied;
        Fin<Option<GraphiteDevice.Frame>> frame = Try.lift(() => {
            if (!Stale) return Option<GraphiteDevice.Frame>.None;
            if (!device.Device.Equals(Layer.Device)) Layer.Device = device.Device;
            acquired = supplied || Optional(Layer.NextDrawable());
            return from shown in Optional(_shown)
                   from drawable in acquired
                   let texture = drawable.Texture
                   let size = new SKSizeI((int)texture.Width, (int)texture.Height)
                   where size == Pixels && texture.PixelFormat == Layer.PixelFormat && texture.Device.Handle == device.Device.Handle
                   let extended = Extended
                   let format = AppKitPixels.Format(extended, size).Image
                   let bounds = _bounds
                   select new GraphiteDevice.Frame(this, drawable, texture, format, shown.Retain(),
                       drawn => Painted(shown.Painting, format, renderer(extended), backdrop(), bounds, device, surface => {
                           surface.Draw(drawn, 0f, 0f, s_copy);
                           return unit;
                       }));
        }).Run();
        if (frame.ToOption().Flatten().IsNone)
            return acquired.Map(drawable => IO.lift(frame).Ensuring(IO.lift(() => {
                Invalidate();
                drawable.Dispose();
            })).RunSafe()).IfNone(frame);
        (_painting, _damage) = (_damage, None);
        return frame;
    }

    internal Fin<Unit> PresentRaster(Func<bool, PaneRenderer> renderer, PaneBackdrop backdrop) {
        return Optional(_shown).Filter(_ => Stale).Map(shown => {
            (_painting, _damage) = (_damage, None);
            return (from snapshot in use(shown.Retain)
                    from lease in use(IO.lift(() => Painted(shown.Painting, AppKitPixels.Format(Extended, Pixels).Image, renderer(Extended), backdrop,
                        _bounds, None, surface => AppKitPixels.Read(surface, Published))))
                    select unit).Bracket().Ensuring(result => IO.lift(() => Finished(result.IsFail))).RunSafe();
        }).IfNone(unit);

        Unit Published(CGImage image) {
            CALayer layer = _fallback.IfNone(() => {
                CALayer created = new() { ContentsGravity = CALayer.GravityTopLeft.ToString() };
                Layer.InsertSublayer(created, 0);
                _fallback = Some(created);
                return created;
            });
            (layer.Frame, layer.ContentsScale, layer.Contents) = (Layer.Bounds, Layer.ContentsScale, image);
            return unit;
        }
    }

    private Fin<ResourceLease> Painted(Painting painting, SKImageInfo format, PaneRenderer painter, PaneBackdrop backdrop, CGRect bounds,
        Option<GraphiteDevice> device, Func<SKSurface, Fin<Unit>> present)
        => Try.lift(Fin<ResourceLease> () => {
            if (!_surface.Exists(held => ReferenceEquals(held.Renderer, painter) && held.Format.Equals(format))) {
                Abandon();
                _surface = Optional(device.Match(Some: gpu => SKSurface.Create(gpu.Recorder, format), None: () => SKSurface.Create(format)))
                    .Map(made => (painter, format, made, GraphiteDevice.Owned(device, made)));
                _painting = Some(Seq<SKRect>());
            }

            return _surface.ToFin(Fault.Of(SkiaReason.Refused, format)).Bind(held => {
                SKCanvas canvas = held.Surface.Canvas;
                using SKAutoCanvasRestore restored = new(canvas);
                canvas.Scale(format.Width / (float)bounds.Width, format.Height / (float)bounds.Height);
                canvas.Translate(-(float)bounds.Left, -(float)bounds.Top);
                return painter.Render(canvas, painting, backdrop, _painting).RunSafe().Transferring(lease => present(held.Surface).Map(_ => lease));
            });
        }).Run();

    internal void Finished(bool failed) {
        _painting = None;
        if (failed) Invalidate();
        if (_released) Relinquish();
        else if (_releaseSurface) Abandon();
    }

    // --- [CLEANUP]

    private void Relinquish() {
        Seq<IO<Unit>> releases = Optional(_shown).ToSeq().Map(static held => IO.lift(held.Dispose))
            + Seq(IO.lift(Abandon))
            + _fallback.ToSeq().Bind(static layer => Seq(IO.lift(layer.RemoveFromSuperLayer), IO.lift(layer.Dispose)))
            + Seq(IO.lift(_mask.Dispose), IO.lift(Layer.Dispose));
        (_shown, _fallback) = (null, None);
        _ = releases.RunEvery().Run();
    }

    public void Dispose() {
        if (_released) return;
        _released = true;
        _ = Seq(IO.lift(Unlink), _painting.IsSome ? unitIO : IO.lift(Relinquish)).RunEvery().Run();
    }
}
