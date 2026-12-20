using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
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

internal readonly record struct DecodedKey(ImageSource.Encoded Source, SKSizeI Pixels);

internal closed record ArtKey {
    internal sealed record Lottie(Icon.Art Source, bool Shaded) : ArtKey;

    internal sealed record Vector(Icon.Art Source, bool Shaded, Option<SKColor> Current, HashMap<string, SKColor> Classes, HashMap<string, SKColor> Keywords) : ArtKey;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class Decoded : IDisposable {
    private Decoded() { }

    internal abstract long ApproximateBytes { get; }

    internal abstract SKImage At(NodaTime.Duration now);

    public abstract void Dispose();

    internal static double Phase(NodaTime.Duration now, NodaTime.Duration period)
        => period.TotalTicks switch {
            > 0d => now / period - Math.Floor(now / period),
            _ => 0d,
        };

    internal sealed class Still(SKImage image) : Decoded {
        internal override long ApproximateBytes => Math.Max(1024L, image.Info.BytesSize64);

        internal override SKImage At(NodaTime.Duration now) => image;

        public override void Dispose() => image.Dispose();
    }

    internal sealed class Played(Reel reel, SKCodec codec, ImageSource.Encoded source, Seq<NodaTime.Duration> ends, SKImage first) : Decoded {
        private static readonly Comparer<NodaTime.Duration> s_after = Comparer<NodaTime.Duration>.Create(static (end, clock) => end <= clock ? -1 : 1);
        private readonly NodaTime.Duration[] _ends = [.. ends];
        private (int Index, SKImage Image) _shown = (0, first);

        internal override long ApproximateBytes => Math.Max(4096L, first.Info.BytesSize64 * 3L);

        internal override SKImage At(NodaTime.Duration now) {
            NodaTime.Duration period = _ends[^1];
            int index = int.Min(_ends.Length - 1, ~System.Array.BinarySearch(_ends, period * Phase(now, period), s_after));
            _shown = index == _shown.Index ? _shown : reel.Frame(index).Map(next => (index, Replaced(next))).IfFail(_shown);
            return _shown.Image;
        }

        public override void Dispose() {
            _shown.Image.Dispose();
            reel.Dispose();
            codec.Dispose();
            source.Dispose();
        }

        private SKImage Replaced(SKImage next) {
            _shown.Image.Dispose();
            return next;
        }
    }
}

internal sealed class Reel(SKCodec codec, SKImageInfo raw, SKSurface surface) : IDisposable {
    private readonly SKBitmap _pixels = new();
    private int _previous = SKCodecOptions.Default.PriorFrame;

    internal Fin<Unit> Prepare(SKMatrix orientation) {
        surface.Canvas.SetMatrix(in orientation);
        return Fault.Unless(_pixels.TryAllocPixels(raw), SkiaReason.Refused, raw);
    }

    internal Fin<Seq<NodaTime.Duration>> Ends
        => toSeq(Range(0, codec.FrameCount)).TraverseM(index => codec.EncodedFormat is SKEncodedImageFormat.Heif
                ? Read(index).Bind(_ => Duration(index))
                : Duration(index)).As()
            .Map(static durations => toSeq(durations.Scan(NodaTime.Duration.Zero, static (end, frame) => end + frame).Skip(1)).Strict());

    private Fin<NodaTime.Duration> Duration(int index)
        => codec.GetFrameInfo(index, out SKCodecFrameInfo info) ? NodaTime.Duration.FromMilliseconds(info.Duration) : Fault.Of(SkiaReason.Unreadable, index);

    internal Fin<SKImage> Frame(int index)
        => Read(index).Bind(_ => Decoding.Captured(surface, _pixels));

    private Fin<Unit> Read(int index) {
        int prior = codec.GetFrameInfo(index, out SKCodecFrameInfo next) && next.RequiredFrame >= 0 && _previous >= next.RequiredFrame
            && _previous < index && codec.GetFrameInfo(_previous, out SKCodecFrameInfo before)
            && before.DisposalMethod is not SKCodecAnimationDisposalMethod.RestorePrevious
            ? _previous
            : SKCodecOptions.Default.PriorFrame;
        Fin<Unit> read = Decoding.Read(codec, raw, _pixels, new SKCodecOptions(index, prior));
        _previous = read.IsSucc ? index : SKCodecOptions.Default.PriorFrame;
        return read;
    }

    public void Dispose() {
        surface.Dispose();
        _pixels.Dispose();
    }
}

internal sealed class Decoding {

    // --- [STATE]

    private static readonly SKPaint s_replace = new() { BlendMode = SKBlendMode.Src };
    private readonly Func<SKImageInfo, Option<SKSurface>> _offscreen;
    private readonly SKSvgSettings _settings;
    private readonly SKFontManager _fonts;

    internal Decoding(SKImageInfo target, Shaping shaping, Func<SKImageInfo, Option<SKSurface>> offscreen) {
        _offscreen = offscreen;
        _fonts = shaping.FontManager;
        _settings = new SKSvgSettings { ColorType = target.ColorType, AlphaType = target.AlphaType };
        _settings.TypefaceProviders = [new EmbeddedFaces(shaping), .. _settings.TypefaceProviders ?? []];
    }

    // --- [KEYS]

    internal static DecodedKey Requested(LayoutNode layout, View.Image image, ImageSource.Encoded encoded, float scale) {
        SKSize footprint = image.Rules.Footprint.IfNone(() => layout.Pictured(image).Size);
        SKSizeI pixels = encoded.Animated || image.Rules.Source.IsSome || image.Rules.Scale.IsSome
            ? encoded.Info.Size
            : encoded.CanonicalSize(Composition.Pixels(footprint, scale));
        return new(encoded, pixels);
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
        => Optional(open()).ToFin(Fault.Of(SkiaReason.Unreadable, source)).Bind(resource => Try.lift(() => decode(resource)).Run()
            .MapFail(error => resource.Using(_ => error)));

    internal Fin<Decoded> Decode(DecodedKey key)
        => Retained(key.Source).Bind(held => held.Animated
            ? Loaded(() => SKCodec.Create(held.Data), held.Data.Size, codec => Animated(held, codec)).MapFail(error => held.Using(_ => error))
            : held.Using(source => DecodeCpuOwned(source, key.Pixels, CancellationToken.None)));

    private static Fin<ImageSource.Encoded> Retained(ImageSource.Encoded source)
        => source.Retain().ToFin(Fault.Of(SkiaReason.Unreadable, source.Info));

    internal static async Task<Fin<Decoded>> DecodeCpuAsync(DecodedKey key, CancellationToken cancellation) {
        cancellation.ThrowIfCancellationRequested();
        using ImageSource.Encoded? held = key.Source.Retain().ValueUnsafe();
        return held is null
            ? Fault.Of(SkiaReason.Unreadable, key.Source.Info)
            : await Task.Run(() => DecodeCpuOwned(held, key.Pixels, cancellation), cancellation).ConfigureAwait(false);
    }

    private static Fin<Decoded> DecodeCpuOwned(ImageSource.Encoded held, SKSizeI pixels, CancellationToken cancellation) {
        cancellation.ThrowIfCancellationRequested();
        using SKCodec? codec = SKCodec.Create(held.Data);
        return Optional(codec).ToFin(Fault.Of(SkiaReason.Unreadable, held.Data.Size)).Bind(read =>
            StillCpu(read, PixelInfo(read.Info).WithSize(ImageSource.Encoded.Oriented(read.EncodedOrigin, pixels).Shown), cancellation));
    }

    private Fin<Decoded> Animated(ImageSource.Encoded held, SKCodec codec)
        => OpenReel(codec).Bind(reel => Try.lift(() => reel.Ends.Bind(ends => reel.Frame(0)
            .Map<Decoded>(first => new Decoded.Played(reel, codec, held, ends, first)))).Run().MapFail(error => reel.Using(_ => error)));

    private Fin<Reel> OpenReel(SKCodec codec) {
        SKImageInfo raw = PixelInfo(codec.Info);
        (SKSizeI shown, SKMatrix orientation) = ImageSource.Encoded.Oriented(codec.EncodedOrigin, raw.Size);
        return _offscreen(raw.WithSize(shown)).ToFin(Fault.Of(SkiaReason.Refused, shown)).Bind(surface =>
            Loaded(() => new Reel(codec, raw, surface), shown, reel => reel.Prepare(orientation).Map(_ => reel)));
    }

    private static SKImageInfo PixelInfo(SKImageInfo info)
        => info.AlphaType is SKAlphaType.Unpremul ? info.WithAlphaType(SKAlphaType.Premul) : info;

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

    private static Fin<Decoded> StillCpu(SKCodec codec, SKImageInfo raw, CancellationToken cancellation) {
        using SKBitmap pixels = new();
        return from allocated in Fault.Unless(pixels.TryAllocPixels(raw), SkiaReason.Refused, raw)
               from read in Read(codec, raw, pixels, SKCodecOptions.Default)
               from image in Oriented(codec.EncodedOrigin, pixels, cancellation)
               select (Decoded)new Decoded.Still(image);
    }

    private static Fin<SKImage> Oriented(SKEncodedOrigin origin, SKBitmap pixels, CancellationToken cancellation) {
        cancellation.ThrowIfCancellationRequested();
        pixels.SetImmutable();
        return origin is SKEncodedOrigin.TopLeft
            ? Optional(SKImage.FromBitmap(pixels)).ToFin(Fault.Of(SkiaReason.Refused, pixels.Info))
            : Rendered(origin, pixels);
    }

    private static Fin<SKImage> Rendered(SKEncodedOrigin origin, SKBitmap pixels) {
        (SKSizeI shown, SKMatrix orientation) = ImageSource.Encoded.Oriented(origin, pixels.Info.Size);
        using SKSurface? surface = SKSurface.Create(pixels.Info.WithSize(shown));
        return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, shown)).Bind(owned => {
            owned.Canvas.SetMatrix(in orientation);
            return Captured(owned, pixels);
        });
    }

    internal static Fin<SKImage> Captured(SKSurface surface, SKBitmap pixels) {
        surface.Canvas.DrawBitmap(pixels, 0f, 0f, SKSamplingOptions.Default, s_replace);
        return Optional(surface.Snapshot()).ToFin(Fault.Of(SkiaReason.Refused, surface.Canvas.DeviceClipBounds));
    }

    internal static Fin<Unit> Read(SKCodec codec, SKImageInfo raw, SKBitmap into, SKCodecOptions options)
        => codec.GetPixels(raw, into.GetPixels(), into.RowBytes, options) switch {
            SKCodecResult.Success or SKCodecResult.IncompleteInput => unit,
            var result => Fault.Of(SkiaReason.Unreadable, result),
        };

    private static Color Drawn(SKColor color) => Color.FromArgb(color.Alpha, color.Red, color.Green, color.Blue);

    private sealed class EmbeddedFaces(Shaping shaping) : ITypefaceProvider {
        public SKTypeface? FromFamilyName(string fontFamily, SKFontStyleWeight fontWeight, SKFontStyleWidth fontWidth, SKFontStyleSlant fontStyle)
            => toSeq(fontFamily.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
                .Choose(family => shaping.Matching(family.Trim('\'', '"'), fontWeight, fontWidth, fontStyle)).Head.ValueUnsafe();
    }
}
