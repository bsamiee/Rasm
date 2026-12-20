using SkiaSharp;
using SkiaSharp.Skottie;
using Svg.Skia;

namespace Rasm.Skia.Rendering;

internal sealed class LoadedArtwork(
    IDisposable source,
    Option<Func<NodaTime.Duration, double>> clock,
    Func<double, Option<SKPicture>> frame) : IDisposable {
    internal bool Animated => clock.IsSome;
    internal Option<double> Sample(NodaTime.Duration now) => clock.Map(sample => sample(now));
    internal Option<SKPicture> Frame(double sample) => frame(sample);

    internal static LoadedArtwork Played(Animation animation) {
        NodaTime.Duration period = animation.Duration.ToDuration();
        SKRect bounds = SKRect.Create(animation.Size);
        return new(animation, Some<Func<NodaTime.Duration, double>>(now => Math.Floor(Decoded.Phase(now, period) * period.TotalSeconds * animation.Fps)),
            sample => PaintCache.Recorded(bounds, canvas => {
                animation.SeekFrame(sample);
                animation.Render(canvas, bounds);
            }));
    }

    internal static LoadedArtwork Vector(SKSvg svg)
        => svg.HasAnimations
            ? new(svg, Some<Func<NodaTime.Duration, double>>(static now => now.TotalSeconds), sample => {
                svg.SetAnimationTime(TimeSpan.FromSeconds(sample));
                return Optional(svg.Picture).Map(picture => PaintCache.Recorded(picture.CullRect, svg.Draw));
            })
            : new(svg, None, _ => Optional(svg.Picture));

    public void Dispose() => source.Dispose();
}
