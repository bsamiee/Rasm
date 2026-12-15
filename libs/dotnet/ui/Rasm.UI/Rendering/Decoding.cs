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
using Svg.Model.Services;
using Svg.Skia;
using Svg.Skia.TypefaceProviders;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record ArtKey {
    internal sealed record Lottie(Icon.Art Source, bool Shaded) : ArtKey;

    internal sealed record Vector(Icon.Art Source, bool Shaded, Option<SKColor> Current, HashMap<string, SKColor> Classes, HashMap<string, SKColor> Keywords) : ArtKey;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal closed record LoadedMedia : IDisposable {

    // --- [FACTS]

    internal bool Animated
        => this switch {
            Picture => false,
            Smil { Document.HasAnimations: var animated } => animated,
            Lottie => true,
        };

    internal Option<SKPicture> Still
        => this switch {
            Picture { Art: var art } => Some(art),
            Smil { Document: var document } => Optional(document.Picture),
            Lottie => None,
        };

    private SKRect Bounds
        => this switch {
            Picture { Art: var art } => art.CullRect,
            Smil smil => smil.Still.Map(static art => art.CullRect).IfNone(SKRect.Empty),
            Lottie { Motion: var motion } => SKRect.Create(motion.Size),
        };

    internal SKRect Fitted(SKRect box) => ImageFit.Contain.Fitted(box, Bounds.Size);

    // --- [PLAYBACK]

    internal Unit Seek(NodaTime.Duration now)
        => this switch {
            Picture => unit,
            Smil { Document: var document } => fun(() => document.SetAnimationTime(now.ToTimeSpan()))(),
            Lottie { Motion: var motion } => fun(() => motion.Seek(Decoded.Phase(now, motion.Duration.ToDuration())))(),
        };

    internal Unit Draw(SKCanvas canvas, SKRect into, Option<SKPaint> tint) {
        using SKAutoCanvasRestore restore = new(canvas);
        SKRect bounds = Bounds;
        canvas.Concat(ImageFit.Mapping(bounds, into));
        return this switch {
            Picture or Smil => Still.Iter(art => Painted(canvas, tint, art)),
            Lottie { Motion: var motion } => Played(canvas, tint, motion, bounds),
        };
    }

    public void Dispose() {
        IDisposable owned = this switch {
            Picture { Art: var art } => art,
            Smil { Document: var document } => document,
            Lottie { Motion: var motion } => motion,
        };
        owned.Dispose();
    }

    private static Unit Painted(SKCanvas canvas, Option<SKPaint> tint, SKPicture art)
        => tint.Match(
            Some: washed => fun(() => canvas.DrawRect(art.CullRect, washed))(),
            None: () => fun(() => canvas.DrawPicture(art))());

    private static Unit Played(SKCanvas canvas, Option<SKPaint> tint, Animation motion, SKRect bounds) {
        tint.Iter(washed => canvas.SaveLayer(bounds, washed));
        motion.Render(canvas, bounds);
        return unit;
    }

    // --- [CASES]

    internal sealed record Picture(SKPicture Art) : LoadedMedia;

    internal sealed record Smil(SKSvg Document) : LoadedMedia {
        internal static Fin<LoadedMedia> Of(SvgDocument source, SKSvgSettings template, ISvgSystemColorProvider colors, string resource)
            => Decoding.Loaded(static () => new SKSvg(), resource, loaded => Settled(loaded, source, template, colors, resource), static _ => true);

        private static Fin<LoadedMedia> Settled(SKSvg loaded, SvgDocument source, SKSvgSettings template, ISvgSystemColorProvider colors, string resource) {
            template.CopyTo(loaded.Settings);
            loaded.Settings.SystemColorProvider = colors;
            return Optional(loaded.FromSvgDocument(source)).ToFin(Fault.Of(UIReason.Unreadable, resource)).Map<LoadedMedia>(_ => new Smil(loaded));
        }
    }

    internal sealed record Lottie(Animation Motion) : LoadedMedia;
}

internal abstract class Decoded : IDisposable {
    private Decoded() { }

    internal abstract bool Animated { get; }

    internal abstract SKImage At(NodaTime.Duration now);

    public abstract void Dispose();

    internal static double Phase(NodaTime.Duration now, NodaTime.Duration period)
        => period.TotalTicks switch {
            > 0d => now / period - Math.Floor(now / period),
            _ => 0d,
        };

    internal sealed class Still(SKImage image) : Decoded {
        internal override bool Animated => false;

        internal override SKImage At(NodaTime.Duration now) => image;

        public override void Dispose() => image.Dispose();
    }

    internal sealed class Played(Reel reel, Seq<NodaTime.Duration> ends, SKImage first) : Decoded {
        private (int Index, SKImage Image) _shown = (0, first);

        internal override bool Animated => true;

        internal override SKImage At(NodaTime.Duration now) {
            NodaTime.Duration phase = ends[^1] * Phase(now, ends[^1]);
            int index = toSeq(Range(0, ends.Count)).Find(at => ends[at] > phase).IfNone(ends.Count - 1);
            _shown = index == _shown.Index ? _shown : (index, reel.Frame(index).Map(Replaced).IfFail(_shown.Image));
            return _shown.Image;
        }

        public override void Dispose() => Seq<IDisposable>(_shown.Image, reel, reel.Codec).Iter(static held => held.Dispose());

        private SKImage Replaced(SKImage next) {
            _shown.Image.Dispose();
            return next;
        }
    }
}

internal sealed class Reel : IDisposable {
    private static readonly SKPaint s_replace = new() { BlendMode = SKBlendMode.Src };
    internal SKCodec Codec { get; }
    private readonly SKImageInfo _raw;
    private readonly SKSurface _surface;
    private readonly SKBitmap _canvas;
    private readonly Seq<(int Required, bool Restores, NodaTime.Duration Shown)> _frames;
    private readonly Lazy<SKBitmap> _restored;
    private int _drawn = SKCodecOptions.Default.PriorFrame;

    internal Reel(SKCodec codec, SKImageInfo raw, SKSurface surface, SKMatrix orientation) {
        (Codec, _raw, _surface) = (codec, raw, surface);
        _canvas = new SKBitmap(raw);
        _restored = new(() => new SKBitmap(raw));
        _frames = toSeq(Range(0, int.Max(1, codec.FrameCount))).Map(index => codec.GetFrameInfo(index, out SKCodecFrameInfo timing)
            ? (timing.RequiredFrame, timing.DisposalMethod is SKCodecAnimationDisposalMethod.RestorePrevious, NodaTime.Duration.FromMilliseconds(timing.Duration))
            : (SKCodecOptions.Default.PriorFrame, false, NodaTime.Duration.Zero)).Strict();
        surface.Canvas.SetMatrix(in orientation);
    }

    internal Fin<Seq<NodaTime.Duration>> Ends
        => (Codec.EncodedFormat is SKEncodedImageFormat.Heif && _frames.Count > 1
                ? toSeq(Range(0, _frames.Count)).TraverseM(index => Pixels(index).Bind(_ => Codec.GetFrameInfo(index, out SKCodecFrameInfo settled)
                    ? Fin.Succ(NodaTime.Duration.FromMilliseconds(settled.Duration))
                    : Fault.Of(UIReason.Unreadable, index))).As()
                : _frames.Map(static frame => frame.Shown))
            .Map(static shown => toSeq(shown.Offsets(NodaTime.Duration.Zero, static (end, frame) => end + frame, static (frame, start) => start + frame)).Strict());

    internal Fin<SKImage> Frame(int index) => Pixels(index).Map(pixels => {
        _surface.Canvas.DrawBitmap(pixels, 0f, 0f, SKSamplingOptions.Default, s_replace);
        return _surface.Snapshot();
    });

    private Fin<SKBitmap> Pixels(int index) {
        Seq<int> chain = toSeq(SuperEnumerable.Generate(index, at => _frames[at].Required).TakeUntil(at => _frames[at].Required < 0 || (_drawn >= _frames[at].Required && _drawn < at))).Strict().Rev();
        Fin<int> drawn = chain.FoldM(_drawn, Read).As();
        _drawn = drawn.IfFail(SKCodecOptions.Default.PriorFrame);
        return drawn.Map(_ => _frames[index].Restores ? _restored.Value : _canvas);
    }

    private Fin<int> Read(int drawn, int index) {
        (int required, bool restores, NodaTime.Duration _) = _frames[index];
        SKBitmap target = restores ? _restored.Value : _canvas;
        return from seeded in Fault.Unless(!restores || required < 0 || _canvas.CopyTo(target), UIReason.Refused, _raw.Size)
               from read in Decoding.Read(Codec, _raw, target, new SKCodecOptions(index, required < 0 ? SKCodecOptions.Default.PriorFrame : drawn))
               select restores ? drawn : index;
    }

    public void Dispose() => (Seq<IDisposable>(_surface, _canvas) + Some(_restored).Filter(static held => held.IsValueCreated).Map(static held => (IDisposable)held.Value).ToSeq()).Iter(static held => held.Dispose());
}

internal sealed class Decoding {

    // --- [STATE]

    private readonly Func<SKImageInfo, Option<SKSurface>> _offscreen;
    private readonly SkiaModel _model;
    private readonly SkiaSvgAssetLoader _loader;

    internal Decoding(SKImageInfo target, Shaping shaping, Func<SKImageInfo, Option<SKSurface>> offscreen) {
        _offscreen = offscreen;
        _model = new SkiaModel(new SKSvgSettings {
            ColorType = target.ColorType, AlphaType = target.AlphaType, TypefaceProviders = [new EmbeddedFaces(shaping), .. new SKSvgSettings().TypefaceProviders ?? []],
        });
        _loader = new SkiaSvgAssetLoader(_model);
    }

    // --- [KEYS]

    internal static (ImageSource.Encoded Source, SKSizeI Pixels) Requested(LayoutNode layout, View.Image image, ImageSource.Encoded encoded, float scale)
        => (encoded, Capture.Pixels(image.Rules.Fit.Fitted(layout.ContentBox, new SKSize(encoded.Info.Width / (float)image.Rules.Density, encoded.Info.Height / (float)image.Rules.Density)).Size, scale));

    internal static Seq<(string Keyword, ColorValue Token)> Keywords { get; } = [
        ("Canvas", new ColorValue.Ground()), ("Window", new ColorValue.Ground()),
        ("CanvasText", new ColorValue.Ink(Ink.Strong)), ("WindowText", new ColorValue.Ink(Ink.Strong)), ("ButtonText", new ColorValue.Ink(Ink.Strong)), ("FieldText", new ColorValue.Ink(Ink.Strong)),
        ("GrayText", new ColorValue.Ink(Ink.Faint)),
        ("ButtonBorder", new ColorValue.Ink(Ink.Mark)),
        ("ButtonFace", new ColorValue.Fill()), ("Field", new ColorValue.Fill()),
        ("AccentColor", new ColorValue.Hue(PaletteHue.Accent)), ("LinkText", new ColorValue.Hue(PaletteHue.Accent)), ("Highlight", new ColorValue.Hue(PaletteHue.Accent)),
        ("SelectedItem", new ColorValue.Hue(PaletteHue.Accent)),
        ("AccentColorText", Contrasted), ("HighlightText", Contrasted), ("SelectedItemText", Contrasted),
    ];

    private static ColorValue Contrasted => new ColorValue.Contrasting(new ColorValue.Hue(PaletteHue.Accent), [new ColorValue.Ground(), new ColorValue.Ink(Ink.Strong)]);

    // --- [LOADS]

    internal Fin<LoadedMedia> Load(ArtKey key)
        => key switch {
            ArtKey.Lottie lottie => Motion(lottie),
            ArtKey.Vector vector => Vector(vector),
        };

    internal static Fin<TResult> Loaded<T, TResult>(Func<T?> open, object source, Func<T, Fin<TResult>> decode, Func<TResult, bool> retained) where T : class, IDisposable
        => Optional(open()).ToFin(Fault.Of(UIReason.Unreadable, source)).Bind(resource => Try.lift(() => decode(resource)).Run()
            .Map(value => Some(value).Filter(retained).IfNone(() => resource.Using(_ => value)))
            .MapFail(error => resource.Using(_ => error)));

    internal Fin<Decoded> Decode((ImageSource.Encoded Source, SKSizeI Pixels) key)
        => Loaded(() => SKCodec.Create(key.Source.Data), key.Source.Data.Size, codec => Decode(codec, key.Pixels), static held => held.Animated);

    private Fin<Decoded> Decode(SKCodec codec, SKSizeI pixels) {
        SKSizeI wanted = ImageSource.Encoded.Oriented(codec.EncodedOrigin, pixels).Shown;
        SKImageInfo raw = codec.Info.WithSize(codec.GetScaledDimensions(float.Min(1f, float.Max((float)wanted.Width / codec.Info.Width, (float)wanted.Height / codec.Info.Height)))).WithAlphaType(SKAlphaType.Premul);
        (SKSizeI shown, SKMatrix orientation) = ImageSource.Encoded.Oriented(codec.EncodedOrigin, raw.Size);
        return (codec.FrameCount, codec.EncodedOrigin) switch {
            ( <= 1, SKEncodedOrigin.TopLeft) => Still(codec, raw),
            _ => _offscreen(raw.WithSize(shown)).ToFin(Fault.Of(UIReason.Refused, shown)).Bind(surface => Loaded(() => new Reel(codec, raw, surface, orientation), shown,
                static reel => reel.Ends.Bind(ends => reel.Frame(0).Map(Decoded (first) => ends.Count switch {
                    > 1 => new Decoded.Played(reel, ends, first),
                    _ => new Decoded.Still(first),
                })),
                static held => held.Animated)),
        };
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
        SvgDictionarySystemColorProvider colors = new(key.Keywords.AsIterable().ToDictionary(static pair => pair.Key, static pair => Drawn(pair.Value), StringComparer.OrdinalIgnoreCase));
        using IDisposable scope = SvgSystemColorResolver.PushProvider(colors);
        SvgParameters parameters = new(
            Entities: null,
            Css: key.Classes.IsEmpty ? null : string.Concat(key.Classes.AsIterable().Select(static pair => string.Create(CultureInfo.InvariantCulture, $".{pair.Key}{{fill:#{pair.Value.Red:x2}{pair.Value.Green:x2}{pair.Value.Blue:x2};fill-opacity:{pair.Value.Alpha / 255f}}}"))),
            CurrentColor: key.Current.Map(Drawn).ToNullable());
        return Try.lift(() => Optional(SvgService.Open(held, parameters)).ToFin(Fault.Of(UIReason.Unreadable, key.Source.Key)).Bind(document =>
                document.Descendants().OfType<SvgAnimationElement>().Any()
                    ? LoadedMedia.Smil.Of(document, _model.Settings, colors, key.Source.Key)
                    : Optional(SKSvg.ToPicture(document, _model, _loader)).ToFin(Fault.Of(UIReason.Unreadable, key.Source.Key)).Map<LoadedMedia>(static art => new LoadedMedia.Picture(art))))
            .Run()
            .MapFail(error => error.HasException<SvgProcessingLimitException>() ? Fault.Of(UIReason.Refused, key.Source.Key, inner: error) : error);
    }

    // --- [DECODING]

    private static Fin<Decoded> Still(SKCodec codec, SKImageInfo raw) {
        using SKBitmap pixels = new(raw);
        return Read(codec, raw, pixels, SKCodecOptions.Default).Map(Decoded (_) => {
            pixels.SetImmutable();
            return new Decoded.Still(SKImage.FromBitmap(pixels));
        });
    }

    internal static Fin<Unit> Read(SKCodec codec, SKImageInfo raw, SKBitmap into, SKCodecOptions options)
        => codec.GetPixels(raw, into.GetPixels(), options) switch {
            SKCodecResult.Success or SKCodecResult.IncompleteInput => unit,
            var result => Fault.Of(UIReason.Unreadable, result),
        };

    private static Color Drawn(SKColor color) => Color.FromArgb(color.Alpha, color.Red, color.Green, color.Blue);

    private sealed class EmbeddedFaces(Shaping shaping) : ITypefaceProvider {
        public SKTypeface? FromFamilyName(string fontFamily, SKFontStyleWeight fontWeight, SKFontStyleWidth fontWidth, SKFontStyleSlant fontStyle)
            => toSeq(fontFamily.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)).Choose(family => shaping.Matching(family.Trim('\'', '"'), fontWeight, fontWidth, fontStyle)).Head.ValueUnsafe();
    }
}
