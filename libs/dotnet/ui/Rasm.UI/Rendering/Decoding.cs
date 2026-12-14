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

    internal sealed record Smil : LoadedMedia {
        private Smil(SKSvg document) => Document = document;

        internal SKSvg Document { get; }

        internal static Fin<LoadedMedia> Of(SvgDocument source, SKSvgSettings template, ISvgSystemColorProvider colors, string resource) {
            SKSvg loaded = new();
            template.CopyTo(loaded.Settings);
            loaded.Settings.SystemColorProvider = colors;
            return loaded.FromSvgDocument(source) is not null ? new Smil(loaded) : Refused(loaded, resource);
        }

        private static Fin<LoadedMedia> Refused(SKSvg loaded, string resource) {
            loaded.Dispose();
            return Fault.Of(UIReason.Unreadable, resource);
        }
    }

    internal sealed record Lottie(Animation Motion) : LoadedMedia;
}

internal sealed class Decoded(Seq<(SKImage Image, NodaTime.Duration Shown)> frames) : IDisposable {
    private readonly Seq<(SKImage Image, NodaTime.Duration End)> _timeline =
        frames.Zip(frames.Scan(NodaTime.Duration.Zero, static (end, frame) => end + frame.Shown).Tail, static (frame, end) => (frame.Image, end)).Strict();

    internal bool Animated => _timeline.Count > 1;

    internal Option<SKImage> At(NodaTime.Duration now)
        => from last in _timeline.Last
           let phase = last.End * Phase(now, last.End)
           from shown in _timeline.Find(frame => frame.End > phase) | Some(last)
           select shown.Image;

    internal static double Phase(NodaTime.Duration now, NodaTime.Duration period) => period > NodaTime.Duration.Zero ? (now / period) - Math.Floor(now / period) : 0d;

    public void Dispose() => _timeline.Iter(static frame => frame.Image.Dispose());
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

    internal Fin<Decoded> Decode((ImageSource.Encoded Source, SKSizeI Pixels) key) {
        using SKCodec? codec = SKCodec.Create(key.Source.Data);
        return from read in Optional(codec).ToFin(Fault.Of(UIReason.Unreadable, key.Source.Data.Size))
               let wanted = ImageSource.Encoded.Oriented(read.EncodedOrigin, key.Pixels).Shown
               let raw = read.Info.WithSize(read.GetScaledDimensions(float.Min(1f, float.Max((float)wanted.Width / read.Info.Width, (float)wanted.Height / read.Info.Height)))).WithAlphaType(SKAlphaType.Premul)
               let oriented = ImageSource.Encoded.Oriented(read.EncodedOrigin, raw.Size)
               from decoded in read.FrameCount <= 1 && read.EncodedOrigin is SKEncodedOrigin.TopLeft
                   ? Still(read, raw)
                   : _offscreen(raw.WithSize(oriented.Shown)).ToFin(Fault.Of(UIReason.Refused, oriented.Shown)).Bind(surface => Frames(read, raw, surface, oriented.Matrix))
               select decoded;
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

    private static readonly SKPaint s_replace = new() { BlendMode = SKBlendMode.Src };

    private static Fin<Decoded> Still(SKCodec codec, SKImageInfo raw) {
        using SKBitmap pixels = new(raw);
        return Read(codec, raw, pixels, SKCodecOptions.Default).Map(_ => {
            pixels.SetImmutable();
            return new Decoded([(SKImage.FromBitmap(pixels), NodaTime.Duration.Zero)]);
        });
    }

    private static Fin<Unit> Read(SKCodec codec, SKImageInfo raw, SKBitmap into, SKCodecOptions options)
        => codec.GetPixels(raw, into.GetPixels(), options) switch {
            SKCodecResult.Success or SKCodecResult.IncompleteInput => unit,
            var result => Fault.Of(UIReason.Unreadable, result),
        };

    private static Fin<Decoded> Frames(SKCodec codec, SKImageInfo raw, SKSurface surface, SKMatrix orientation) {
        using SKSurface owned = surface;
        using SKBitmap canvas = new(raw);
        Seq<(int Index, Option<SKCodecFrameInfo> Timing, bool Dependent, bool Restores)> timeline = toSeq(Range(0, int.Max(1, codec.FrameCount)))
            .Map(index => codec.GetFrameInfo(index, out SKCodecFrameInfo timing)
                ? (index, Some(timing), timing.RequiredFrame >= 0, timing.DisposalMethod is SKCodecAnimationDisposalMethod.RestorePrevious)
                : (index, Option<SKCodecFrameInfo>.None, false, false))
            .Strict();
        using SKBitmap restored = timeline.Exists(static frame => frame.Restores) ? new SKBitmap(raw) : new SKBitmap();
        owned.Canvas.SetMatrix(in orientation);
        return (from step in timeline.Zip(timeline.Scan(SKCodecOptions.Default.PriorFrame, static (prior, frame) => frame.Restores ? prior : frame.Index))
                let based = step.First.Dependent ? step.Second : SKCodecOptions.Default.PriorFrame
                select (step.First.Index, step.First.Timing, Based: based, Into: step.First.Restores ? restored : canvas, Seeded: step.First.Restores && based >= 0))
            .FoldM(Seq<(SKImage Image, NodaTime.Duration Shown)>(), (frames, frame) =>
                (from seeded in Fault.Unless(!frame.Seeded || canvas.CopyTo(frame.Into), UIReason.Refused, raw.Size)
                 from read in Read(codec, raw, frame.Into, new SKCodecOptions(frame.Index, frame.Based))
                 from shown in frame.Timing.Map(timing => codec.EncodedFormat switch {
                     SKEncodedImageFormat.Heif when codec.GetFrameInfo(frame.Index, out SKCodecFrameInfo settled) => Fin.Succ(NodaTime.Duration.FromMilliseconds(settled.Duration)),
                     SKEncodedImageFormat.Heif => Fault.Of(UIReason.Unreadable, frame.Index),
                     _ => NodaTime.Duration.FromMilliseconds(timing.Duration),
                 }).IfNone(NodaTime.Duration.Zero)
                 select shown)
                .Map(shown => {
                    owned.Canvas.DrawBitmap(frame.Into, 0f, 0f, SKSamplingOptions.Default, s_replace);
                    return frames.Add((Image: owned.Snapshot(), Shown: shown));
                })
                .MapFail(error => {
                    frames.Iter(static held => held.Image.Dispose());
                    return error;
                }))
            .As().Map(static frames => new Decoded(frames));
    }

    private static Color Drawn(SKColor color) => Color.FromArgb(color.Alpha, color.Red, color.Green, color.Blue);

    private sealed class EmbeddedFaces(Shaping shaping) : ITypefaceProvider {
        public SKTypeface? FromFamilyName(string fontFamily, SKFontStyleWeight fontWeight, SKFontStyleWidth fontWidth, SKFontStyleSlant fontStyle)
            => toSeq(fontFamily.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)).Choose(family => shaping.Matching(family.Trim('\'', '"'), fontWeight, fontWidth, fontStyle)).Head.ValueUnsafe();
    }
}
