using System.Drawing;
using System.Globalization;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using SkiaSharp;
using SkiaSharp.Resources;
using SkiaSharp.Skottie;
using SuperLinq;
using Svg;
using Svg.Model;
using Svg.Skia;
using Svg.Skia.TypefaceProviders;

namespace Rasm.Presentation.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct DecodedKey(ImageSource.Encoded Source, SKSizeI Pixels);

internal closed record ArtKey {
    internal sealed record Lottie(Icon.Art Source, bool Shaded) : ArtKey;

    internal sealed record Vector(Icon.Art Source, bool Shaded, Option<SKColor> Current, HashMap<string, SKColor> Classes, HashMap<string, SKColor> Keywords) : ArtKey;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal closed record LoadedMedia : IDisposable {

    // --- [FACTS]

    internal bool Animated
        => this switch {
            Svg { Document.HasAnimations: var animated } => animated,
            Lottie => true,
        };

    internal Option<SKPicture> Still
        => this switch {
            Svg { Document: var document } => Optional(document.Picture),
            Lottie => None,
        };

    internal long ApproximateBytes
        => this switch {
            Svg svg => svg.Still.Map(static picture => Math.Max(4096L, picture.ApproximateBytesUsed)).IfNone(4096L),
            Lottie => 65536L,
        };

    private SKRect Bounds
        => this switch {
            Svg svg => svg.Still.Map(static art => art.CullRect).IfNone(SKRect.Empty),
            Lottie { Motion: var motion } => SKRect.Create(motion.Size),
        };

    internal SKRect Fitted(SKRect box) => ImageFit.Contain.Fitted(box, Bounds.Size);

    // --- [PLAYBACK]

    internal Unit Seek(NodaTime.Duration now)
        => this switch {
            Svg { Document: { HasAnimations: true } document } => fun(() => document.SetAnimationTime(now.ToTimeSpan()))(),
            Svg => unit,
            Lottie lottie => fun(() => lottie.Motion.SeekFrame(lottie.FrameAt(now)))(),
        };

    internal Unit Draw(SKCanvas canvas, SKRect into, NodaTime.Duration now, Option<SKPaint> tint) {
        _ = Seek(now);
        using SKAutoCanvasRestore restore = new(canvas);
        SKRect bounds = Bounds;
        canvas.Concat(ImageFit.Mapping(bounds, into));
        return this switch {
            Svg => Still.Iter(art => canvas.DrawPicture(art, tint.ValueUnsafe())),
            Lottie { Motion: var motion } => Played(canvas, tint, motion, bounds),
        };
    }

    public void Dispose() {
        IDisposable owned = this switch {
            Svg { Document: var document } => document,
            Lottie { Motion: var motion } => motion,
        };
        owned.Dispose();
    }

    private static Unit Played(SKCanvas canvas, Option<SKPaint> tint, Animation motion, SKRect bounds) {
        tint.Iter(washed => canvas.SaveLayer(bounds, washed));
        motion.Render(canvas, bounds);
        return unit;
    }

    // --- [CASES]

    internal sealed record Svg(SKSvg Document) : LoadedMedia;

    internal sealed record Lottie(Animation Motion) : LoadedMedia {
        internal double FrameAt(NodaTime.Duration now) => Math.Floor(Decoded.Phase(now, Motion.Duration.ToDuration()) * Motion.Duration.TotalSeconds * Motion.Fps);
    }
}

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

    internal sealed class Played(Reel reel, Seq<NodaTime.Duration> ends, SKImage first) : Decoded {
        private readonly NodaTime.Duration[] _ends = [.. ends];
        private (int Index, SKImage Image) _shown = (0, first);

        internal override long ApproximateBytes => Math.Max(4096L, first.Info.BytesSize64 * 3L);

        internal override SKImage At(NodaTime.Duration now) {
            NodaTime.Duration period = _ends[^1];
            int index = Next(period * Phase(now, period), 0, _ends.Length - 1);
            _shown = index == _shown.Index ? _shown : reel.Frame(index).Map(next => (index, Replaced(next))).IfFail(_shown);
            return _shown.Image;
        }

        private int Next(NodaTime.Duration phase, int first, int last) {
            int middle = first + (last - first) / 2;
            return first >= last ? first : phase < _ends[middle] ? Next(phase, first, middle) : Next(phase, middle + 1, last);
        }

        public override void Dispose() {
            _shown.Image.Dispose();
            reel.Dispose();
            reel.Codec.Dispose();
            reel.Source.Dispose();
        }

        private SKImage Replaced(SKImage next) {
            _shown.Image.Dispose();
            return next;
        }
    }
}

internal sealed class Reel(ImageSource.Encoded source, SKCodec codec, SKImageInfo raw, SKSurface surface) : IDisposable {
    private static readonly SKPaint s_replace = new() { BlendMode = SKBlendMode.Src };
    internal ImageSource.Encoded Source { get; } = source;
    internal SKCodec Codec { get; } = codec;
    private readonly SKBitmap _pixels = new();
    private int _previous = SKCodecOptions.Default.PriorFrame;

    internal Fin<Unit> Prepare(SKMatrix orientation) {
        surface.Canvas.SetMatrix(in orientation);
        return Fault.Unless(_pixels.TryAllocPixels(raw), PresentationReason.Refused, raw);
    }

    internal Fin<Seq<NodaTime.Duration>> Ends
        => toSeq(Range(0, Codec.FrameCount)).TraverseM(index => Codec.EncodedFormat is SKEncodedImageFormat.Heif
                ? Read(index).Bind(_ => Duration(index))
                : Duration(index)).As()
            .Map(static durations => toSeq(durations.Offsets(NodaTime.Duration.Zero, static (end, frame) => end + frame,
                static (frame, start) => start + frame)).Strict());

    private Fin<NodaTime.Duration> Duration(int index)
        => Codec.GetFrameInfo(index, out SKCodecFrameInfo info) ? NodaTime.Duration.FromMilliseconds(info.Duration) : Fault.Of(PresentationReason.Unreadable, index);

    internal Fin<SKImage> Frame(int index)
        => Read(index).Bind(_ => {
            surface.Canvas.DrawBitmap(_pixels, 0f, 0f, SKSamplingOptions.Default, s_replace);
            return Optional(surface.Snapshot()).ToFin(Fault.Of(PresentationReason.Refused, surface.Canvas.DeviceClipBounds));
        });

    private Fin<Unit> Read(int index) {
        int prior = Codec.GetFrameInfo(index, out SKCodecFrameInfo next) && next.RequiredFrame >= 0 && _previous >= next.RequiredFrame
            && _previous < index && Codec.GetFrameInfo(_previous, out SKCodecFrameInfo before)
            && before.DisposalMethod is not SKCodecAnimationDisposalMethod.RestorePrevious
            ? _previous
            : SKCodecOptions.Default.PriorFrame;
        Fin<Unit> read = Decoding.Read(Codec, raw, _pixels, new SKCodecOptions(index, prior));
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

    internal Fin<LoadedMedia> Load(ArtKey key)
        => key switch {
            ArtKey.Lottie lottie => Motion(lottie),
            ArtKey.Vector vector => Vector(vector),
        };

    private static Fin<TResult> Loaded<T, TResult>(Func<T?> open, object source, Func<T, Fin<TResult>> decode) where T : class, IDisposable
        => Optional(open()).ToFin(Fault.Of(PresentationReason.Unreadable, source)).Bind(resource => Try.lift(() => decode(resource)).Run()
            .MapFail(error => resource.Using(_ => error)));

    internal Fin<Decoded> Decode(DecodedKey key)
        => key.Source.Animated
            ? key.Source.Retain().ToFin(Fault.Of(PresentationReason.Unreadable, key.Source.Info)).Bind(held =>
                Loaded(() => SKCodec.Create(held.Data), held.Data.Size, codec => Animated(held, codec))
                    .MapFail(error => held.Using(_ => error)))
            : key.Source.Retain().ToFin(Fault.Of(PresentationReason.Unreadable, key.Source.Info))
                .Bind(held => held.Using(owned => DecodeCpuOwned(owned, key.Pixels, CancellationToken.None)));

    internal static async Task<Fin<Decoded>> DecodeCpuAsync(DecodedKey key, CancellationToken cancellation) {
        cancellation.ThrowIfCancellationRequested();
        using ImageSource.Encoded? held = key.Source.Retain().ValueUnsafe();
        return held is null
            ? Fault.Of(PresentationReason.Unreadable, key.Source.Info)
            : await Task.Run(() => DecodeCpuOwned(held, key.Pixels, cancellation), cancellation).ConfigureAwait(false);
    }

    private static Fin<Decoded> DecodeCpuOwned(ImageSource.Encoded held, SKSizeI pixels, CancellationToken cancellation) {
        cancellation.ThrowIfCancellationRequested();
        using SKCodec? codec = SKCodec.Create(held.Data);
        return Optional(codec).ToFin(Fault.Of(PresentationReason.Unreadable, held.Data.Size)).Bind(read =>
            StillCpu(read, PixelInfo(read.Info).WithSize(ImageSource.Encoded.Oriented(read.EncodedOrigin, pixels).Shown), cancellation));
    }

    private Fin<Decoded> Animated(ImageSource.Encoded held, SKCodec codec)
        => OpenReel(held, codec).Bind(reel => Try.lift(() => reel.Ends.Bind(ends => reel.Frame(0)
            .Map<Decoded>(first => new Decoded.Played(reel, ends, first)))).Run().MapFail(error => reel.Using(_ => error)));

    private Fin<Reel> OpenReel(ImageSource.Encoded held, SKCodec codec) {
        SKImageInfo raw = PixelInfo(codec.Info);
        (SKSizeI shown, SKMatrix orientation) = ImageSource.Encoded.Oriented(codec.EncodedOrigin, raw.Size);
        return _offscreen(raw.WithSize(shown)).ToFin(Fault.Of(PresentationReason.Refused, shown)).Bind(surface =>
            Loaded(() => new Reel(held, codec, raw, surface), shown, reel => reel.Prepare(orientation).Map(_ => reel)));
    }

    private static SKImageInfo PixelInfo(SKImageInfo info)
        => info.AlphaType is SKAlphaType.Unpremul ? info.WithAlphaType(SKAlphaType.Premul) : info;

    private Fin<LoadedMedia> Motion(ArtKey.Lottie key) {
        using AnimationBuilder builder = Animation.CreateBuilder();
        using DataUriResourceProvider embedded = new(preDecode: true);
        return Optional(builder.SetFontManager(_fonts).SetResourceProvider(embedded).Build(key.Source.Shown(key.Shaded)))
            .ToFin(Fault.Of(PresentationReason.Unreadable, key.Source.Key))
            .Map<LoadedMedia>(static motion => new LoadedMedia.Lottie(motion));
    }

    private Fin<LoadedMedia> Vector(ArtKey.Vector key) {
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
            return Optional(loaded.Load(held, parameters)).ToFin(Fault.Of(PresentationReason.Unreadable, key.Source.Key))
                .Map<LoadedMedia>(_ => new LoadedMedia.Svg(loaded));
        }).MapFail(error => error.HasException<SvgProcessingLimitException>() ? Fault.Of(PresentationReason.Refused, key.Source.Key, inner: error) : error);
    }

    // --- [DECODING]

    private static Fin<Decoded> StillCpu(SKCodec codec, SKImageInfo raw, CancellationToken cancellation) {
        using SKBitmap pixels = new();
        return from allocated in Fault.Unless(pixels.TryAllocPixels(raw), PresentationReason.Refused, raw)
               from read in Read(codec, raw, pixels, SKCodecOptions.Default)
               from image in Oriented(codec.EncodedOrigin, pixels, cancellation)
               select (Decoded)new Decoded.Still(image);
    }

    private static Fin<SKImage> Oriented(SKEncodedOrigin origin, SKBitmap pixels, CancellationToken cancellation) {
        cancellation.ThrowIfCancellationRequested();
        pixels.SetImmutable();
        return origin is SKEncodedOrigin.TopLeft
            ? Optional(SKImage.FromBitmap(pixels)).ToFin(Fault.Of(PresentationReason.Refused, pixels.Info))
            : Rendered(origin, pixels);
    }

    private static Fin<SKImage> Rendered(SKEncodedOrigin origin, SKBitmap pixels) {
        (SKSizeI shown, SKMatrix orientation) = ImageSource.Encoded.Oriented(origin, pixels.Info.Size);
        using SKSurface? surface = SKSurface.Create(pixels.Info.WithSize(shown));
        return Optional(surface).ToFin(Fault.Of(PresentationReason.Refused, shown)).Bind(owned => {
            owned.Canvas.SetMatrix(in orientation);
            owned.Canvas.DrawBitmap(pixels, 0f, 0f, SKSamplingOptions.Default, s_replace);
            return Optional(owned.Snapshot()).ToFin(Fault.Of(PresentationReason.Refused, shown));
        });
    }

    internal static Fin<Unit> Read(SKCodec codec, SKImageInfo raw, SKBitmap into, SKCodecOptions options)
        => codec.GetPixels(raw, into.GetPixels(), into.RowBytes, options) switch {
            SKCodecResult.Success or SKCodecResult.IncompleteInput => unit,
            var result => Fault.Of(PresentationReason.Unreadable, result),
        };

    private static Color Drawn(SKColor color) => Color.FromArgb(color.Alpha, color.Red, color.Green, color.Blue);

    private sealed class EmbeddedFaces(Shaping shaping) : ITypefaceProvider {
        public SKTypeface? FromFamilyName(string fontFamily, SKFontStyleWeight fontWeight, SKFontStyleWidth fontWidth, SKFontStyleSlant fontStyle)
            => toSeq(fontFamily.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
                .Choose(family => shaping.Matching(family.Trim('\'', '"'), fontWeight, fontWidth, fontStyle)).Head.ValueUnsafe();
    }
}
