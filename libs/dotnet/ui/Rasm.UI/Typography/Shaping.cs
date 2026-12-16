using System.Collections.Concurrent;
using System.Globalization;
using System.Runtime.CompilerServices;
using BitFaster.Caching.Lru;
using HarfBuzzSharp;
using ICU4N.Text;
using Rasm.UI.Rendering;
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
    private static readonly FrozenDictionary<Tag, Func<TextStyle, SKFontVariationAxis, float>> s_derived = new System.Collections.Generic.Dictionary<Tag, Func<TextStyle, SKFontVariationAxis, float>> {
        [Tag.Parse("wght")] = static (style, _) => style.FontWeight,
        [Tag.Parse("wdth")] = static (style, _) => s_widthPercents[int.Clamp((int)style.FontWidth - 1, 0, s_widthPercents.Length - 1)],
        [Tag.Parse("ital")] = static (style, axis) => style.FontItalic ? axis.Max : axis.Min,
        [Tag.Parse("slnt")] = static (style, axis) => style.FontItalic ? axis.Min : axis.Default,
        [Tag.Parse("opsz")] = static (style, _) => style.FontSize,
    }.ToFrozenDictionary();

    private readonly Lock _gate = new();
    private readonly ConditionalWeakTable<SKTypeface, Instanced> _instances = [];
    private readonly WeakValueDictionary<(nint Typeface, Seq<SKFontVariationPositionCoordinate> Position, int Palette, Seq<SKFontPaletteOverride> Overrides), SKTypeface> _clones = [];
    private readonly ThreadLocal<(HarfBuzzSharp.Buffer Buffer, Func<CultureInfo, BreakIterator> Breaks)> _scratch =
        new(static () => (new HarfBuzzSharp.Buffer(), memo<CultureInfo, BreakIterator>(BreakIterator.GetLineInstance)), trackAllValues: true);
    private readonly FastConcurrentLru<(string Family, int Weight, SKFontStyleWidth Width, bool Italic, string Tag, int Point), Lazy<Option<SKTypeface>>> _fallbacks = new(4096);
    private readonly ConcurrentDictionary<CultureInfo, Language> _languages = new();
    private readonly Seq<SKTypeface> _embedded;

    public Shaping(Seq<SKTypeface> embedded = default) {
        _embedded = embedded;
        Mapper = new FontMapping(this);
    }

    internal FontMapper Mapper { get; }

    internal HarfBuzzSharp.Buffer Buffer => _scratch.Value.Buffer;

    internal BreakIterator LineBreaks(CultureInfo culture) => _scratch.Value.Breaks(culture);

    public Seq<int> LineBreaks(string text, CultureInfo culture) {
        BreakIterator iterator = LineBreaks(culture);
        iterator.SetText(text);
        return toSeq(SuperEnumerable.Generate(iterator.First(), _ => iterator.Next()).TakeWhile(static next => next != BreakIterator.Done)).Strict();
    }

    internal Language LanguageOf(CultureInfo culture) {
        using Lock.Scope locked = _gate.EnterScope();
        return _languages.TryGetValue(culture, out Language? held) ? held : _languages[culture] = new Language(culture.IetfLanguageTag);
    }

    // --- [TYPEFACES]

    internal Option<SKTypeface> Matching(string family, SKFontStyleWeight weight, SKFontStyleWidth width, SKFontStyleSlant slant)
        => Optional(_embedded
                .Filter(face => string.Equals(face.FamilyName, family, StringComparison.OrdinalIgnoreCase))
                .MinBy(face => (face.IsItalic != (slant is not SKFontStyleSlant.Upright), Math.Abs(face.FontWeight - (int)weight), Math.Abs(face.FontWidth - (int)width))))
            || new SKFontStyle(weight, width, slant).Using(style => Optional(SKFontManager.Default.MatchFamily(family, style)));

    internal Option<SKTypeface> Covering(TextStyle style, string tag, int point)
        => _fallbacks.GetOrAdd((style.FontFamily, style.FontWeight, style.FontWidth, style.FontItalic, tag, point), static (key, held) => new Lazy<Option<SKTypeface>>(() =>
            Optional(SKFontManager.Default.MatchCharacter(key.Family, key.Weight, (int)key.Width, Slant(held), [key.Tag], key.Point))), style).Value;

    internal Font HarfBuzzFont(SKTypeface typeface) => Held(typeface).Font.Value;

    private Instanced Held(SKTypeface typeface) => _instances.GetOrAdd(typeface, static face => new Instanced(face, None));

    private static SKFontStyleSlant Slant(TextStyle style) => style.FontItalic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright;

    internal SKTypeface Instance(SKTypeface based, TextStyle style) {
        Instanced origin = Held(based);
        Seq<SKFontVariationPositionCoordinate> position = origin.Axes.Map(axis => {
            Tag tag = (uint)axis.Tag;
            return new SKFontVariationPositionCoordinate {
                Axis = axis.Tag,
                Value = float.Clamp((style.Variations.Find(tag) || Optional(System.Collections.Generic.CollectionExtensions.GetValueOrDefault(s_derived, tag)).Map(derive => derive(style, axis)) || origin.Position.Find(at => at.Axis == axis.Tag).Map(static at => at.Value)).IfNone(axis.Default), axis.Min, axis.Max),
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
        private readonly Lock _gate = new();
        private readonly ConcurrentDictionary<(string Family, int Weight, SKFontStyleWidth Width, bool Italic, bool IgnoreVariants), SKTypeface> _mapped = new();

        private SKTypeface Resolve(TextStyle style, bool ignoreFontVariants)
            => shaping.Matching(style.FontFamily, (SKFontStyleWeight)style.FontWeight, style.FontWidth, Slant(style)).IfNone(() => base.TypefaceFromStyle(style, ignoreFontVariants));

        public override SKTypeface TypefaceFromStyle(IStyle style, bool ignoreFontVariants) {
            TextStyle stated = (TextStyle)style;
            (string Family, int Weight, SKFontStyleWidth Width, bool Italic, bool IgnoreVariants) key = (stated.FontFamily, stated.FontWeight, stated.FontWidth, stated.FontItalic, ignoreFontVariants);
            using Lock.Scope locked = _gate.EnterScope();
            return stated.Fallback.IfNone(() => _mapped.TryGetValue(key, out SKTypeface? held) ? held : _mapped[key] = Resolve(stated, ignoreFontVariants));
        }
    }

    private sealed class Instanced : IDisposable {
        private readonly Option<SKTypeface> _clone;
        private readonly bool _ownsFace;
        private readonly Lazy<Face> _face;

        internal Instanced(SKTypeface typeface, Option<Instanced> origin) {
            _ownsFace = origin.IsNone;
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
        }

        internal Seq<SKFontVariationPositionCoordinate> Position { get; }
        internal Seq<SKFontVariationAxis> Axes { get; }
        internal Lazy<Font> Font { get; }
        internal Lazy<int> DarkPalette { get; }

        public void Dispose()
            => ((Font.IsValueCreated ? Seq<IDisposable>(Font.Value) : []) + (_ownsFace && _face.IsValueCreated ? Seq<IDisposable>(_face.Value) : []) + _clone.ToSeq().Map(static IDisposable (held) => held))
                .Iter(static held => held.Dispose());
    }

    // --- [RELEASE]

    public void Dispose() {
        lock (_gate) {
            toSeq(_instances.Select(static entry => (IDisposable)entry.Value).Concat(_scratch.Values.Select(static held => held.Buffer)).Concat(_languages.Values)).Strict().Iter(static held => held.Dispose());
            _clones.Dispose();
            _languages.Clear();
            _instances.Clear();
            _scratch.Dispose();
        }
    }
}
