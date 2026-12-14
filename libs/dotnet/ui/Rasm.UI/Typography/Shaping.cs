using System.Collections.Concurrent;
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
    private readonly ConditionalWeakTable<SKTypeface, Instanced> _instances = [];
    private readonly WeakValueDictionary<(nint Typeface, Seq<SKFontVariationPositionCoordinate> Position, int Palette, Seq<SKFontPaletteOverride> Overrides), SKTypeface> _clones = [];
    private readonly ThreadLocal<HarfBuzzSharp.Buffer> _buffers = new(static () => new(), trackAllValues: true);
    private readonly ThreadLocal<Func<CultureInfo, BreakIterator>> _lineBreaks = new(static () => memo<CultureInfo, BreakIterator>(BreakIterator.GetLineInstance));
    private readonly ConcurrentDictionary<(string Family, int Weight, SKFontStyleWidth Width, bool Italic, string Tag, int Point), Lazy<Option<SKTypeface>>> _fallbacks = new();
    private readonly ConcurrentDictionary<CultureInfo, Language> _languages = new();
    private readonly Seq<SKTypeface> _embedded;

    public Shaping(Seq<SKTypeface> embedded = default) {
        _embedded = embedded;
        Mapper = new FontMapping(this);
    }

    internal FontMapper Mapper { get; }

    internal HarfBuzzSharp.Buffer Buffer => Optional(_buffers.Value).IfNone(static () => new());

    internal BreakIterator LineBreaks(CultureInfo culture) => Optional(_lineBreaks.Value).IfNone(BreakIterator.GetLineInstance)(culture);

    internal Language LanguageOf(CultureInfo culture) => _languages.GetOrAdd(culture, static held => new Language(held.IetfLanguageTag));

    // --- [TYPEFACES]

    internal Option<SKTypeface> Matching(string family, SKFontStyleWeight weight, SKFontStyleWidth width, SKFontStyleSlant slant)
        => Optional(_embedded
            .Filter(face => string.Equals(face.FamilyName, family, StringComparison.OrdinalIgnoreCase))
            .MinBy(face => (face.IsItalic != (slant is not SKFontStyleSlant.Upright), Math.Abs(face.FontWeight - (int)weight), Math.Abs(face.FontWidth - (int)width))));

    internal Option<SKTypeface> Covering(TextStyle style, string tag, int point)
        => _fallbacks.GetOrAdd((style.FontFamily, style.FontWeight, style.FontWidth, style.FontItalic, tag, point), static (key, held) => new Lazy<Option<SKTypeface>>(() =>
            Optional(SKFontManager.Default.MatchCharacter(key.Family, key.Weight, (int)key.Width, Slant(held), [key.Tag], key.Point))), style).Value;

    internal SKFontMetrics Metrics(SKTypeface typeface, float size) => Held(typeface).Metrics(size);

    internal Font HarfBuzzFont(SKTypeface typeface) => Held(typeface).Font.Value;

    private Instanced Held(SKTypeface typeface) => _instances.GetOrAdd(typeface, static face => new Instanced(face, None));

    private static SKFontStyleSlant Slant(TextStyle style) => style.FontItalic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright;

    internal SKTypeface Instance(SKTypeface based, TextStyle style) {
        Instanced origin = Held(based);
        Seq<SKFontVariationPositionCoordinate> position = origin.Axes.Map(axis => {
            Tag tag = (uint)axis.Tag;
            return new SKFontVariationPositionCoordinate {
                Axis = axis.Tag,
                Value = float.Clamp((style.Variations.Find(tag) || s_derived.Find(tag).Map(derive => derive(style, axis)) || origin.Position.Find(at => at.Axis == axis.Tag).Map(static at => at.Value)).IfNone(axis.Default), axis.Min, axis.Max),
            };
        }).Strict();
        int palette = style.Dark ? origin.DarkPalette.Value : 0;
        return position == origin.Position && palette is 0 && style.Palette.IsEmpty ? based : Cloned();

        SKTypeface Cloned() {
            using Lock.Scope locked = _gate.EnterScope();
            (nint, Seq<SKFontVariationPositionCoordinate>, int, Seq<SKFontPaletteOverride>) key = (based.Handle, position, palette, style.Palette);
            return _clones.TryGetValue(key, out SKTypeface? kept) ? kept
                : Some(based.Clone(new SKFontArguments { VariationDesignPosition = [.. position], PaletteIndex = palette, PaletteOverrides = [.. style.Palette] }))
                    .Filter(clone => !ReferenceEquals(clone, based))
                    .Map(clone => {
                        _instances.Add(clone, new Instanced(clone, origin));
                        _clones.Add(key, clone);
                        return clone;
                    }).IfNone(based);
        }
    }

    private sealed class FontMapping(Shaping shaping) : FontMapper {
        private readonly ConcurrentDictionary<(string Family, int Weight, SKFontStyleWidth Width, bool Italic), Lazy<SKTypeface>> _mapped = new();

        public override SKTypeface TypefaceFromStyle(IStyle style, bool ignoreFontVariants) {
            TextStyle stated = (TextStyle)style;
            return stated.Fallback.IfNone(() => _mapped.GetOrAdd((stated.FontFamily, stated.FontWeight, stated.FontWidth, stated.FontItalic), _ => new Lazy<SKTypeface>(() =>
                shaping.Matching(stated.FontFamily, (SKFontStyleWeight)stated.FontWeight, stated.FontWidth, Slant(stated)).IfNone(() => base.TypefaceFromStyle(style, ignoreFontVariants)))).Value);
        }
    }

    private sealed class Instanced : IDisposable {
        private readonly Option<SKTypeface> _clone;
        private readonly Lazy<Face> _face;

        internal Instanced(SKTypeface typeface, Option<Instanced> origin) {
            (_clone, Position, Axes) = (origin.Map(_ => typeface), toSeq(typeface.VariationDesignPosition).Strict(), toSeq(typeface.VariationDesignParameters).Strict());
            _face = origin.Map(static held => held._face).IfNone(() => new(() => {
                using Blob blob = typeface.OpenStream(out int index).ToHarfBuzzBlob();
                blob.MakeImmutable();
                Face face = new(blob, index);
                face.MakeImmutable();
                return face;
            }));
            Font = new(() => {
                Font font = origin.Map(static held => new Font(held.Font.Value)).IfNone(() => new Font(_face.Value));
                font.SetVariations([.. Position.Map(static at => new Variation { Tag = (uint)at.Axis, Value = at.Value })]);
                return font;
            });
            DarkPalette = new(() => Range(0, _face.Value.PaletteCount).Find(index => _face.Value.GetPaletteFlags(index).HasFlag(OpenTypeColorPaletteFlags.UsableWithDarkBackground)).IfNone(0));
            Metrics = memoUnsafe<float, SKFontMetrics>(size => new SKFont(typeface, size).Using(static font => font.Metrics));
        }

        internal Seq<SKFontVariationPositionCoordinate> Position { get; }
        internal Seq<SKFontVariationAxis> Axes { get; }
        internal Lazy<Font> Font { get; }
        internal Lazy<int> DarkPalette { get; }
        internal Func<float, SKFontMetrics> Metrics { get; }

        public void Dispose() {
            Some(Font).Filter(static held => held.IsValueCreated).Iter(static held => held.Value.Dispose());
            Some(_face).Filter(static held => held.IsValueCreated).Iter(static held => held.Value.Dispose());
            _clone.Iter(static held => held.Dispose());
        }
    }

    // --- [RELEASE]

    public void Dispose() {
        lock (_gate) {
            toSeq(_instances.Select(static entry => (IDisposable)entry.Value).Concat(_buffers.Values)).Strict().Iter(static held => held.Dispose());
            _clones.Dispose();
            _instances.Clear();
            _buffers.Dispose();
            _lineBreaks.Dispose();
        }
    }
}
