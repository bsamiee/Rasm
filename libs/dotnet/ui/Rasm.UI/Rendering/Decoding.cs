using System.Drawing;
using System.Globalization;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SkiaSharp.Resources;
using SkiaSharp.Skottie;
using SuperLinq;
using Svg;
using Svg.Model;
using Svg.Skia;
using Svg.Skia.TypefaceProviders;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record DecodedKey(ImageSource.Encoded Source, long Generation, SKSizeI Pixels);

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
            Lottie { Motion: var motion } => fun(() => motion.Seek(Decoded.Phase(now, motion.Duration.ToDuration())))(),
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

    internal sealed record Lottie(Animation Motion) : LoadedMedia;
}

internal abstract class Decoded : IDisposable {
    private Decoded() { }

    internal abstract bool Animated { get; }

    internal abstract long ApproximateBytes { get; }

    internal abstract SKImage At(NodaTime.Duration now);

    public abstract void Dispose();

    internal static double Phase(NodaTime.Duration now, NodaTime.Duration period)
        => period.TotalTicks switch {
            > 0d => now / period - Math.Floor(now / period),
            _ => 0d,
        };

    internal sealed class Still(SKImage image) : Decoded {
        internal override bool Animated => false;

        internal override long ApproximateBytes => Math.Max(1024L, image.Info.BytesSize64);

        internal override SKImage At(NodaTime.Duration now) => image;

        public override void Dispose() => image.Dispose();
    }

    internal sealed class Played(Reel reel, Seq<NodaTime.Duration> ends, SKImage first) : Decoded {
        private readonly NodaTime.Duration[] _ends = [.. ends];
        private (int Index, SKImage Image) _shown = (0, first);

        internal override bool Animated => true;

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

        public override void Dispose() => Seq<IDisposable>(_shown.Image, reel, reel.Codec, reel.Source).Iter(static held => held.Dispose());

        private SKImage Replaced(SKImage next) {
            _shown.Image.Dispose();
            return next;
        }
    }
}

internal sealed class Reel : IDisposable {
    private static readonly SKPaint s_replace = new() { BlendMode = SKBlendMode.Src };
    internal ImageSource.Encoded Source { get; }
    internal SKCodec Codec { get; }
    private readonly SKImageInfo _raw;
    private readonly SKSurface _surface;
    private readonly SKBitmap _canvas;
    private readonly SKCodecFrameInfo?[] _meta;
    private readonly Lazy<SKBitmap> _restored;
    private int _drawn = SKCodecOptions.Default.PriorFrame;

    internal Reel(ImageSource.Encoded source, SKCodec codec, SKImageInfo raw, SKSurface surface, SKMatrix orientation) {
        (Source, Codec, _raw, _surface) = (source, codec, raw, surface);
        _canvas = new SKBitmap(raw);
        _restored = new(() => new SKBitmap(raw));
        _meta = new SKCodecFrameInfo?[int.Max(1, codec.FrameCount)];
        surface.Canvas.SetMatrix(in orientation);
    }

    private SKCodecFrameInfo Meta(int index)
        => _meta[index] ??= Codec.GetFrameInfo(index, out SKCodecFrameInfo info)
            ? info
            : new SKCodecFrameInfo { RequiredFrame = SKCodecOptions.Default.PriorFrame, DisposalMethod = SKCodecAnimationDisposalMethod.Keep, Duration = 0 };

    internal Fin<Seq<NodaTime.Duration>> Ends
        => (Codec.EncodedFormat is SKEncodedImageFormat.Heif && _meta.Length > 1
                ? toSeq(Range(0, _meta.Length)).TraverseM(index => Pixels(index).Bind(_ => Codec.GetFrameInfo(index, out SKCodecFrameInfo settled)
                    ? Fin.Succ(NodaTime.Duration.FromMilliseconds((_meta[index] = settled).Value.Duration))
                    : Fault.Of(UIReason.Unreadable, index))).As()
                : toSeq(Range(0, _meta.Length)).Map(index => NodaTime.Duration.FromMilliseconds(Meta(index).Duration)))
            .Map(static shown => toSeq(shown.Offsets(NodaTime.Duration.Zero, static (end, frame) => end + frame, static (frame, start) => start + frame)).Strict());

    internal Fin<SKImage> Frame(int index)
        => Pixels(index).Map(pixels => {
            _surface.Canvas.DrawBitmap(pixels, 0f, 0f, SKSamplingOptions.Default, s_replace);
            return _surface.Snapshot();
        });

    private Fin<SKBitmap> Pixels(int index) {
        SKCodecFrameInfo target = Meta(index);
        Seq<int> chain = index == _drawn && target.DisposalMethod is not SKCodecAnimationDisposalMethod.RestorePrevious
            ? []
            : toSeq(SuperEnumerable.Generate(index, at => Meta(at).RequiredFrame)
                .TakeUntil(at => Meta(at).RequiredFrame is var required && (required < 0 || required >= at || _drawn == required))).Strict().Rev();
        Fin<int> drawn = chain.FoldM(_drawn, Read).As();
        _drawn = drawn.IfFail(SKCodecOptions.Default.PriorFrame);
        return drawn.Map(_ => target.DisposalMethod is SKCodecAnimationDisposalMethod.RestorePrevious ? _restored.Value : _canvas);
    }

    private Fin<int> Read(int drawn, int index) {
        SKCodecFrameInfo info = Meta(index);
        bool restores = info.DisposalMethod is SKCodecAnimationDisposalMethod.RestorePrevious;
        bool independent = info.RequiredFrame < 0 || info.RequiredFrame >= index;
        if (independent) {
            using SKCanvas clear = new(_canvas);
            clear.Clear(SKColors.Transparent);
        } else if (drawn >= 0 && Meta(drawn) is { DisposalMethod: SKCodecAnimationDisposalMethod.RestoreBackgroundColor, FrameRect: var rect } && !rect.IsEmpty) {
            using SKCanvas clear = new(_canvas);
            clear.ClipRect(rect);
            clear.Clear(SKColors.Transparent);
        }
        SKBitmap target = restores ? _restored.Value : _canvas;
        return from seeded in Fault.Unless(!restores || independent || _canvas.CopyTo(target), UIReason.Refused, _raw.Size)
               from read in Decoding.Read(Codec, _raw, target, new SKCodecOptions(index, independent ? SKCodecOptions.Default.PriorFrame : drawn))
               select restores ? drawn : index;
    }

    public void Dispose() => (Seq<IDisposable>(_surface, _canvas) + (_restored.IsValueCreated ? Seq<IDisposable>(_restored.Value) : [])).Iter(static held => held.Dispose());
}

internal sealed class Decoding {

    // --- [STATE]

    private static readonly SKPaint s_replace = new() { BlendMode = SKBlendMode.Src };
    private readonly Func<SKImageInfo, Option<SKSurface>> _offscreen;
    private readonly SKSvgSettings _settings;

    internal Decoding(SKImageInfo target, Shaping shaping, Func<SKImageInfo, Option<SKSurface>> offscreen) {
        _offscreen = offscreen;
        _settings = new SKSvgSettings {
            ColorType = target.ColorType,
            AlphaType = target.AlphaType,
            TypefaceProviders = [new EmbeddedFaces(shaping), .. new SKSvgSettings().TypefaceProviders ?? []],
        };
    }

    // --- [KEYS]

    internal static DecodedKey Requested(LayoutNode layout, View.Image image, ImageSource.Encoded encoded, float scale) {
        SKSize footprint = image.Rules.Footprint.IfNone(() => layout.Pictured(image).Size);
        return new(encoded, encoded.Generation, encoded.CanonicalSize(Composition.Pixels(footprint, scale)));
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

    private static Fin<TResult> Loaded<T, TResult>(Func<T?> open, object source, Func<T, Fin<TResult>> decode, Func<TResult, bool> retained) where T : class, IDisposable
        => Optional(open()).ToFin(Fault.Of(UIReason.Unreadable, source)).Bind(resource => Try.lift(() => decode(resource)).Run()
            .Map(value => Some(value).Filter(retained).IfNone(() => resource.Using(_ => value)))
            .MapFail(error => resource.Using(_ => error)));

    internal Fin<Decoded> Decode(DecodedKey key)
        => !key.Source.Animated
            ? DecodeCpu(key)
            : key.Source.Retain().ToFin(Fault.Of(UIReason.Unreadable, key.Source.Info)).Bind(held =>
                Loaded(() => SKCodec.Create(held.Data), held.Data.Size, codec => Animated(held, codec, key.Pixels), static decoded => decoded.Animated)
                    .BiMap(Succ: decoded => decoded.Animated ? decoded : held.Using(_ => decoded), Fail: error => held.Using(_ => error)));

    internal static Task<Fin<Decoded>> DecodeCpuAsync(DecodedKey key, Action? invalidate = null, CancellationToken cancellation = default)
        => key.Source.Retain().Match(
            Some: held => Task.Run(() => {
                using ImageSource.Encoded owned = held;
                Fin<Decoded> result = DecodeCpuOwned(owned, key.Pixels, cancellation);
                if (!cancellation.IsCancellationRequested) invalidate?.Invoke();
                return result;
            }, cancellation),
            None: () => Task.FromResult<Fin<Decoded>>(Fault.Of(UIReason.Unreadable, key.Source.Info)));

    internal static Fin<Decoded> DecodeCpu(DecodedKey key, CancellationToken cancellation = default)
        => key.Source.Retain().ToFin(Fault.Of(UIReason.Unreadable, key.Source.Info))
            .Bind(held => held.Using(owned => DecodeCpuOwned(owned, key.Pixels, cancellation)));

    private static Fin<Decoded> DecodeCpuOwned(ImageSource.Encoded held, SKSizeI pixels, CancellationToken cancellation) {
        if (cancellation.IsCancellationRequested) return Fault.Of(UIReason.Refused, held.Info);
        using SKCodec? codec = SKCodec.Create(held.Data);
        return Optional(codec).ToFin(Fault.Of(UIReason.Unreadable, held.Data.Size)).Bind(read => {
            SKImageInfo raw = RawInfo(read, pixels);
            return StillCpu(read, raw, cancellation);
        });
    }

    private Fin<Decoded> Animated(ImageSource.Encoded held, SKCodec codec, SKSizeI pixels) {
        SKImageInfo raw = RawInfo(codec, pixels);
        (SKSizeI shown, SKMatrix orientation) = ImageSource.Encoded.Oriented(codec.EncodedOrigin, raw.Size);
        return _offscreen(raw.WithSize(shown)).ToFin(Fault.Of(UIReason.Refused, shown)).Bind(surface => Loaded(
            () => new Reel(held, codec, raw, surface, orientation),
            shown,
            static reel => reel.Ends.Bind(ends => reel.Frame(0).Map(Decoded (first) => ends.Count switch {
                > 1 => new Decoded.Played(reel, ends, first),
                _ => new Decoded.Still(first),
            })),
            static decoded => decoded.Animated));
    }

    private static SKImageInfo RawInfo(SKCodec codec, SKSizeI pixels) {
        SKSizeI wanted = ImageSource.Encoded.Oriented(codec.EncodedOrigin, pixels).Shown;
        return codec.Info.WithSize(codec.GetScaledDimensions(float.Min(1f,
            float.Max((float)wanted.Width / codec.Info.Width, (float)wanted.Height / codec.Info.Height)))).WithAlphaType(SKAlphaType.Premul);
    }

    private static Fin<LoadedMedia> Motion(ArtKey.Lottie key) {
        using AnimationBuilder builder = Animation.CreateBuilder();
        using DataUriResourceProvider embedded = new(preDecode: true);
        return Optional(builder.SetFontManager(SKFontManager.Default).SetResourceProvider(embedded).Build(key.Source.Shown(key.Shaded)))
            .ToFin(Fault.Of(UIReason.Unreadable, key.Source.Key))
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
            return Optional(loaded.Load(held, parameters)).ToFin(Fault.Of(UIReason.Unreadable, key.Source.Key))
                .Map<LoadedMedia>(_ => new LoadedMedia.Svg(loaded));
        }, static _ => true)
            .MapFail(error => error.HasException<SvgProcessingLimitException>() ? Fault.Of(UIReason.Refused, key.Source.Key, inner: error) : error);
    }

    // --- [DECODING]

    private static Fin<Decoded> StillCpu(SKCodec codec, SKImageInfo raw, CancellationToken cancellation) {
        using SKBitmap pixels = new(raw);
        Fin<Unit> decoded = ReadIncremental(codec, raw, pixels, cancellation);
        return decoded.Bind(_ => {
            if (cancellation.IsCancellationRequested) return Fault.Of(UIReason.Refused, raw.Size);
            if (codec.EncodedOrigin is SKEncodedOrigin.TopLeft) {
                pixels.SetImmutable();
                return Optional(SKImage.FromBitmap(pixels)).ToFin(Fault.Of(UIReason.Refused, raw.Size)).Map<Decoded>(static image => new Decoded.Still(image));
            }
            (SKSizeI shown, SKMatrix orientation) = ImageSource.Encoded.Oriented(codec.EncodedOrigin, raw.Size);
            using SKSurface? surface = SKSurface.Create(raw.WithSize(shown));
            return Optional(surface).ToFin(Fault.Of(UIReason.Refused, shown)).Map<Decoded>(owned => {
                owned.Canvas.SetMatrix(in orientation);
                owned.Canvas.DrawBitmap(pixels, 0f, 0f, SKSamplingOptions.Default, s_replace);
                return new Decoded.Still(owned.Snapshot());
            });
        });
    }

    private static Fin<Unit> ReadIncremental(SKCodec codec, SKImageInfo raw, SKBitmap into, CancellationToken cancellation) {
        if (cancellation.IsCancellationRequested) return Fault.Of(UIReason.Refused, raw.Size);
        SKCodecResult started = codec.StartIncrementalDecode(raw, into.GetPixels(), into.RowBytes);
        if (started is SKCodecResult.Unimplemented) return Read(codec, raw, into, SKCodecOptions.Default);
        if (started is not SKCodecResult.Success) return Fault.Of(UIReason.Unreadable, started);
        if (cancellation.IsCancellationRequested) return Fault.Of(UIReason.Refused, raw.Size);
        return codec.IncrementalDecode(out _) switch {
            SKCodecResult.Success or SKCodecResult.IncompleteInput => unit,
            var result => Fault.Of(UIReason.Unreadable, result),
        };
    }

    internal static Fin<Unit> Read(SKCodec codec, SKImageInfo raw, SKBitmap into, SKCodecOptions options)
        => codec.GetPixels(raw, into.GetPixels(), into.RowBytes, options) switch {
            SKCodecResult.Success or SKCodecResult.IncompleteInput => unit,
            var result => Fault.Of(UIReason.Unreadable, result),
        };

    private static Color Drawn(SKColor color) => Color.FromArgb(color.Alpha, color.Red, color.Green, color.Blue);

    private sealed class EmbeddedFaces(Shaping shaping) : ITypefaceProvider {
        public SKTypeface? FromFamilyName(string fontFamily, SKFontStyleWeight fontWeight, SKFontStyleWidth fontWidth, SKFontStyleSlant fontStyle)
            => toSeq(fontFamily.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
                .Choose(family => shaping.Matching(family.Trim('\'', '"'), fontWeight, fontWidth, fontStyle)).Head.ValueUnsafe();
    }
}
