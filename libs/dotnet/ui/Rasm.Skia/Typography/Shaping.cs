using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using HarfBuzzSharp;
using ICU4N.Text;
using Meziantou.Framework;
using Rasm.Skia.Editing.Values;
using Singulink.Collections;
using SkiaSharp;
using SkiaSharp.HarfBuzz;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.Skia.Typography;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TextMetrics(SKSize Advance, SKRect InkBounds, Seq<float> Baselines);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Shaping(Seq<SKTypeface> embedded = default, SKFontManager? fonts = null) : IDisposable {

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
    private readonly ICache<(string Family, SKFontStyleWeight Weight, SKFontStyleWidth Width, SKFontStyleSlant Slant), Option<SKTypeface>> _mapped =
        new ConcurrentLruBuilder<(string, SKFontStyleWeight, SKFontStyleWidth, SKFontStyleSlant), Option<SKTypeface>>()
            .WithCapacity(512).WithAtomicGetOrAdd().Build();
    private readonly ConditionalWeakTable<SKTypeface, Instanced> _instances = [];
    private readonly WeakValueDictionary<(nint Typeface, Seq<SKFontVariationPositionCoordinate> Position, int Palette, Seq<SKFontPaletteOverride> Overrides), SKTypeface> _clones =
        [];
    private readonly ThreadLocal<Scratch> _scratch = new(static () => new Scratch(), trackAllValues: true);
    private readonly ICache<(string Family, int Weight, SKFontStyleWidth Width, bool Italic, string Tag, int Point), Option<SKTypeface>> _fallbacks =
        new ConcurrentLruBuilder<(string, int, SKFontStyleWidth, bool, string, int), Option<SKTypeface>>()
            .WithCapacity(4096).WithAtomicGetOrAdd().Build();
    private readonly ConcurrentDictionary<CultureInfo, Lazy<Language>> _languages = new();

    internal SKFontManager FontManager => fonts ?? SKFontManager.Default;

    internal HarfBuzzSharp.Buffer Buffer => _scratch.Value!.Buffer;

    public Seq<int> LineBreaks(string text, CultureInfo culture) => Breaks(_scratch.Value!.Line(culture), text);

    public Seq<int> WordBreaks(string text, CultureInfo culture) => Breaks(_scratch.Value!.Word(culture), text);

    public static Seq<int> GraphemeBreaks(ReadOnlySpan<char> text) {
        List<int> breaks = [0];
        foreach (System.Range grapheme in Unicode.EnumerateGraphemeClusters(text))
            breaks.Add(grapheme.End.GetOffset(text.Length));

        return toSeq(breaks).Strict();
    }

    internal static Seq<int> Breaks(BreakIterator iterator, string text) {
        iterator.SetText(text);
        try {
            return toSeq(SuperEnumerable.Generate(iterator.First(), _ => iterator.Next()).TakeWhile(static next => next != BreakIterator.Done)).Strict();
        } finally {
            iterator.SetText("");
        }
    }

    public float Width(string text, string family, float size, SKFontStyleWeight weight, CultureInfo culture)
        => Width(text, new TextFace { Family = family, Weight = weight }, size, culture);

    public float Width(string text, TextFace face, float size, CultureInfo culture)
        => Set([(text, TextFace.Empty)], face, size, culture).Size.Width;

    public TextMetrics Measure(string text, TextFace face, float size, CultureInfo culture, Option<float> lineWidth = default)
        => Measure([(text, TextFace.Empty)], face, size, culture, lineWidth);

    public TextMetrics Measure(Seq<(string Text, TextFace Face)> runs, TextFace face, float size, CultureInfo culture, Option<float> lineWidth = default) {
        Typeset set = Set(runs, face, size, culture, lineWidth);
        return new(set.Size, set.InkBounds, set.Lines.Map(static line => line.Y + line.Metrics.Baseline).Strict());
    }

    private Typeset Set(Seq<(string Text, TextFace Face)> runs, TextFace face, float size, CultureInfo culture, Option<float> lineWidth = default) {
        TextStyle style = Typesetting.Face(this, face, size, 0f);
        Paragraph paragraph = new(new Passage(this, culture, style, runs.Map(run => (run.Text,
            ReferenceEquals(run.Face, TextFace.Empty) ? style : Typesetting.Face(this, face.Combine(run.Face), size, 0f))).Strict(),
            TextAlignment.Auto, None, None, Fraction.MaxValue));
        return lineWidth.Map(paragraph.At).IfNone(() => paragraph.Natural);
    }

    internal Language LanguageOf(CultureInfo culture) => _languages.GetOrAdd(culture, static key => new Lazy<Language>(() => new Language(key.IetfLanguageTag))).Value;

    // --- [TYPEFACES]

    internal SKTypeface Typeface(string family, SKFontStyleWeight weight, SKFontStyleWidth width, bool italic)
        => Matching(family, weight, width, Slant(italic)).IfNone(() => DefaultFace(weight, width, Slant(italic)));

    internal SKTypeface Typeface(TextStyle style)
        => style.Fallback.IfNone(() => Typeface(style.FontFamily, (SKFontStyleWeight)style.FontWeight, style.FontWidth, style.FontItalic));

    internal Option<SKTypeface> Matching(string family, SKFontStyleWeight weight, SKFontStyleWidth width, SKFontStyleSlant slant)
        => _mapped.GetOrAdd((family, weight, width, slant), key => embedded
            .Filter(face => string.Equals(face.FamilyName, key.Family, StringComparison.OrdinalIgnoreCase))
            .AsEnumerable().MinBy(face => (face.IsItalic != (key.Slant is not SKFontStyleSlant.Upright),
                int.Abs(face.FontWeight - (int)key.Weight), int.Abs(face.FontWidth - (int)key.Width))) is { } face
                ? Some(face)
                : SystemFace(key.Family, key.Weight, key.Width, key.Slant));

    private Option<SKTypeface> SystemFace(string family, SKFontStyleWeight weight, SKFontStyleWidth width, SKFontStyleSlant slant) {
        using SKFontStyleSet familyStyles = FontManager.GetFontStyles(family);
        using SKFontStyle style = new(weight, width, slant);
        return Optional(familyStyles.CreateTypeface(style));
    }

    private SKTypeface DefaultFace(SKFontStyleWeight weight, SKFontStyleWidth width, SKFontStyleSlant slant) {
        using SKFontStyle style = new(weight, width, slant);
        return FontManager.MatchFamily(familyName: null, style) ?? SKTypeface.Default;
    }

    internal Option<SKTypeface> Covering(TextStyle style, string tag, int point)
        => _fallbacks.GetOrAdd((style.FontFamily, style.FontWeight, style.FontWidth, style.FontItalic, tag, point),
            key => MatchCharacter(key.Family, key.Weight, key.Width, key.Italic, key.Tag, key.Point));

    private Option<SKTypeface> MatchCharacter(string family, int weight, SKFontStyleWidth width, bool italic, string tag, int point) {
        using SKFontStyle style = new((SKFontStyleWeight)weight, width, Slant(italic));
        return Optional(FontManager.MatchCharacter(family, style, [tag], point));
    }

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

    private sealed class Scratch : IDisposable {
        internal HarfBuzzSharp.Buffer Buffer { get; } = new();
        internal Func<CultureInfo, BreakIterator> Line { get; } = memo<CultureInfo, BreakIterator>(BreakIterator.GetLineInstance);
        internal Func<CultureInfo, BreakIterator> Word { get; } = memo<CultureInfo, BreakIterator>(BreakIterator.GetWordInstance);

        public void Dispose() => Buffer.Dispose();
    }

    private sealed class Instanced : IDisposable {
        private readonly Option<SKTypeface> _clone;
        private readonly Lazy<Face> _face;

        internal Instanced(SKTypeface typeface, Option<Instanced> origin) {
            (_clone, Position, Axes) = (origin.Map(_ => typeface), toSeq(typeface.VariationDesignPosition).Strict(),
                toSeq(typeface.VariationDesignParameters).Strict());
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
            if (Font.IsValueCreated)
                Font.Value.Dispose();

            if (_clone.IsNone && _face.IsValueCreated)
                _face.Value.Dispose();

            _clone.Iter(static held => held.Dispose());
        }
    }

    // --- [RELEASE]

    public void Dispose() {
        lock (_gate) {
            toSeq(_instances.Select(static entry => (IDisposable)entry.Value)
                .Concat(_scratch.Values)
                .Concat(_languages.Values.SelectMany(static held => held.IsValueCreated ? Seq<IDisposable>(held.Value) : [])))
                .Iter(static held => held.Dispose());
            _clones.Dispose();
            _fallbacks.Clear();
            _mapped.Clear();
            _languages.Clear();
            _instances.Clear();
            _scratch.Dispose();
        }
    }
}
