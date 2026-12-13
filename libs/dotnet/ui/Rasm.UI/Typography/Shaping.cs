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
    private readonly ConditionalWeakTable<SKTypeface, Tuple<Seq<SKFontVariationPositionCoordinate>, HashMap<Tag, float>, Seq<SKFontVariationAxis>>> _variations = [];
    private readonly WeakValueDictionary<(nint Typeface, Seq<SKFontVariationPositionCoordinate> Position, int Palette, Seq<SKFontPaletteOverride> Overrides), SKTypeface> _clones = [];
    private readonly ConditionalWeakTable<SKTypeface, SKTypeface> _bases = [];
    private readonly ThreadLocal<HarfBuzzSharp.Buffer> _buffers = new(static () => new(), trackAllValues: true);
    private readonly ThreadLocal<Func<CultureInfo, BreakIterator>> _lineBreaks = new(static () => memo<CultureInfo, BreakIterator>(BreakIterator.GetLineInstance));
    private readonly Seq<SKTypeface> _embedded;

    public Shaping(Seq<SKTypeface> embedded = default) {
        _embedded = embedded;
        Mapper = new FontMapping(this);
    }

    internal FontMapper Mapper { get; }

    internal HarfBuzzSharp.Buffer Buffer => Optional(_buffers.Value).IfNone(static () => new());

    internal BreakIterator LineBreaks(CultureInfo culture) => Optional(_lineBreaks.Value).IfNone(BreakIterator.GetLineInstance)(culture);

    // --- [TYPEFACES]

    internal Option<SKTypeface> Matching(string family, SKFontStyleWeight weight, SKFontStyleWidth width, SKFontStyleSlant slant)
        => Optional(_embedded
            .Filter(face => string.Equals(face.FamilyName, family, StringComparison.OrdinalIgnoreCase))
            .MinBy(face => (face.IsItalic != (slant is not SKFontStyleSlant.Upright), Math.Abs(face.FontWeight - (int)weight), Math.Abs(face.FontWidth - (int)width))));

    internal SKTypeface Instance(SKTypeface based, TextStyle style) {
        (Seq<SKFontVariationPositionCoordinate> original, HashMap<Tag, float> current, Seq<SKFontVariationAxis> parameters) = _variations.GetOrAdd(based, static face => {
            Seq<SKFontVariationPositionCoordinate> position = toSeq(face.VariationDesignPosition).Strict();
            return Tuple.Create(position, toHashMap(position.Map(static at => ((Tag)(uint)at.Axis, at.Value))), toSeq(face.VariationDesignParameters).Strict());
        });
        Seq<SKFontVariationPositionCoordinate> position = parameters.Map(axis => (Tag)(uint)axis.Tag switch {
            var tag => new SKFontVariationPositionCoordinate {
                Axis = axis.Tag,
                Value = float.Clamp((style.Variations.Find(tag) || s_derived.Find(tag).Map(derive => derive(style, axis)) || current.Find(tag)).IfNone(axis.Default), axis.Min, axis.Max),
            },
        }).Strict();
        int palette = (style.Dark ? Some(HarfBuzzFace(based)) : None)
            .Bind(static face => Range(0, face.PaletteCount).Find(index => face.GetPaletteFlags(index).HasFlag(OpenTypeColorPaletteFlags.UsableWithDarkBackground))).IfNone(0);
        return position == original && palette is 0 && style.Palette.IsEmpty ? based : Cloned();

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

    private sealed class FontMapping(Shaping shaping) : FontMapper {
        public override SKTypeface TypefaceFromStyle(IStyle style, bool ignoreFontVariants) {
            TextStyle stated = (TextStyle)style;
            return (stated.Fallback || shaping.Matching(stated.FontFamily, (SKFontStyleWeight)stated.FontWeight, stated.FontWidth, stated.FontItalic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright))
                .IfNone(() => base.TypefaceFromStyle(style, ignoreFontVariants));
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
            return new Face(blob, index);
        });
    }

    // --- [RELEASE]

    public void Dispose() {
        lock (_gate) {
            SKTypeface[] held = [.. _bases.Select(static entry => entry.Key)];
            foreach (Font font in _fonts.Select(static entry => entry.Value)) font.Dispose();
            foreach (Face face in _faces.Select(static entry => entry.Value)) face.Dispose();
            foreach (SKTypeface typeface in held) typeface.Dispose();
            _clones.Dispose();
            _bases.Clear();
            _fonts.Clear();
            _faces.Clear();
            _variations.Clear();
            foreach (HarfBuzzSharp.Buffer buffer in _buffers.Values) buffer.Dispose();
            _buffers.Dispose();
            _lineBreaks.Dispose();
        }
    }
}
