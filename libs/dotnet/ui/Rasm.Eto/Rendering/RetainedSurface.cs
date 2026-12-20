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
        Func<SKCanvas, Seq<SKRect>, Fin<ResourceLease>> draw, Func<SKSurface, Fin<Unit>> present)
        => Surface(generation, format, create).Bind(surface => {
            using SKAutoCanvasRestore restored = new(surface.Canvas);
            surface.Canvas.Scale(format.Width / bounds.Width, format.Height / bounds.Height);
            surface.Canvas.Translate(-bounds.Left, -bounds.Top);
            return draw(surface.Canvas, Initialized ? damage : []).Bind(lease =>
                Try.lift(Fin<Unit> () => present(surface)).Run().Map(_ => {
                    Initialized = true;
                    return lease;
                }).MapFail(error => fun(lease.Dispose)().Return(error)));
        });

    private Fin<SKSurface> Surface(long generation, SKImageInfo format, Func<SKImageInfo, SKSurface?> create)
        => _current.Filter(held => held.Generation == generation && held.Format.Equals(format))
            .Map(static held => held.Surface).Match(
                Some: static held => held,
                None: () => {
                    Dispose();
                    return Try.lift(() => Optional(create(format))).Run()
                        .Bind(surface => surface.ToFin(Fault.Of(SkiaReason.Refused, format)))
                        .Map(surface => {
                            _current = Some((generation, format, surface));
                            return surface;
                        });
                });

    public void Dispose() {
        Option<(long Generation, SKImageInfo Format, SKSurface Surface)> prior = _current;
        (_current, Initialized) = (None, false);
        prior.Iter(static held => held.Surface.Dispose());
    }
}
