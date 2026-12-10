using System.Drawing;
using System.Globalization;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SkiaSharp.Resources;
using SkiaSharp.Skottie;
using Svg;
using Svg.Model;
using Svg.Model.Services;
using Svg.Skia;
using Svg.Skia.TypefaceProviders;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ArtKey(GlyphSource Source, bool Shaded, Option<SKColor> Current, HashMap<string, SKColor> Classes, HashMap<Token, SKColorF> Chrome);

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class LoadedMedia : IDisposable {
    private LoadedMedia() { }

    private protected virtual SKRect Bounds => Still.Map(static picture => picture.CullRect).IfNone(SKRect.Empty);

    internal virtual bool Animated => false;

    internal virtual Option<SKPicture> Still => None;

    internal virtual void Seek(Duration now) { }

    internal SKRect Fitted(SKRect box) => ImageFit.Contain.Fitted(box, Bounds.Size);

    internal virtual void Draw(SKCanvas canvas, SKRect into, Option<SKPaint> tint) =>
        Still.Iter(picture => {
            using SKAutoCanvasRestore restore = new(canvas);
            canvas.Concat(ImageFit.Mapping(picture.CullRect, into));
            if (tint.Case is SKPaint washed) canvas.DrawRect(picture.CullRect, washed);
            else canvas.DrawPicture(picture);
        });

    public abstract void Dispose();

    internal sealed class Picture(SKPicture art) : LoadedMedia {
        internal override Option<SKPicture> Still => art;

        public override void Dispose() => art.Dispose();
    }

    internal sealed class Smil : LoadedMedia {
        private readonly SKSvg _document;

        private Smil(SKSvg document) => _document = document;

        internal static Fin<LoadedMedia> Of(SvgDocument source, Action<SKSvgSettings> configure, string resource) {
            SKSvg loaded = new();
            configure(loaded.Settings);
            if (loaded.FromSvgDocument(source) is not null) return new Smil(loaded);
            loaded.Dispose();
            return Fault.Of(UIReason.Unreadable, resource);
        }

        internal override bool Animated => _document.HasAnimations;

        internal override Option<SKPicture> Still => Optional(_document.Picture);

        internal override void Seek(Duration now) => _document.SetAnimationTime(now.ToTimeSpan());

        public override void Dispose() => _document.Dispose();
    }

    internal sealed class Lottie(Animation motion) : LoadedMedia {
        private protected override SKRect Bounds => SKRect.Create(motion.Size);

        internal override bool Animated => true;

        internal override void Seek(Duration now) => motion.Seek(Duration.FromTimeSpan(motion.Duration) switch { var length when length > Duration.Zero => now / length % 1d, _ => 0d });

        internal override void Draw(SKCanvas canvas, SKRect into, Option<SKPaint> tint) {
            using SKAutoCanvasRestore restore = new(canvas);
            canvas.Concat(ImageFit.Mapping(Bounds, into));
            if (tint.Case is SKPaint washed) canvas.SaveLayer(Bounds, washed);
            motion.Render(canvas, Bounds);
        }

        public override void Dispose() => motion.Dispose();
    }
}

internal sealed class Decoded(Seq<(SKImage Image, Duration Shown)> frames) : IDisposable {
    private readonly Duration _period = frames.Fold(Duration.Zero, static (total, frame) => total + frame.Shown);

    internal bool Animated => frames.Count > 1;

    internal SKImage At(Duration now) {
        Duration phase = _period > Duration.Zero ? _period * (now / _period % 1d) : Duration.Zero;
        return frames.Fold((frames[0].Image, Start: Duration.Zero), (held, frame) => (held.Start <= phase ? frame.Image : held.Image, held.Start + frame.Shown)).Image;
    }

    public void Dispose() => frames.Iter(static frame => frame.Image.Dispose());
}

internal sealed class Decoding {

    // --- [STATE]

    private readonly SKImageInfo _target;
    private readonly Shaping _shaping;
    private readonly Func<SKImageInfo, Option<SKSurface>> _offscreen;
    private readonly SkiaModel _model;
    private readonly SkiaSvgAssetLoader _loader;

    internal Decoding(SKImageInfo target, Shaping shaping, Func<SKImageInfo, Option<SKSurface>> offscreen) {
        (_target, _shaping, _offscreen) = (target, shaping, offscreen);
        _model = new SkiaModel(Configured(new SKSvgSettings()));
        _loader = new SkiaSvgAssetLoader(_model);
    }

    // --- [KEYS]

    internal static (ImageSource.Encoded Source, SKSizeI Pixels) Requested(LayoutNode layout, View.Image image, ImageSource.Encoded encoded, float scale) =>
        (encoded, Capture.Pixels(image.Fit.Fitted(layout.ContentBox, new SKSize(encoded.Info.Width, encoded.Info.Height)).Size, scale));

    // --- [LOADS]

    internal Fin<LoadedMedia> Load(ArtKey key) => key.Source.Animated ? Motion(key) : Vector(key);

    internal Fin<Decoded> Decode((ImageSource.Encoded Source, SKSizeI Pixels) key) {
        using SKCodec? codec = SKCodec.Create(key.Source.Data);
        return Optional(codec).ToFin(Fault.Of(UIReason.Unreadable, key.Source.Data.Size)).Bind(read => {
            SKSizeI wanted = ImageSource.Encoded.Oriented(read.EncodedOrigin, key.Pixels).Shown;
            SKImageInfo raw = read.Info.WithSize(read.GetScaledDimensions(float.Min(1f, float.Max((float)wanted.Width / read.Info.Width, (float)wanted.Height / read.Info.Height)))).WithAlphaType(SKAlphaType.Premul);
            (SKSizeI shown, SKMatrix orientation) = ImageSource.Encoded.Oriented(read.EncodedOrigin, raw.Size);
            return _offscreen(raw.WithSize(shown)).ToFin(Fault.Of(UIReason.Refused, shown)).Bind(surface => Frames(read, raw, surface, orientation));
        });
    }

    private static Fin<LoadedMedia> Motion(ArtKey key) {
        using AnimationBuilder builder = Animation.CreateBuilder();
        using DataUriResourceProvider embedded = new(preDecode: true);
        builder.SetFontManager(SKFontManager.Default).SetResourceProvider(embedded);
        return Optional(builder.Build(key.Source.Shown(key.Shaded))).ToFin(Fault.Of(UIReason.Unreadable, key.Source.Key)).Map(static motion => (LoadedMedia)new LoadedMedia.Lottie(motion));
    }

    private static readonly Seq<(string Keyword, Token Token)> s_systemColors = [
        ("Canvas", Token.Canvas), ("Window", Token.Canvas), ("CanvasText", Token.CanvasText), ("WindowText", Token.CanvasText), ("GrayText", Token.GrayText),
        ("AccentColor", Token.AccentColor), ("LinkText", Token.LinkText), ("AccentColorText", Token.AccentColorText),
        ("Highlight", Token.Highlight), ("SelectedItem", Token.Highlight), ("HighlightText", Token.HighlightText), ("SelectedItemText", Token.HighlightText),
        ("ButtonFace", Token.ButtonFace), ("ButtonText", Token.ButtonText), ("ButtonBorder", Token.ButtonBorder), ("Field", Token.Field), ("FieldText", Token.FieldText)];

    private Fin<LoadedMedia> Vector(ArtKey key) {
        using Stream held = key.Source.Shown(key.Shaded).AsStream();
        SvgDictionarySystemColorProvider colors = new(s_systemColors.Choose(pair => key.Chrome.Find(pair.Token).Map(color => (pair.Keyword, Color: Drawn((SKColor)color))))
            .ToDictionary(static pair => pair.Keyword, static pair => pair.Color, StringComparer.OrdinalIgnoreCase));
        using IDisposable scope = SvgSystemColorResolver.PushProvider(colors);
        string css = string.Concat(key.Classes.AsIterable().Select(static pair => string.Create(CultureInfo.InvariantCulture, $".{pair.Key}{{fill:#{pair.Value.Red:x2}{pair.Value.Green:x2}{pair.Value.Blue:x2};fill-opacity:{pair.Value.Alpha / 255f}}}")));
        SvgParameters parameters = new(Entities: null, Css: css.Length > 0 ? css : null, CurrentColor: key.Current.Map(Drawn).ToNullable());
        return Try.lift(() => Optional(SvgService.Open(held, parameters)).ToFin(Fault.Of(UIReason.Unreadable, key.Source.Key)).Bind(document =>
                document.Descendants().OfType<SvgAnimationElement>().Any()
                    ? LoadedMedia.Smil.Of(document, settings => Configured(settings).SystemColorProvider = colors, key.Source.Key)
                    : Optional(SKSvg.ToPicture(document, _model, _loader)).ToFin(Fault.Of(UIReason.Unreadable, key.Source.Key)).Map(static art => (LoadedMedia)new LoadedMedia.Picture(art))))
            .Run()
            .MapFail(error => error.HasException<SvgProcessingLimitException>() ? Fault.Of(UIReason.Refused, key.Source.Key, inner: error) : error);
    }

    private SKSvgSettings Configured(SKSvgSettings settings) {
        settings.ColorType = _target.ColorType;
        settings.AlphaType = _target.AlphaType;
        settings.TypefaceProviders = [new EmbeddedFaces(_shaping), .. settings.TypefaceProviders ?? []];
        return settings;
    }

    // --- [DECODING]

    private static Fin<Decoded> Frames(SKCodec codec, SKImageInfo raw, SKSurface surface, SKMatrix orientation) {
        using SKSurface owned = surface;
        using SKBitmap canvas = new(raw);
        owned.Canvas.SetMatrix(in orientation);
        Seq<(SKImage Image, Duration Shown)> frames = [];
        int prior = SKCodecOptions.Default.PriorFrame;
        for (int index = 0, count = int.Max(1, codec.FrameCount); index < count; index++) {
            bool animated = codec.GetFrameInfo(index, out SKCodecFrameInfo timing);
            using SKBitmap? temporary = animated && timing.DisposalMethod is SKCodecAnimationDisposalMethod.RestorePrevious ? new(raw) : null;
            SKBitmap destination = temporary ?? canvas;
            int based = animated && timing.RequiredFrame >= 0 ? prior : SKCodecOptions.Default.PriorFrame;
            if (temporary is not null && based >= 0 && !canvas.CopyTo(temporary)) return Failed(Fault.Of(UIReason.Refused, raw.Size));
            SKCodecResult result = codec.GetPixels(raw, destination.GetPixels(), new SKCodecOptions(index, based));
            if (result is not (SKCodecResult.Success or SKCodecResult.IncompleteInput)) return Failed(Fault.Of(UIReason.Unreadable, result));
            if (animated && codec.EncodedFormat is SKEncodedImageFormat.Heif && !codec.GetFrameInfo(index, out timing)) return Failed(Fault.Of(UIReason.Unreadable, index));
            using SKImage pixels = SKImage.FromBitmap(destination);
            owned.Canvas.Clear(SKColors.Transparent);
            owned.Canvas.DrawImage(pixels, 0f, 0f, SKSamplingOptions.Default, paint: null);
            frames = frames.Add((owned.Snapshot(), animated ? Duration.FromMilliseconds(timing.Duration) : Duration.Zero));
            if (temporary is null) prior = index;
        }
        return new Decoded(frames);

        Fin<Decoded> Failed(Fault<UIReason> error) {
            frames.Iter(static frame => frame.Image.Dispose());
            return error;
        }
    }

    private static Color Drawn(SKColor color) => Color.FromArgb(color.Alpha, color.Red, color.Green, color.Blue);

    private sealed class EmbeddedFaces(Shaping shaping) : ITypefaceProvider {
        public SKTypeface? FromFamilyName(string fontFamily, SKFontStyleWeight fontWeight, SKFontStyleWidth fontWidth, SKFontStyleSlant fontStyle) =>
            toSeq(fontFamily.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)).Choose(family => shaping.Matching(family.Trim('\'', '"'), fontWeight, fontWidth, fontStyle)).Head.ValueUnsafe();
    }
}
