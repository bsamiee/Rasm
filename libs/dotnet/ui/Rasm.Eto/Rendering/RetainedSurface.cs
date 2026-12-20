using Rasm.Skia;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Eto.Rendering;

// --- [SERVICES] ------------------------------------------------------------------------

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
