using System.Drawing;
using System.Globalization;
using BitFaster.Caching;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;
using SkiaSharp.Resources;
using SkiaSharp.Skottie;
using Svg;
using Svg.Model;
using Svg.Skia;
using Svg.Skia.TypefaceProviders;

namespace Rasm.Skia.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct DecodedKey(ImageSource.Encoded Source, SKSizeI Pixels, SKSamplingOptions Sampling);

internal closed record ArtKey {
    internal sealed record Lottie(Icon.Art Source, bool Shaded) : ArtKey;

    internal sealed record Vector(Icon.Art Source, bool Shaded, Option<SKColor> Current, HashMap<(string Name, SKPaintStyle Style), SKColor> Classes, HashMap<string, SKColor> Keywords) : ArtKey;
}

internal sealed class LoadedArtwork(IDisposable source, long bytes, Option<Func<NodaTime.Duration, double>> clock, Func<double, Option<SKPicture>> frame) : IDisposable {
    private readonly Lock _gate = new();

    internal bool Animated => clock.IsSome;
    internal long ApproximateBytes => bytes;

    internal static LoadedArtwork Played(Animation animation, long bytes) {
        NodaTime.Duration period = animation.Duration.ToDuration();
        SKRect bounds = SKRect.Create(animation.Size);
        double fps = animation.Fps;
        return new(animation, bytes, Some<Func<NodaTime.Duration, double>>(now => Math.Floor(Decoded.Elapsed(now, period).TotalSeconds * fps)), sample => bounds is { Width: > 0f, Height: > 0f }
            ? Some(PaintCache.Recorded(bounds, canvas => {
                animation.SeekFrame(sample);
                animation.Render(canvas, bounds);
            }))
            : None);
    }

    internal static LoadedArtwork Vector(SKSvg svg, SKPicture initial) {
        return svg.HasAnimations
            ? new(svg, initial.ApproximateBytesUsed, Some<Func<NodaTime.Duration, double>>(static now => now.TotalSeconds), sample => {
                svg.SetAnimationTime(TimeSpan.FromSeconds(sample));
                return Drawn().Map(picture => PaintCache.Recorded(picture.CullRect, svg.Draw));
            })
            : new(svg, initial.ApproximateBytesUsed, None, _ => Drawn());

        Option<SKPicture> Drawn() => Optional(svg.Picture).Filter(static picture => picture.CullRect is { Width: > 0f, Height: > 0f });
    }

    internal Option<double> Sample(NodaTime.Duration now) => clock.Map(sample => sample(now));

    internal Option<SKPicture> Frame(double sample) {
        lock (_gate)
            return frame(sample);
    }

    public void Dispose() => source.Dispose();
}

internal abstract class Decoded(long bytes) : IDisposable {
    internal sealed class Still(SKImage image) : Decoded(image.Info.BytesSize64) {
        internal override SKImage At(ResourceLease resources, NodaTime.Duration now) => image;

        public override void Dispose() => image.Dispose();
    }

    internal sealed class Played(Reel reel, SKCodec codec, IDisposable source, Seq<NodaTime.Duration> ends, SKImage first) : Decoded(reel.ApproximateBytes + first.Info.BytesSize64) {
        private readonly Lock _gate = new();
        private (int Index, Scoped<SKImage> Frame) _shown = (0, new Scoped<SKImage>(first));

        internal override SKImage At(ResourceLease resources, NodaTime.Duration now) {
            lock (_gate) {
                NodaTime.Duration period = ends[^1];
                int index = period > NodaTime.Duration.Zero ? ends.AsSpan().UpperBound(Elapsed(now, period)) : 0;
                if (index != _shown.Index)
                    reel.Frame(index).Iter(next => {
                        Scoped<SKImage> prior = _shown.Frame;
                        _shown = (index, new Scoped<SKImage>(next));
                        prior.Dispose();
                    });

                return resources.Hold(_shown.Frame.CreateLifetime());
            }
        }

        public override void Dispose() => Disposables.DisposeAll([_shown.Frame.Dispose, reel.Dispose, codec.Dispose, source.Dispose]);
    }

    internal long ApproximateBytes => bytes;
    internal abstract SKImage At(ResourceLease resources, NodaTime.Duration now);

    internal static NodaTime.Duration Elapsed(NodaTime.Duration now, NodaTime.Duration period) {
        if (period <= NodaTime.Duration.Zero)
            return NodaTime.Duration.Zero;

        Int128 cycle = period.ToInt128Nanoseconds();
        Int128 remaining = now.ToInt128Nanoseconds() % cycle;
        return NodaTime.Duration.FromNanoseconds(remaining < 0 ? remaining + cycle : remaining);
    }

    public abstract void Dispose();
}

internal sealed class Reel(SKCodec codec, SKImageInfo raw, Option<(SKImageInfo Output, SKMatrix Placement)> remap, SKSamplingOptions sampling) : IDisposable {
    private readonly SKBitmap _pixels = new();
    private SKSurface? _surface;
    private int _previous = SKCodecOptions.Default.PriorFrame;

    internal long ApproximateBytes => raw.BytesSize64 + remap.Map(static target => target.Output.BytesSize64).IfNone(0L);

    internal Fin<Seq<NodaTime.Duration>> Ends
        => toSeq(Range(0, codec.FrameCount)).TraverseM(index => codec.EncodedFormat is SKEncodedImageFormat.Heif
                ? Read(index).Bind(_ => Duration(index))
                : Duration(index)).As()
            .Map(static durations => durations.Scan(NodaTime.Duration.Zero, static (end, frame) => end + frame).Tail.Strict());

    internal Fin<Reel> Prepare()
        => Fault.Unless(_pixels.TryAllocPixels(raw), SkiaReason.Refused, raw).Bind(_ => remap.Match(
            Some: target => Optional(_surface = SKSurface.Create(target.Output)).ToFin(Fault.Of(SkiaReason.Refused, target.Output))
                .Map(surface => {
                    surface.Canvas.SetMatrix(in target.Placement);
                    return this;
                }),
            None: () => this));

    internal Fin<SKImage> Frame(int index)
        => Read(index).Bind(_ => _surface is { } surface
            ? Decoding.Captured(surface, _pixels, sampling)
            : Optional(SKImage.FromBitmap(_pixels)).ToFin(Fault.Of(SkiaReason.Refused, raw)));

    private Fin<NodaTime.Duration> Duration(int index)
        => codec.GetFrameInfo(index, out SKCodecFrameInfo info)
            ? NodaTime.Duration.FromMilliseconds(int.Max(0, info.Duration))
            : Fault.Of(SkiaReason.Unreadable, index);

    private Fin<Unit> Read(int index) {
        int prior = codec.GetFrameInfo(index, out SKCodecFrameInfo next) && next.RequiredFrame >= 0 && _previous >= next.RequiredFrame
            && _previous < index && codec.GetFrameInfo(_previous, out SKCodecFrameInfo before)
            && before.DisposalMethod is not SKCodecAnimationDisposalMethod.RestorePrevious
            ? _previous
            : SKCodecOptions.Default.PriorFrame;
        _previous = SKCodecOptions.Default.PriorFrame;
        return Decoding.Read(codec, raw, _pixels, new SKCodecOptions(index, prior)).Map(complete => {
            _pixels.NotifyPixelsChanged();
            if (complete)
                _previous = index;
            return unit;
        });
    }

    public void Dispose() {
        using (_surface)
            _pixels.Dispose();
    }
}

internal sealed class Decoding {
    private sealed class EmbeddedFaces(FontCatalog fonts) : ITypefaceProvider {
        public SKTypeface? FromFamilyName(string fontFamily, SKFontStyleWeight fontWeight, SKFontStyleWidth fontWidth, SKFontStyleSlant fontStyle)
            => toSeq(fontFamily.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
                .Choose(family => fonts.Match(family.Trim('\'', '"'), fontWeight, fontWidth, fontStyle)).Head.ValueUnsafe();
    }

    internal static Seq<(ColorValue Token, Seq<string> Keywords)> Keywords { get; } = [
        (new ColorValue.Ground(), ["Canvas", "Window"]),
        (new ColorValue.Ink(Ink.Strong), ["CanvasText", "WindowText", "ButtonText", "FieldText"]),
        (new ColorValue.Ink(Ink.Faint), ["GrayText"]),
        (new ColorValue.Ink(Ink.Mark), ["ButtonBorder"]),
        (new ColorValue.Fill(), ["ButtonFace", "Field"]),
        (new ColorValue.Hue(HueRole.Accent), ["AccentColor", "LinkText", "Highlight", "SelectedItem"]),
        (new ColorValue.Contrasting(new ColorValue.Hue(HueRole.Accent), [new ColorValue.Ground(), new ColorValue.Ink(Ink.Strong)]),
            ["AccentColorText", "HighlightText", "SelectedItemText"]),
    ];

    private readonly SKSvgSettings _settings;
    private readonly SKFontManager _fonts;

    internal Decoding(SKImageInfo target, FontCatalog fonts) {
        _fonts = fonts.Manager;
        _settings = new SKSvgSettings { ColorType = target.ColorType, AlphaType = target.AlphaType };
        _settings.TypefaceProviders = [new EmbeddedFaces(fonts), .. _settings.TypefaceProviders ?? []];
    }

    // --- [LOADS]

    internal Fin<LoadedArtwork> Load(ArtKey key)
        => key switch {
            ArtKey.Lottie lottie => Motion(lottie),
            ArtKey.Vector vector => Vector(vector),
        };

    internal static Fin<Decoded> Decode(DecodedKey key, CancellationToken cancellation) {
        cancellation.ThrowIfCancellationRequested();
        Fin<IDisposable> source = key.Source.Leased();
        return key.Source.Animated
            ? source.Transferring(held => Codec().Transferring(codec => Animated(held, codec, key)))
            : source.Bind(held => held.Using(_ => Codec().Bind(codec => codec.Using(read => StillPixels(read, key, cancellation)))));

        Fin<SKCodec> Codec() => Opened(() => SKCodec.Create(key.Source.Data), key.Source.Data.Size);
    }

    private static Fin<T> Opened<T>(Func<T?> open, object source) where T : class, IDisposable
        => Try.lift(() => Optional(open()).ToFin(Fault.Of(SkiaReason.Unreadable, source))).Run();

    private static Fin<Decoded> Animated(IDisposable held, SKCodec codec, DecodedKey key) {
        SKImageInfo raw = codec.Info.WithAlphaType(SKAlphaType.Premul);
        Option<(SKImageInfo Output, SKMatrix Placement)> remap = codec.EncodedOrigin is SKEncodedOrigin.TopLeft && raw.Size == key.Pixels
            ? None : Some((SurfaceInfo(raw, key.Pixels), Placement(codec.EncodedOrigin, raw.Size, key.Pixels)));
        return Try.lift(() => new Reel(codec, raw, remap, key.Sampling)).Run().Transferring(reel =>
            from ready in reel.Prepare()
            from ends in ready.Ends
            from _ in Fault.Unless(!ends.IsEmpty, SkiaReason.Unreadable, codec.FrameCount)
            from first in ready.Frame(0)
            select (Decoded)new Decoded.Played(ready, codec, held, ends, first));
    }

    private static SKImageInfo SurfaceInfo(SKImageInfo info, SKSizeI size)
        => info.WithSize(size).WithColorType(info.ColorType switch {
            SKColorType.Rgba8888 or SKColorType.Bgra8888 => info.ColorType,
            var type when ColorBoundary.Extended(type) || type is SKColorType.Rgba1010102 or SKColorType.Bgra1010102 or SKColorType.Rgb101010x
                or SKColorType.Bgr101010x or SKColorType.Rgba16161616 => SKColorType.RgbaF16,
            _ => SKImageInfo.PlatformColorType,
        });

    private Fin<LoadedArtwork> Motion(ArtKey.Lottie key) {
        using AnimationBuilder builder = Animation.CreateBuilder();
        using DataUriResourceProvider embedded = new(preDecode: true);
        SKData data = key.Source.Shown(key.Shaded);
        return Opened(() => builder.SetFontManager(_fonts).SetResourceProvider(embedded).Build(data), key.Source.Key)
            .Transferring(animation => Fin.Succ(LoadedArtwork.Played(animation, data.Size)));
    }

    private Fin<LoadedArtwork> Vector(ArtKey.Vector key) {
        using Stream held = key.Source.Shown(key.Shaded).AsStream();
        SvgDictionarySystemColorProvider colors = new(key.Keywords.AsIterable()
            .ToDictionary(static pair => pair.Key, static pair => Drawn(pair.Value), StringComparer.OrdinalIgnoreCase));
        SvgParameters parameters = new(
            Entities: null,
            Css: key.Classes.IsEmpty ? null : string.Concat(key.Classes.AsIterable().Select(static pair => {
                (string name, SKPaintStyle style) = pair.Key;
                SKColor color = pair.Value;
                string Rule(string part) => string.Create(CultureInfo.InvariantCulture,
                    $"{part}:#{color.Red:x2}{color.Green:x2}{color.Blue:x2};{part}-opacity:{(float)color.Alpha / byte.MaxValue};");
                return $".{name}{{{(style is SKPaintStyle.Stroke ? "" : Rule("fill"))}{(style is SKPaintStyle.Fill ? "" : Rule("stroke"))}}}";
            })),
            CurrentColor: key.Current.Map(Drawn).ToNullable());
        return Try.lift(static () => new SKSvg()).Run().Transferring(loaded => {
            _settings.CopyTo(loaded.Settings);
            loaded.Settings.SystemColorProvider = colors;
            return Optional(loaded.Load(held, parameters)).ToFin(Fault.Of(SkiaReason.Unreadable, key.Source.Key))
                .Map(picture => LoadedArtwork.Vector(loaded, picture));
        }).MapFail(error => error.HasException<SvgProcessingLimitException>() ? Fault.Of(SkiaReason.Refused, key.Source.Key, inner: error) : error);
    }

    // --- [DECODING]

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

    private static Fin<Decoded> StillPixels(SKCodec codec, DecodedKey key, CancellationToken cancellation) {
        SKEncodedOrigin origin = codec.EncodedOrigin;
        SKImageInfo native = codec.Info is { AlphaType: SKAlphaType.Opaque } opaque ? opaque : codec.Info.WithAlphaType(SKAlphaType.Premul);
        SKSizeI requested = ImageSource.Encoded.Oriented(origin, key.Pixels).Shown;
        float scale = (float)double.Max((double)requested.Width / native.Width, (double)requested.Height / native.Height);
        SKSizeI proposed = codec.GetScaledDimensions(scale);
        SKImageInfo raw = native.WithSize(Covers(proposed) ? proposed
            : codec.GetScaledDimensions(Sequences.LowerBound(scale, 1f, ratio => Covers(codec.GetScaledDimensions(ratio)))));
        using SKBitmap pixels = new();
        return ReadAt(raw).BindFail(error => raw.Size == native.Size ? error : ReadAt(native))
            .Bind(_ => Shown()).Map<Decoded>(static image => new Decoded.Still(image));

        bool Covers(SKSizeI size) => size.Width >= requested.Width && size.Height >= requested.Height;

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

    private static Color Drawn(SKColor color) => Color.FromArgb(color.Alpha, color.Red, color.Green, color.Blue);
}
