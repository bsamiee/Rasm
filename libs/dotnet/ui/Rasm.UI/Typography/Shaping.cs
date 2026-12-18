using System.Collections.Concurrent;
using System.Globalization;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using HarfBuzzSharp;
using ICU4N.Text;
using Rasm.UI.Editing.Values;
using Singulink.Collections;
using SkiaSharp;
using SkiaSharp.HarfBuzz;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.UI.Typography;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Shaping : IDisposable {

    // --- [STATE]

    private static readonly float[] s_widthPercents = [50f, 62.5f, 75f, 87.5f, 100f, 112.5f, 125f, 150f, 200f];
    private static readonly HashMap<Tag, Func<TextStyle, SKFontVariationAxis, float>> s_derived = [
        (Tag.Parse("wght"), static (style, _) => style.FontWeight),
        (Tag.Parse("wdth"), static (style, _) => s_widthPercents[int.Clamp((int)style.FontWidth - 1, 0, s_widthPercents.Length - 1)]),
        (Tag.Parse("ital"), static (style, axis) => style.FontItalic ? axis.Max : axis.Min),
        (Tag.Parse("slnt"), static (style, axis) => style.FontItalic ? axis.Min : axis.Default),
        (Tag.Parse("opsz"), static (style, _) => style.FontSize),
    ];

    private readonly Lock _gate = new();
    private readonly ConcurrentDictionary<(string Family, SKFontStyleWeight Weight, SKFontStyleWidth Width, bool Italic), Lazy<SKTypeface>> _mapped = new();
    private readonly ConditionalWeakTable<SKTypeface, Instanced> _instances = [];
    private readonly WeakValueDictionary<(nint Typeface, Seq<SKFontVariationPositionCoordinate> Position, int Palette, Seq<SKFontPaletteOverride> Overrides), SKTypeface> _clones =
        [];
    private readonly ThreadLocal<(HarfBuzzSharp.Buffer Buffer, Func<CultureInfo, BreakIterator> Breaks)> _scratch =
        new(static () => (new HarfBuzzSharp.Buffer(), memo<CultureInfo, BreakIterator>(BreakIterator.GetLineInstance)), trackAllValues: true);
    private readonly ICache<(string Family, int Weight, SKFontStyleWidth Width, bool Italic, string Tag, int Point), Option<SKTypeface>> _fallbacks =
        new ConcurrentLruBuilder<(string Family, int Weight, SKFontStyleWidth Width, bool Italic, string Tag, int Point), Option<SKTypeface>>()
            .WithCapacity(4096)
            .WithAtomicGetOrAdd()
            .Build();
    private readonly ConcurrentDictionary<CultureInfo, Lazy<Language>> _languages = new();
    private readonly Seq<SKTypeface> _embedded;

    public Shaping(Seq<SKTypeface> embedded = default) {
        _embedded = embedded;
        Mapper = new FontMapping(this);
    }

    internal FontMapper Mapper { get; }

    internal HarfBuzzSharp.Buffer Buffer => _scratch.Value.Buffer;

    public Seq<int> LineBreaks(string text, CultureInfo culture) {
        BreakIterator iterator = _scratch.Value.Breaks(culture);
        iterator.SetText(text);
        return toSeq(SuperEnumerable.Generate(iterator.First(), _ => iterator.Next()).TakeWhile(static next => next != BreakIterator.Done)).Strict();
    }

    public float Width(string text, string family, float size, SKFontStyleWeight weight, CultureInfo culture)
        => Width(text, new TextFace { Family = family, Weight = weight }, size, culture);

    public float Width(string text, TextFace face, float size, CultureInfo culture) {
        TextStyle style = Typesetting.Face(this, face, size, 0f);
        return new Paragraph(new Passage(this, culture, style, [(text, style)], TextAlignment.Auto, None, None, Fraction.MaxValue)).Natural.Lines
            .Map(static line => line.Width).Max(0f);
    }

    internal Language LanguageOf(CultureInfo culture) => _languages.GetOrAdd(culture, static key => new Lazy<Language>(() => new Language(key.IetfLanguageTag))).Value;

    // --- [TYPEFACES]

    internal SKTypeface Typeface(string family, SKFontStyleWeight weight, SKFontStyleWidth width, bool italic)
        => _mapped.GetOrAdd((family, weight, width, italic), static (key, owner) => new Lazy<SKTypeface>(() =>
            owner.Matching(key.Family, key.Weight, key.Width, Slant(key.Italic), fallback: true).IfNone(static () => SKTypeface.Default)), this).Value;

    internal Option<SKTypeface> Matching(string family, SKFontStyleWeight weight, SKFontStyleWidth width, SKFontStyleSlant slant, bool fallback = false) {
        return Optional(_embedded
                .Filter(face => string.Equals(face.FamilyName, family, StringComparison.OrdinalIgnoreCase))
                .MinBy(face => (face.IsItalic != (slant is not SKFontStyleSlant.Upright), Math.Abs(face.FontWeight - (int)weight), Math.Abs(face.FontWidth - (int)width))))
            || Matched();

        Option<SKTypeface> Matched() {
            using SKFontStyle style = new(weight, width, slant);
            return Optional(SKFontManager.Default.MatchFamily(family, style))
                || (fallback ? Optional(SKFontManager.Default.MatchFamily(familyName: null, style)) : None);
        }
    }

    internal Option<SKTypeface> Covering(TextStyle style, string tag, int point)
        => _fallbacks.GetOrAdd((style.FontFamily, style.FontWeight, style.FontWidth, style.FontItalic, tag, point),
            static key => Optional(SKFontManager.Default.MatchCharacter(key.Family, key.Weight, (int)key.Width, Slant(key.Italic), [key.Tag], key.Point)));

    internal Font HarfBuzzFont(SKTypeface typeface) => Held(typeface).Font.Value;

    private Instanced Held(SKTypeface typeface) => _instances.GetOrAdd(typeface, static face => new Instanced(face, None));

    private static SKFontStyleSlant Slant(bool italic) => italic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright;

    internal SKTypeface Instance(SKTypeface based, TextStyle style) {
        Instanced origin = Held(based);
        Seq<SKFontVariationPositionCoordinate> position = origin.Axes.Map(axis => {
            Tag tag = (uint)axis.Tag;
            return new SKFontVariationPositionCoordinate {
                Axis = axis.Tag,
                Value = float.Clamp((style.Variations.Find(tag) || s_derived.Find(tag).Map(derive => derive(style, axis))
                    || origin.Position.Find(at => at.Axis == axis.Tag).Map(static at => at.Value)).IfNone(axis.Default), axis.Min, axis.Max),
            };
        }).Strict();
        int palette = style.Dark ? origin.DarkPalette.Value : 0;
        return position == origin.Position && palette is 0 && style.Palette.IsEmpty ? based : Cloned();

        SKTypeface Cloned() {
            lock (_gate) {
                (nint, Seq<SKFontVariationPositionCoordinate>, int, Seq<SKFontPaletteOverride>) key = (based.Handle, position, palette, style.Palette);
                return _clones.TryGetValue(key, out SKTypeface? kept) ? kept
                    : Optional(based.Clone(new SKFontArguments { VariationDesignPosition = [.. position], PaletteIndex = palette, PaletteOverrides = [.. style.Palette] }))
                        .Filter(clone => !ReferenceEquals(clone, based))
                        .Map(clone => {
                            _ = _instances.GetOrAdd(clone, static (face, held) => new Instanced(face, held), origin);
                            _clones[key] = clone;
                            return clone;
                        }).IfNone(based);
            }
        }
    }

    private sealed class FontMapping(Shaping shaping) : FontMapper {
        public override SKTypeface TypefaceFromStyle(IStyle style, bool ignoreFontVariants) {
            TextStyle stated = (TextStyle)style;
            return stated.Fallback.IfNone(() => shaping.Typeface(stated.FontFamily, (SKFontStyleWeight)stated.FontWeight, stated.FontWidth, stated.FontItalic));
        }
    }

    private sealed class Instanced : IDisposable {
        private readonly Option<SKTypeface> _clone;
        private readonly Lazy<Face> _face;

        internal Instanced(SKTypeface typeface, Option<Instanced> origin) {
            (_clone, Position, Axes) = (origin.Map(_ => typeface), toSeq(typeface.VariationDesignPosition).Strict(), toSeq(typeface.VariationDesignParameters).Strict());
            _face = origin.Map(static held => held._face).IfNone(() => new(() => {
                using Blob blob = Optional(typeface.OpenStream(out int index)).Map(static stream => stream.ToHarfBuzzBlob()).IfNone(Blob.Empty);
                Face face = new(blob, index);
                face.MakeImmutable();
                return face;
            }));
            Font = new(() => {
                Font font = new(_face.Value);
                font.SetVariations([.. Position.Map(static at => new Variation { Tag = (uint)at.Axis, Value = at.Value })]);
                return font;
            });
            DarkPalette = new(() => Range(0, _face.Value.PaletteCount)
                .Find(index => _face.Value.GetPaletteFlags(index).HasFlag(OpenTypeColorPaletteFlags.UsableWithDarkBackground)).IfNone(0));
        }

        internal Seq<SKFontVariationPositionCoordinate> Position { get; }
        internal Seq<SKFontVariationAxis> Axes { get; }
        internal Lazy<Font> Font { get; }
        internal Lazy<int> DarkPalette { get; }

        public void Dispose() {
            if (Font.IsValueCreated) Font.Value.Dispose();
            if (_clone.IsNone && _face.IsValueCreated) _face.Value.Dispose();
            _clone.Iter(static held => held.Dispose());
        }
    }

    // --- [RELEASE]

    public void Dispose() {
        lock (_gate) {
            toSeq(_instances.Select(static entry => (IDisposable)entry.Value)
                .Concat(_scratch.Values.Select(static held => held.Buffer))
                .Concat(_languages.Values.SelectMany(static held => held.IsValueCreated ? Seq<IDisposable>(held.Value) : [])))
                .Iter(static held => held.Dispose());
            _clones.Dispose();
            _fallbacks.Clear();
            _languages.Clear();
            _instances.Clear();
            _scratch.Dispose();
        }
    }
}
