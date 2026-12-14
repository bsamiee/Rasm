using System.Globalization;
using System.Runtime.CompilerServices;
using HarfBuzzSharp;
using ICU4N.Text;
using Singulink.Collections;
using SkiaSharp;
using SkiaSharp.HarfBuzz;
using Topten.RichTextKit;

namespace Rasm.UI.Typography;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Shaping : IDisposable {

    // --- [STATE]

    private static readonly float[] s_widthPercents = [50f, 62.5f, 75f, 87.5f, 100f, 112.5f, 125f, 150f, 200f];
    private static readonly HashMap<Tag, Func<TextStyle, SKFontVariationAxis, float>> s_derived = HashMap<Tag, Func<TextStyle, SKFontVariationAxis, float>>(
        (Tag.Parse("wght"), static (style, _) => style.FontWeight),
        (Tag.Parse("wdth"), static (style, _) => s_widthPercents[int.Clamp((int)style.FontWidth - 1, 0, s_widthPercents.Length - 1)]),
        (Tag.Parse("ital"), static (style, axis) => style.FontItalic ? axis.Max : axis.Min),
        (Tag.Parse("slnt"), static (style, axis) => style.FontItalic ? axis.Min : axis.Default),
        (Tag.Parse("opsz"), static (style, _) => style.FontSize));

    private readonly Lock _gate = new();
    private readonly ConditionalWeakTable<SKTypeface, Face> _faces = [];
    private readonly ConditionalWeakTable<SKTypeface, Font> _fonts = [];
    private readonly ConditionalWeakTable<SKTypeface, Design> _designs = [];
    private readonly ConditionalWeakTable<SKTypeface, Func<float, SKFontMetrics>> _metrics = [];
    private readonly WeakValueDictionary<(nint Typeface, Seq<SKFontVariationPositionCoordinate> Position, int Palette, Seq<SKFontPaletteOverride> Overrides), SKTypeface> _clones = [];
    private readonly ConditionalWeakTable<SKTypeface, SKTypeface> _bases = [];
    private readonly ThreadLocal<HarfBuzzSharp.Buffer> _buffers = new(static () => new(), trackAllValues: true);
    private readonly ThreadLocal<Func<CultureInfo, BreakIterator>> _lineBreaks = new(static () => memo<CultureInfo, BreakIterator>(BreakIterator.GetLineInstance));
    private readonly AtomHashMap<(string Family, int Weight, SKFontStyleWidth Width, bool Italic, string Tag, int Point), Lazy<Option<SKTypeface>>> _fallbacks =
        AtomHashMap<(string Family, int Weight, SKFontStyleWidth Width, bool Italic, string Tag, int Point), Lazy<Option<SKTypeface>>>();
    private readonly AtomHashMap<CultureInfo, Lazy<Language>> _languages = AtomHashMap<CultureInfo, Lazy<Language>>();
    private readonly Seq<SKTypeface> _embedded;

    public Shaping(Seq<SKTypeface> embedded = default) {
        _embedded = embedded;
        Mapper = new FontMapping(this);
    }

    internal FontMapper Mapper { get; }

    internal HarfBuzzSharp.Buffer Buffer => Optional(_buffers.Value).IfNone(static () => new());

    internal BreakIterator LineBreaks(CultureInfo culture) => Optional(_lineBreaks.Value).IfNone(BreakIterator.GetLineInstance)(culture);

    internal Language LanguageOf(CultureInfo culture) => _languages.FindOrAdd(culture, () => new Lazy<Language>(() => new Language(culture.IetfLanguageTag))).Value;

    // --- [TYPEFACES]

    private sealed record Design(Seq<SKFontVariationPositionCoordinate> Position, HashMap<Tag, float> Current, Seq<SKFontVariationAxis> Axes, Lazy<int> DarkPalette);

    internal Option<SKTypeface> Matching(string family, SKFontStyleWeight weight, SKFontStyleWidth width, SKFontStyleSlant slant)
        => Optional(_embedded
            .Filter(face => string.Equals(face.FamilyName, family, StringComparison.OrdinalIgnoreCase))
            .MinBy(face => (face.IsItalic != (slant is not SKFontStyleSlant.Upright), Math.Abs(face.FontWeight - (int)weight), Math.Abs(face.FontWidth - (int)width))));

    internal Option<SKTypeface> Covering(TextStyle style, string tag, int point)
        => _fallbacks.FindOrAdd((style.FontFamily, style.FontWeight, style.FontWidth, style.FontItalic, tag, point), () => new Lazy<Option<SKTypeface>>(() =>
            Optional(SKFontManager.Default.MatchCharacter(style.FontFamily, style.FontWeight, (int)style.FontWidth, Slant(style), [tag], point)))).Value;

    internal SKFontMetrics Metrics(SKTypeface typeface, float size)
        => _metrics.GetOrAdd(typeface, static face => memoUnsafe<float, SKFontMetrics>(size => {
            using SKFont font = new(face, size);
            return font.Metrics;
        }))(size);

    private static SKFontStyleSlant Slant(TextStyle style) => style.FontItalic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright;

    internal SKTypeface Instance(SKTypeface based, TextStyle style) {
        Design design = _designs.GetOrAdd(based, static (face, shaping) => {
            Seq<SKFontVariationPositionCoordinate> position = toSeq(face.VariationDesignPosition).Strict();
            return new Design(position, toHashMap(position.Map(static at => ((Tag)(uint)at.Axis, at.Value))), toSeq(face.VariationDesignParameters).Strict(), new Lazy<int>(() => shaping.DarkPalette(face)));
        }, this);
        Seq<SKFontVariationPositionCoordinate> position = design.Axes.Map(axis => {
            Tag tag = (uint)axis.Tag;
            return new SKFontVariationPositionCoordinate {
                Axis = axis.Tag,
                Value = float.Clamp((style.Variations.Find(tag) || s_derived.Find(tag).Map(derive => derive(style, axis)) || design.Current.Find(tag)).IfNone(axis.Default), axis.Min, axis.Max),
            };
        }).Strict();
        int palette = style.Dark ? design.DarkPalette.Value : 0;
        return position == design.Position && palette is 0 && style.Palette.IsEmpty ? based : Cloned();

        SKTypeface Cloned() {
            using Lock.Scope locked = _gate.EnterScope();
            (nint, Seq<SKFontVariationPositionCoordinate>, int, Seq<SKFontPaletteOverride>) key = (based.Handle, position, palette, style.Palette);
            return _clones.TryGetValue(key, out SKTypeface? kept) ? kept
                : Some(based.Clone(new SKFontArguments { VariationDesignPosition = [.. position], PaletteIndex = palette, PaletteOverrides = [.. style.Palette] }))
                    .Filter(clone => !ReferenceEquals(clone, based))
                    .Map(clone => {
                        _bases.AddOrUpdate(clone, based);
                        _clones.Add(key, clone);
                        return clone;
                    }).IfNone(based);
        }
    }

    private int DarkPalette(SKTypeface typeface) {
        Face face = HarfBuzzFace(typeface);
        return Range(0, face.PaletteCount).Find(index => face.GetPaletteFlags(index).HasFlag(OpenTypeColorPaletteFlags.UsableWithDarkBackground)).IfNone(0);
    }

    private sealed class FontMapping(Shaping shaping) : FontMapper {
        private readonly AtomHashMap<(string Family, int Weight, SKFontStyleWidth Width, bool Italic), Lazy<SKTypeface>> _mapped = AtomHashMap<(string Family, int Weight, SKFontStyleWidth Width, bool Italic), Lazy<SKTypeface>>();

        public override SKTypeface TypefaceFromStyle(IStyle style, bool ignoreFontVariants) {
            TextStyle stated = (TextStyle)style;
            return stated.Fallback.IfNone(() => _mapped.FindOrAdd((stated.FontFamily, stated.FontWeight, stated.FontWidth, stated.FontItalic), () => new Lazy<SKTypeface>(() =>
                shaping.Matching(stated.FontFamily, (SKFontStyleWeight)stated.FontWeight, stated.FontWidth, Slant(stated)).IfNone(() => base.TypefaceFromStyle(style, ignoreFontVariants)))).Value);
        }
    }

    // --- [SHAPING]

    internal Font HarfBuzzFont(SKTypeface typeface) {
        lock (_gate) return _fonts.GetOrAdd(typeface, static (face, shaping) => {
            Font font = shaping._bases.TryGetValue(face, out SKTypeface? based) ? new Font(shaping.HarfBuzzFont(based)) : new Font(shaping.HarfBuzzFace(face));
            font.SetVariations([.. face.VariationDesignPosition.Select(static at => new Variation { Tag = (uint)at.Axis, Value = at.Value })]);
            return font;
        }, this);
    }

    private Face HarfBuzzFace(SKTypeface typeface) {
        lock (_gate) return _faces.GetOrAdd(typeface, static face => {
            using Blob blob = face.OpenStream(out int index).ToHarfBuzzBlob();
            blob.MakeImmutable();
            Face held = new(blob, index);
            held.MakeImmutable();
            return held;
        });
    }

    // --- [RELEASE]

    public void Dispose() {
        lock (_gate) {
            Seq<IDisposable> held = toSeq(_fonts.Select(static entry => (IDisposable)entry.Value).Concat(_faces.Select(static entry => entry.Value)).Concat(_bases.Select(static entry => entry.Key)).Concat(_buffers.Values)).Strict();
            held.Iter(static resource => resource.Dispose());
            _clones.Dispose();
            _bases.Clear();
            _fonts.Clear();
            _faces.Clear();
            _designs.Clear();
            _metrics.Clear();
            _buffers.Dispose();
            _lineBreaks.Dispose();
        }
    }
}
