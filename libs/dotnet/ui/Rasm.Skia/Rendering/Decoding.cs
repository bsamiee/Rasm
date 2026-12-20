using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using BitFaster.Caching;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;
using SkiaSharp.Resources;
using SkiaSharp.Skottie;
using SuperLinq;
using Svg;
using Svg.Model;
using Svg.Skia;
using Svg.Skia.TypefaceProviders;

namespace Rasm.Skia.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct DecodedKey(ImageSource.Encoded Source, SKSizeI Pixels, SKSamplingOptions Sampling);

internal closed record ArtKey {
    internal sealed record Lottie(Icon.Art Source, bool Shaded) : ArtKey;

    internal sealed record Vector(Icon.Art Source, bool Shaded, Option<SKColor> Current, HashMap<string, SKColor> Classes, HashMap<string, SKColor> Keywords) : ArtKey;
}

// --- [SERVICES] ------------------------------------------------------------------------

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
        double fps = animation.Fps;
        Lock gate = new();
        return new(animation,
            Some<Func<NodaTime.Duration, double>>(now => Math.Floor(Decoded.Elapsed(now, period).TotalSeconds * fps)),
            sample => bounds is { Width: > 0f, Height: > 0f }
                ? Some(Locked(gate, () => PaintCache.Recorded(bounds, canvas => {
                    animation.SeekFrame(sample);
                    animation.Render(canvas, bounds);
                })))
                : None);
    }

    internal static LoadedArtwork Vector(SKSvg svg) {
        Lock gate = new();
        return svg.HasAnimations
            ? new(svg, Some<Func<NodaTime.Duration, double>>(static now => now.TotalSeconds), sample => Locked(gate, () => {
                svg.SetAnimationTime(TimeSpan.FromSeconds(sample));
                return Optional(svg.Picture).Filter(static picture => picture.CullRect is { Width: > 0f, Height: > 0f })
                    .Map(picture => PaintCache.Recorded(picture.CullRect, svg.Draw));
            }))
            : new(svg, None, _ => Optional(svg.Picture).Filter(static picture => picture.CullRect is { Width: > 0f, Height: > 0f }));
    }

    private static T Locked<T>(Lock gate, Func<T> action) {
        lock (gate)
            return action();
    }

    public void Dispose() => source.Dispose();
}

internal abstract class Decoded : IDisposable {
    private Decoded() { }

    internal abstract long ApproximateBytes { get; }

    internal abstract Option<SKImage> At(ResourceLease resources, NodaTime.Duration now);

    public abstract void Dispose();

    internal static NodaTime.Duration Elapsed(NodaTime.Duration now, NodaTime.Duration period) {
        if (period <= NodaTime.Duration.Zero)
            return NodaTime.Duration.Zero;

        Int128 cycle = period.ToInt128Nanoseconds();
        Int128 remaining = now.ToInt128Nanoseconds() % cycle;
        return NodaTime.Duration.FromNanoseconds(remaining < 0 ? remaining + cycle : remaining);
    }

    internal sealed class Still(SKImage image) : Decoded {
        internal override long ApproximateBytes { get; } = image.Info.BytesSize64;

        internal override Option<SKImage> At(ResourceLease resources, NodaTime.Duration now) => Some(image);

        public override void Dispose() => image.Dispose();
    }

    internal sealed class Played(Reel reel, SKCodec codec, ImageSource.Encoded source, NodaTime.Duration[] ends, SKImage first) : Decoded {
        private static readonly Comparer<NodaTime.Duration> s_after = Comparer<NodaTime.Duration>.Create(static (end, clock) => end <= clock ? -1 : 1);
        private readonly Lock _gate = new();
        private (int Index, Scoped<SKImage> Frame) _shown = (0, new Scoped<SKImage>(first));
        private bool _disposed;

        internal override long ApproximateBytes { get; } = reel.ApproximateBytes + first.Info.BytesSize64;

        internal override Option<SKImage> At(ResourceLease resources, NodaTime.Duration now) {
            lock (_gate) {
                if (_disposed)
                    return None;

                NodaTime.Duration period = ends[^1];
                int index = period > NodaTime.Duration.Zero
                    ? int.Min(ends.Length - 1, ~System.Array.BinarySearch(ends, Elapsed(now, period), s_after))
                    : 0;
                if (index != _shown.Index)
                    reel.Frame(index).Iter(next => {
                        Scoped<SKImage> prior = _shown.Frame;
                        _shown = (index, new Scoped<SKImage>(next));
                        prior.Dispose();
                    });

                Lifetime<SKImage>? lifetime = null;
                try {
                    if (!_shown.Frame.TryCreateLifetime(out lifetime))
                        return None;

                    SKImage image = lifetime.Value;
                    resources.Pin(lifetime, _shown.Frame);
                    lifetime = null;
                    return Some(image);
                } finally {
                    lifetime?.Dispose();
                }
            }
        }

        public override void Dispose() {
            Scoped<SKImage>? shown;
            lock (_gate)
                (shown, _disposed) = (_disposed ? null : _shown.Frame, true);

            if (shown is not null)
                Disposables.DisposeAll([shown.Dispose, reel.Dispose, codec.Dispose, source.Dispose]);
        }
    }
}

internal sealed class Reel(SKCodec codec, SKImageInfo raw, Option<(SKImageInfo Output, SKMatrix Placement)> remap, SKSamplingOptions sampling) : IDisposable {
    private readonly SKBitmap _pixels = new();
    private SKSurface? _surface;
    private int _previous = SKCodecOptions.Default.PriorFrame;

    internal Fin<Reel> Prepare()
        => Fault.Unless(_pixels.TryAllocPixels(raw), SkiaReason.Refused, raw).Bind(_ => remap.Match(
            Some: target => Optional(_surface = SKSurface.Create(target.Output)).ToFin(Fault.Of(SkiaReason.Refused, target.Output))
                .Map(surface => {
                    surface.Canvas.SetMatrix(in target.Placement);
                    return this;
                }),
            None: () => this));

    internal long ApproximateBytes => raw.BytesSize64 + remap.Map(static target => target.Output.BytesSize64).IfNone(0L);

    internal Fin<NodaTime.Duration[]> Ends
        => toSeq(Range(0, codec.FrameCount)).TraverseM(index => codec.EncodedFormat is SKEncodedImageFormat.Heif
                ? Read(index).Bind(_ => Duration(index))
                : Duration(index)).As()
            .Map(static durations => durations.Scan(NodaTime.Duration.Zero, static (end, frame) => end + frame).Skip(1).ToArray());

    private Fin<NodaTime.Duration> Duration(int index)
        => codec.GetFrameInfo(index, out SKCodecFrameInfo info)
            ? NodaTime.Duration.FromMilliseconds(int.Max(0, info.Duration))
            : Fault.Of(SkiaReason.Unreadable, index);

    internal Fin<SKImage> Frame(int index)
        => Read(index).Bind(_ => _surface is { } surface
            ? Decoding.Captured(surface, _pixels, sampling)
            : Optional(SKImage.FromBitmap(_pixels)).ToFin(Fault.Of(SkiaReason.Refused, raw)));

    private Fin<Unit> Read(int index) {
        int prior = codec.GetFrameInfo(index, out SKCodecFrameInfo next) && next.RequiredFrame >= 0 && _previous >= next.RequiredFrame
            && _previous < index && codec.GetFrameInfo(_previous, out SKCodecFrameInfo before)
            && before.DisposalMethod is not SKCodecAnimationDisposalMethod.RestorePrevious
            ? _previous
            : SKCodecOptions.Default.PriorFrame;
        return Decoding.Read(codec, raw, _pixels, new SKCodecOptions(index, prior)).BiMap(
            Succ: complete => {
                _previous = complete ? index : SKCodecOptions.Default.PriorFrame;
                return unit;
            },
            Fail: error => {
                _previous = SKCodecOptions.Default.PriorFrame;
                return error;
            });
    }

    public void Dispose() {
        using (_surface)
            _pixels.Dispose();
    }
}

internal sealed class Decoding {

    // --- [STATE]

    private readonly SKSvgSettings _settings;
    private readonly SKFontManager _fonts;

    internal Decoding(SKImageInfo target, Shaping shaping) {
        _fonts = shaping.FontManager;
        _settings = new SKSvgSettings { ColorType = target.ColorType, AlphaType = target.AlphaType };
        _settings.TypefaceProviders = [new EmbeddedFaces(shaping), .. _settings.TypefaceProviders ?? []];
    }

    // --- [KEYS]

    internal static Option<DecodedKey> Requested(LayoutNode layout, View.Image image, ImageSource.Encoded encoded, float scale) {
        ImageRules rules = image.Rules;
        SKSize content = layout.ContentBox.Size;
        SKSizeI native = encoded.Info.Size;
        SKSizeI requested = rules.ResolvePixels(content, scale, Some(native));
        if (requested.IsEmpty || !ImageRules.FinitePositive(content))
            return None;

        SKSamplingOptions minification = rules.Rendering.Minification;
        bool discrete = minification is { UseCubic: false, IsAniso: false, Filter: SKFilterMode.Nearest, Mipmap: SKMipmapMode.None };
        SKSizeI pixels = encoded.Animated || rules.Scale.IsSome || discrete
            ? rules.FootprintPolicy.Rasterized(native.Width, native.Height, 1f, Some(native))
            : requested;
        SKSamplingOptions sampling = pixels == native || discrete || rules.Scale.IsSome
            ? SKSamplingOptions.Default
            : minification.IsAniso ? new(SKFilterMode.Linear, SKMipmapMode.Linear) : minification;
        return Some(new DecodedKey(encoded, pixels, sampling));
    }

    internal static Seq<(ColorValue Token, Seq<string> Keywords)> Keywords { get; } = [
        (new ColorValue.Ground(), ["Canvas", "Window"]),
        (new ColorValue.Ink(Ink.Strong), ["CanvasText", "WindowText", "ButtonText", "FieldText"]),
        (new ColorValue.Ink(Ink.Faint), ["GrayText"]),
        (new ColorValue.Ink(Ink.Mark), ["ButtonBorder"]),
        (new ColorValue.Fill(), ["ButtonFace", "Field"]),
        (new ColorValue.Hue(PaletteHue.Accent), ["AccentColor", "LinkText", "Highlight", "SelectedItem"]),
        (new ColorValue.Contrasting(new ColorValue.Hue(PaletteHue.Accent), [new ColorValue.Ground(), new ColorValue.Ink(Ink.Strong)]),
            ["AccentColorText", "HighlightText", "SelectedItemText"]),
    ];

    // --- [LOADS]

    internal Fin<LoadedArtwork> Load(ArtKey key)
        => key switch {
            ArtKey.Lottie lottie => Motion(lottie),
            ArtKey.Vector vector => Vector(vector),
        };

    private static Fin<TResult> Loaded<T, TResult>(Func<T?> open, object source, Func<T, Fin<TResult>> decode) where T : class, IDisposable
        => Try.lift(() => Optional(open()).ToFin(Fault.Of(SkiaReason.Unreadable, source))).Run()
            .Bind(resource => Try.lift(() => decode(resource)).Run().MapFail(error => resource.Using(_ => error)));

    internal static Fin<Decoded> Decode(DecodedKey key)
        => key.Source.Animated
            ? key.Source.Retain().ToFin(Fault.Of(SkiaReason.Unreadable, key.Source.Info)).Bind(held =>
                Loaded(() => SKCodec.Create(held.Data), held.Data.Size, codec => Animated(held, codec, key)).MapFail(error => held.Using(_ => error)))
            : DecodeStill(key, CancellationToken.None);

    internal static Fin<Decoded> DecodeStill(DecodedKey key, CancellationToken cancellation) {
        cancellation.ThrowIfCancellationRequested();
        return key.Source.Retain().ToFin(Fault.Of(SkiaReason.Unreadable, key.Source.Info)).Bind(held => held.Using(source => {
            using SKCodec? codec = SKCodec.Create(source.Data);
            return Optional(codec).ToFin(Fault.Of(SkiaReason.Unreadable, source.Data.Size)).Bind(read => StillPixels(read, key, cancellation));
        }));
    }

    private static Fin<Decoded> Animated(ImageSource.Encoded held, SKCodec codec, DecodedKey key)
        => OpenReel(codec, key).Bind(reel => Try.lift(() => reel.Ends.Bind(ends =>
                ends.Length is 0 ? Fault.Of(SkiaReason.Unreadable, codec.FrameCount)
                    : reel.Frame(0).Map<Decoded>(first => new Decoded.Played(reel, codec, held, ends, first))))
            .Run().MapFail(error => reel.Using(_ => error)));

    private static Fin<Reel> OpenReel(SKCodec codec, DecodedKey key) {
        SKImageInfo raw = codec.Info.WithAlphaType(SKAlphaType.Premul);
        Option<(SKImageInfo Output, SKMatrix Placement)> remap = codec.EncodedOrigin is SKEncodedOrigin.TopLeft && raw.Size == key.Pixels
            ? None : Some((SurfaceInfo(raw, key.Pixels), Placement(codec.EncodedOrigin, raw.Size, key.Pixels)));
        return Loaded(() => new Reel(codec, raw, remap, key.Sampling), raw, static reel => reel.Prepare());
    }

    private static SKImageInfo SurfaceInfo(SKImageInfo info, SKSizeI size)
        => info.WithSize(size).WithColorType(info.ColorType switch {
            SKColorType.Rgba8888 or SKColorType.Bgra8888 or SKColorType.RgbaF16 => info.ColorType,
            SKColorType.RgbaF32 or SKColorType.Rgba1010102 or SKColorType.Bgra1010102 or SKColorType.Rgb101010x
                or SKColorType.Bgr101010x or SKColorType.Rgba16161616 => SKColorType.RgbaF16,
            _ => SKImageInfo.PlatformColorType,
        });

    private Fin<LoadedArtwork> Motion(ArtKey.Lottie key) {
        using AnimationBuilder builder = Animation.CreateBuilder();
        using DataUriResourceProvider embedded = new(preDecode: true);
        return Optional(builder.SetFontManager(_fonts).SetResourceProvider(embedded).Build(key.Source.Shown(key.Shaded)))
            .ToFin(Fault.Of(SkiaReason.Unreadable, key.Source.Key))
            .Map(LoadedArtwork.Played);
    }

    private Fin<LoadedArtwork> Vector(ArtKey.Vector key) {
        using Stream held = key.Source.Shown(key.Shaded).AsStream();
        SvgDictionarySystemColorProvider colors = new(key.Keywords.AsIterable()
            .ToDictionary(static pair => pair.Key, static pair => Drawn(pair.Value), StringComparer.OrdinalIgnoreCase));
        SvgParameters parameters = new(
            Entities: null,
            Css: key.Classes.IsEmpty ? null : string.Concat(key.Classes.AsIterable().Select(static pair => string.Create(CultureInfo.InvariantCulture,
                $".{pair.Key}{{fill:#{pair.Value.Red:x2}{pair.Value.Green:x2}{pair.Value.Blue:x2};fill-opacity:{pair.Value.Alpha / 255f}}}"))),
            CurrentColor: key.Current.Map(Drawn).ToNullable());
        return Loaded(static () => new SKSvg(), key.Source.Key, loaded => {
            _settings.CopyTo(loaded.Settings);
            loaded.Settings.SystemColorProvider = colors;
            return Optional(loaded.Load(held, parameters)).ToFin(Fault.Of(SkiaReason.Unreadable, key.Source.Key))
                .Map(_ => LoadedArtwork.Vector(loaded));
        }).MapFail(error => error.HasException<SvgProcessingLimitException>() ? Fault.Of(SkiaReason.Refused, key.Source.Key, inner: error) : error);
    }

    // --- [DECODING]

    private static Fin<Decoded> StillPixels(SKCodec codec, DecodedKey key, CancellationToken cancellation) {
        SKEncodedOrigin origin = codec.EncodedOrigin;
        SKImageInfo native = codec.Info is { AlphaType: SKAlphaType.Opaque } opaque ? opaque : codec.Info.WithAlphaType(SKAlphaType.Premul);
        SKSizeI supported = key.Source.CanonicalSize(codec, key.Pixels);
        SKImageInfo raw = native.WithSize(ImageSource.Encoded.Oriented(origin, supported).Shown);
        using SKBitmap pixels = new();
        return ReadAt(raw).BindFail(error => raw.Size == native.Size ? error : ReadAt(native))
            .Bind(_ => Shown()).Map<Decoded>(static image => new Decoded.Still(image));

        Fin<bool> ReadAt(SKImageInfo info) {
            cancellation.ThrowIfCancellationRequested();
            return Fault.Unless(pixels.TryAllocPixels(info), SkiaReason.Refused, info).Bind(_ => Read(codec, info, pixels, SKCodecOptions.Default));
        }

        Fin<SKImage> Shown() {
            cancellation.ThrowIfCancellationRequested();
            pixels.SetImmutable();
            if (origin is SKEncodedOrigin.TopLeft && pixels.Info.Size == key.Pixels)
                return Optional(SKImage.FromBitmap(pixels)).ToFin(Fault.Of(SkiaReason.Refused, pixels.Info));

            SKMatrix placement = Placement(origin, pixels.Info.Size, key.Pixels);
            using SKSurface? surface = SKSurface.Create(SurfaceInfo(pixels.Info, key.Pixels));
            surface?.Canvas.SetMatrix(in placement);
            return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, key.Pixels)).Bind(owned => Captured(owned, pixels, key.Sampling));
        }
    }

    private static SKMatrix Placement(SKEncodedOrigin origin, SKSizeI stored, SKSizeI pixels) {
        (SKSizeI shown, SKMatrix orientation) = ImageSource.Encoded.Oriented(origin, stored);
        return shown == pixels
            ? orientation
            : orientation.PostConcat(ImageFit.Mapping(SKRect.Create(shown), SKRect.Create(pixels)));
    }

    internal static Fin<SKImage> Captured(SKSurface surface, SKBitmap pixels, SKSamplingOptions sampling) {
        surface.Canvas.DrawBitmap(pixels, 0f, 0f, sampling, PaintCache.SourcePaint);
        return Optional(surface.Snapshot()).ToFin(Fault.Of(SkiaReason.Refused, pixels.Info));
    }

    internal static Fin<bool> Read(SKCodec codec, SKImageInfo raw, SKBitmap into, SKCodecOptions options)
        => codec.GetPixels(raw, into.GetPixels(), into.RowBytes, options) switch {
            SKCodecResult.Success => true,
            SKCodecResult.IncompleteInput => false,
            var result => Fault.Of(SkiaReason.Unreadable, result),
        };

    private static Color Drawn(SKColor color) => Color.FromArgb(color.Alpha, color.Red, color.Green, color.Blue);

    private sealed class EmbeddedFaces(Shaping shaping) : ITypefaceProvider {
        public SKTypeface? FromFamilyName(string fontFamily, SKFontStyleWeight fontWeight, SKFontStyleWidth fontWidth, SKFontStyleSlant fontStyle)
            => toSeq(fontFamily.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
                .Choose(family => shaping.Matching(family.Trim('\'', '"'), fontWeight, fontWidth, fontStyle)).Head.ValueUnsafe();
    }
}
