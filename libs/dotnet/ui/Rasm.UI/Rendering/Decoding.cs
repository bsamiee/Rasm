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

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
internal abstract partial record ArtKey {
    internal sealed record Lottie(GlyphSource Source, bool Shaded) : ArtKey;
    internal sealed record Vector(GlyphSource Source, bool Shaded, Option<SKColor> Current, HashMap<string, SKColor> Classes, HashMap<Token, SKColorF> Chrome) : ArtKey;
}

// --- [SERVICES] ------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
internal abstract partial record LoadedMedia : IDisposable {
    internal bool Animated => Switch(picture: static _ => false, smil: static smil => smil.Document.HasAnimations, lottie: static _ => true);

    internal Option<SKPicture> Still => Switch(picture: static picture => Some(picture.Art), smil: static smil => Optional(smil.Document.Picture), lottie: static _ => Option<SKPicture>.None);

    private SKRect Bounds => Switch(picture: static picture => picture.Art.CullRect, smil: static smil => smil.Still.Map(static art => art.CullRect).IfNone(SKRect.Empty), lottie: static lottie => SKRect.Create(lottie.Motion.Size));

    internal SKRect Fitted(SKRect box) => ImageFit.Contain.Fitted(box, Bounds.Size);

    internal void Seek(NodaTime.Duration now)
        => Switch(now,
            picture: static (_, _) => { },
            smil: static (now, smil) => smil.Document.SetAnimationTime(now.ToTimeSpan()),
            lottie: static (now, lottie) => lottie.Motion.Seek(Decoded.Phase(now, lottie.Motion.Duration.ToDuration())));

    internal void Draw(SKCanvas canvas, SKRect into, Option<SKPaint> tint) {
        using SKAutoCanvasRestore restore = new(canvas);
        SKRect bounds = Bounds;
        canvas.Concat(ImageFit.Mapping(bounds, into));
        Switch((Canvas: canvas, Tint: tint, Bounds: bounds),
            picture: static (held, picture) => Painted(held.Canvas, held.Tint, picture.Art),
            smil: static (held, smil) => smil.Still.Iter(art => Painted(held.Canvas, held.Tint, art)),
            lottie: static (held, lottie) => {
                held.Tint.Iter(washed => held.Canvas.SaveLayer(held.Bounds, washed));
                lottie.Motion.Render(held.Canvas, held.Bounds);
            });

        static void Painted(SKCanvas canvas, Option<SKPaint> tint, SKPicture art) => tint.Match(Some: washed => canvas.DrawRect(art.CullRect, washed), None: () => canvas.DrawPicture(art));
    }

    public void Dispose() => Switch(picture: static picture => picture.Art.Dispose(), smil: static smil => smil.Document.Dispose(), lottie: static lottie => lottie.Motion.Dispose());

    internal sealed record Picture(SKPicture Art) : LoadedMedia;

    internal sealed record Smil(SKSvg Document) : LoadedMedia {
        internal static Fin<LoadedMedia> Of(SvgDocument source, SKSvgSettings template, ISvgSystemColorProvider colors, string resource)
            => Decoding.Loaded(static () => new SKSvg(), resource, loaded => {
                template.CopyTo(loaded.Settings);
                loaded.Settings.SystemColorProvider = colors;
                return Optional(loaded.FromSvgDocument(source)).ToFin(Fault.Of(UIReason.Unreadable, resource)).Map<LoadedMedia>(_ => new Smil(loaded));
            }, static _ => true);
    }

    internal sealed record Lottie(Animation Motion) : LoadedMedia;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
internal abstract partial class Decoded : IDisposable {
    internal bool Animated => Switch(still: static _ => false, played: static _ => true);

    internal SKImage At(NodaTime.Duration now) => Switch(now, still: static (_, still) => still.Image, played: static (now, played) => played.Shown(now));

    internal static double Phase(NodaTime.Duration now, NodaTime.Duration period) => period > NodaTime.Duration.Zero ? now / period - Math.Floor(now / period) : 0d;

    public void Dispose() => Switch(still: static still => still.Image.Dispose(), played: static played => played.Closed());

    internal sealed class Still(SKImage image) : Decoded {
        internal SKImage Image => image;
    }

    internal sealed class Played(Reel reel, Seq<NodaTime.Duration> ends, SKImage first) : Decoded {
        private (int Index, SKImage Image) _shown = (0, first);

        internal SKImage Shown(NodaTime.Duration now) {
            NodaTime.Duration phase = ends[^1] * Phase(now, ends[^1]);
            int index = toSeq(Range(0, ends.Count)).Find(at => ends[at] > phase).IfNone(ends.Count - 1);
            _shown = index == _shown.Index ? _shown : (index, reel.Frame(index).Map(next => {
                _shown.Image.Dispose();
                return next;
            }).IfFail(_shown.Image));
            return _shown.Image;
        }

        internal void Closed() => Seq<IDisposable>(_shown.Image, reel, reel.Codec).Iter(static held => held.Dispose());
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
        SKSvgSettings settings = new() { ColorType = target.ColorType, AlphaType = target.AlphaType };
        settings.TypefaceProviders = [new EmbeddedFaces(shaping), .. settings.TypefaceProviders ?? []];
        (_offscreen, _model) = (offscreen, new SkiaModel(settings));
        _loader = new SkiaSvgAssetLoader(_model);
    }

    // --- [KEYS]

    internal static (ImageSource.Encoded Source, SKSizeI Pixels) Requested(LayoutNode layout, View.Image image, ImageSource.Encoded encoded, float scale)
        => (encoded, Capture.Pixels(image.Fit.Fitted(layout.ContentBox, encoded.Info.Size).Size, scale));

    // --- [LOADS]

    internal Fin<LoadedMedia> Load(ArtKey key) => key.Switch(this, lottie: static (_, lottie) => Motion(lottie), vector: static (decoding, vector) => decoding.Vector(vector));

    internal static Fin<TResult> Loaded<T, TResult>(Func<T?> open, object source, Func<T, Fin<TResult>> decode, Func<TResult, bool> retained) where T : class, IDisposable
        => Optional(open()).ToFin(Fault.Of(UIReason.Unreadable, source)).Bind(resource => {
            Fin<TResult> result = Try.lift(() => decode(resource)).Run();
            Some(resource).Filter(_ => !result.Exists(retained)).Iter(static held => held.Dispose());
            return result;
        });

    internal Fin<Decoded> Decode((ImageSource.Encoded Source, SKSizeI Pixels) key)
        => Loaded(() => SKCodec.Create(key.Source.Data), key.Source.Data.Size, codec => Decode(codec, key.Pixels), static held => held.Animated);

    private Fin<Decoded> Decode(SKCodec codec, SKSizeI pixels) {
        SKSizeI wanted = ImageSource.Encoded.Oriented(codec.EncodedOrigin, pixels).Shown;
        SKImageInfo raw = codec.Info.WithSize(codec.GetScaledDimensions(float.Min(1f, float.Max((float)wanted.Width / codec.Info.Width, (float)wanted.Height / codec.Info.Height)))).WithAlphaType(SKAlphaType.Premul);
        (SKSizeI shown, SKMatrix orientation) = ImageSource.Encoded.Oriented(codec.EncodedOrigin, raw.Size);
        return codec.FrameCount <= 1 && codec.EncodedOrigin is SKEncodedOrigin.TopLeft
            ? Still(codec, raw)
            : _offscreen(raw.WithSize(shown)).ToFin(Fault.Of(UIReason.Refused, shown)).Bind(surface => Played(new Reel(codec, raw, surface, orientation)));
    }

    private static Fin<LoadedMedia> Motion(ArtKey.Lottie key) {
        using AnimationBuilder builder = Animation.CreateBuilder();
        using DataUriResourceProvider embedded = new(preDecode: true);
        return Optional(builder.SetFontManager(SKFontManager.Default).SetResourceProvider(embedded).Build(key.Source.Shown(key.Shaded)))
            .ToFin(Fault.Of(UIReason.Unreadable, key.Source.Key))
            .Map<LoadedMedia>(static motion => new LoadedMedia.Lottie(motion));
    }

    private static readonly Seq<(string Keyword, Token Token)> s_systemColors = [
        ("Canvas", Token.Canvas), ("Window", Token.Canvas), ("CanvasText", Token.CanvasText), ("WindowText", Token.CanvasText), ("GrayText", Token.GrayText),
        ("AccentColor", Token.AccentColor), ("LinkText", Token.LinkText), ("AccentColorText", Token.AccentColorText),
        ("Highlight", Token.Highlight), ("SelectedItem", Token.Highlight), ("HighlightText", Token.HighlightText), ("SelectedItemText", Token.HighlightText),
        ("ButtonFace", Token.ButtonFace), ("ButtonText", Token.ButtonText), ("ButtonBorder", Token.ButtonBorder), ("Field", Token.Field), ("FieldText", Token.FieldText)];

    private Fin<LoadedMedia> Vector(ArtKey.Vector key) {
        using Stream held = key.Source.Shown(key.Shaded).AsStream();
        SvgDictionarySystemColorProvider colors = new(s_systemColors.Choose(pair => key.Chrome.Find(pair.Token).Map(color => (pair.Keyword, Drawn((SKColor)color)))).ToDictionary(StringComparer.OrdinalIgnoreCase));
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

    private static Fin<Decoded> Played(Reel reel) {
        Fin<Decoded> decoded = from ends in reel.Ends
                               from first in reel.Frame(0)
                               select ends.Count > 1 ? (Decoded)new Decoded.Played(reel, ends, first) : new Decoded.Still(first);
        Some(reel).Filter(_ => !decoded.Exists(static held => held.Animated)).Iter(static unused => unused.Dispose());
        return decoded;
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
