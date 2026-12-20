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
using Topten.RichTextKit;

namespace Rasm.Skia.Typography;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TextMetrics(SKSize Advance, SKRect InkBounds, Seq<float> Baselines) {
    public Seq<(int Ordinal, SKRect Box)> Runs { get; init; }
}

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

    private readonly Seq<SKTypeface> _embedded = embedded.Strict();
    private readonly ReaderWriterLockSlim _lifetime = new(LockRecursionPolicy.SupportsRecursion);
    private readonly Lock _cloneGate = new();
    private readonly ICache<(string? Family, SKFontStyleWeight Weight, SKFontStyleWidth Width, SKFontStyleSlant Slant), Option<SKTypeface>> _mapped =
        new ConcurrentLruBuilder<(string?, SKFontStyleWeight, SKFontStyleWidth, SKFontStyleSlant), Option<SKTypeface>>()
            .WithCapacity(512).WithAtomicGetOrAdd().Build();
    private readonly ConditionalWeakTable<SKTypeface, Instanced> _instances = [];
    private readonly WeakValueDictionary<(Instanced Origin, Seq<SKFontVariationPositionCoordinate> Position, int Palette, Seq<SKFontPaletteOverride> Overrides), SKTypeface> _clones =
        [];
    private readonly ThreadLocal<Scratch> _scratch = new(static () => new Scratch(), trackAllValues: true);
    private readonly ICache<(string Family, int Weight, SKFontStyleWidth Width, SKFontStyleSlant Slant, string Tag, int Point), Option<SKTypeface>> _fallbacks =
        new ConcurrentLruBuilder<(string, int, SKFontStyleWidth, SKFontStyleSlant, string, int), Option<SKTypeface>>()
            .WithCapacity(4096).WithAtomicGetOrAdd().Build();
    private readonly ConcurrentDictionary<string, Lazy<Language>> _languages = new(StringComparer.OrdinalIgnoreCase);
    private bool _disposed;

    internal SKFontManager FontManager => fonts ?? SKFontManager.Default;

    internal HarfBuzzSharp.Buffer Buffer => _scratch.Value!.Buffer;

    public Seq<int> LineBreaks(string text, CultureInfo culture) => Boundaries(text, culture, line: true);

    public Seq<int> WordBreaks(string text, CultureInfo culture) => Boundaries(text, culture, line: false);

    private Seq<int> Boundaries(string text, CultureInfo culture, bool line) {
        using Scope scope = Borrow();
        return Breaks(_scratch.Value!.Iterator(culture, line), text);
    }

    public static Seq<int> GraphemeBreaks(ReadOnlySpan<char> text) {
        List<int> breaks = [0];
        foreach (System.Range grapheme in Unicode.EnumerateGraphemeClusters(text))
            breaks.Add(grapheme.End.GetOffset(text.Length));
        return toSeq(breaks).Strict();
    }

    internal static Seq<int> Breaks(BreakIterator iterator, string text) {
        iterator.SetText(text);
        try {
            List<int> stops = [];
            for (int boundary = iterator.First(); boundary != BreakIterator.Done; boundary = iterator.Next())
                stops.Add(boundary);
            return toSeq(stops).Strict();
        } finally {
            iterator.SetText("");
        }
    }

    public float Width(string text, TextFace face, float size, CultureInfo culture)
        => Set([(text, TextFace.Empty)], face, size, culture).Size.Width;

    public TextMetrics Measure(string text, TextFace face, float size, CultureInfo culture, Option<float> lineWidth = default)
        => Measure([(text, TextFace.Empty)], face, size, culture, lineWidth);

    public TextMetrics Measure(Seq<(string Text, TextFace Face)> runs, TextFace face, float size, CultureInfo culture, Option<float> lineWidth = default)
        => MetricsOf(Set(runs, face, size, culture, lineWidth));

    public (TextMetrics Metrics, Action<SKCanvas, Func<int, SKPaint>> Draw) Layout(
        Seq<(string Text, TextFace Face)> runs, TextFace face, float size, CultureInfo culture, Option<float> lineWidth = default) {
        Typeset set = Set(runs, face, size, culture, lineWidth);
        return (MetricsOf(set), GlyphGeometry.Drawing(set.Glyphs));
    }

    private static TextMetrics MetricsOf(Typeset set)
        => new(set.Size, set.InkBounds, set.Lines.Map(static line => line.Baseline).Strict()) {
            Runs = (from line in set.Lines
                    from held in line.Runs
                    where held.Run.Kind is RunKind.Normal
                    select (held.Run.Style.Ordinal.IfNone(0), line.Box(held))).Strict(),
        };

    private Typeset Set(Seq<(string Text, TextFace Face)> runs, TextFace face, float size, CultureInfo culture, Option<float> lineWidth = default) {
        using Scope scope = Borrow();
        TextStyle style = Typesetting.Face(this, face, size, 0f);
        Seq<(string Text, TextStyle Style)> faces = runs.Map((run, index) => (run.Text,
            (ReferenceEquals(run.Face, TextFace.Empty) ? style : Typesetting.Face(this, face.Combine(run.Face), size, 0f)) with { Ordinal = index })).Strict();
        Paragraph paragraph = new(new Passage(this, culture, style, faces, TextAlignment.Auto, None, None, Fraction.MaxValue));
        return lineWidth.Map(paragraph.At).IfNone(() => paragraph.Natural);
    }

    internal Language LanguageOf(CultureInfo culture) => _languages.GetOrAdd(culture.IetfLanguageTag, static tag => new Lazy<Language>(() => new Language(tag))).Value;

    // --- [TYPEFACES]

    internal SKTypeface Typeface(TextStyle style)
        => (Matching(style.FontFamily, (SKFontStyleWeight)style.FontWeight, style.FontWidth, style.Slant)
            || Matching(family: null, (SKFontStyleWeight)style.FontWeight, style.FontWidth, style.Slant)).IfNone(static () => SKTypeface.Default);

    internal Option<SKTypeface> Matching(string? family, SKFontStyleWeight weight, SKFontStyleWidth width, SKFontStyleSlant slant) {
        using Scope scope = Borrow();
        return _mapped.GetOrAdd((family, weight, width, slant), key => {
            if (_embedded.Filter(face => string.Equals(face.FamilyName, key.Family, StringComparison.OrdinalIgnoreCase))
                .AsEnumerable().MinBy(face => (face.IsItalic != (key.Slant is not SKFontStyleSlant.Upright),
                    int.Abs(face.FontWeight - (int)key.Weight), int.Abs(face.FontWidth - (int)key.Width))) is { } matched)
                return matched;
            using SKFontStyle style = new(key.Weight, key.Width, key.Slant);
            return Optional(FontManager.MatchFamily(key.Family, style));
        });
    }

    internal Option<SKTypeface> Covering(TextStyle style, string tag, int point)
        => _fallbacks.GetOrAdd((style.FontFamily, style.FontWeight, style.FontWidth, style.Slant, tag, point), key => {
            using SKFontStyle matched = new((SKFontStyleWeight)key.Weight, key.Width, key.Slant);
            return Optional(FontManager.MatchCharacter(key.Family, matched, [key.Tag], key.Point));
        });

    internal Font HarfBuzzFont(SKTypeface typeface) => Held(typeface).Font.Value;

    internal bool HasColorBitmaps(SKTypeface typeface) => Held(typeface).HasColorBitmaps.Value;

    private Instanced Held(SKTypeface typeface) => _instances.GetOrAdd(typeface, static face => new Instanced(face, None));

    internal SKTypeface Instance(SKTypeface based, TextStyle style) {
        using Scope scope = Borrow();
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
        if (position == origin.Position && palette is 0 && style.Palette.IsEmpty)
            return based;
        lock (_cloneGate) {
            (Instanced, Seq<SKFontVariationPositionCoordinate>, int, Seq<SKFontPaletteOverride>) key = (origin, position, palette, style.Palette);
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

    private sealed class Scratch : IDisposable {
        private (CultureInfo Culture, BreakIterator Iterator)? _line;
        private (CultureInfo Culture, BreakIterator Iterator)? _word;
        private ShapeBuffer? _buffer;
        internal ShapeBuffer Buffer => _buffer ??= new();

        internal BreakIterator Iterator(CultureInfo culture, bool line) {
            ref (CultureInfo Culture, BreakIterator Iterator)? slot = ref (line ? ref _line : ref _word);
            return slot is { } held && held.Culture.Equals(culture) ? held.Iterator
                : (slot = (culture, line ? BreakIterator.GetLineInstance(culture) : BreakIterator.GetWordInstance(culture))).Value.Iterator;
        }

        public void Dispose() => _buffer?.Dispose();
    }

    private sealed class Instanced : IDisposable {
        private readonly bool _ownsFace;
        private readonly Lazy<Face> _face;

        internal Instanced(SKTypeface typeface, Option<Instanced> origin) {
            (_ownsFace, Position, Axes) = (origin.IsNone, toSeq(typeface.VariationDesignPosition).Strict(), toSeq(typeface.VariationDesignParameters).Strict());
            _face = origin.Map(static held => held._face).IfNone(() => new(() => {
                using Blob blob = Optional(typeface.OpenStream(out int index)).Map(static stream => stream.ToHarfBuzzBlob()).IfNone(Blob.Empty);
                Face face = new OpenTypeFace(blob, index);
                face.MakeImmutable();
                return face;
            }));
            Font = new(() => {
                Font font = new OpenTypeFont(_face.Value);
                font.SetVariations([.. Position.Map(static at => new Variation { Tag = (uint)at.Axis, Value = at.Value })]);
                return font;
            });
            DarkPalette = new(() => Range(0, _face.Value.PaletteCount)
                .Find(index => _face.Value.GetPaletteFlags(index).HasFlag(OpenTypeColorPaletteFlags.UsableWithDarkBackground)).IfNone(0));
            HasColorBitmaps = new(() => _face.Value.HasColorPng);
        }

        internal Seq<SKFontVariationPositionCoordinate> Position { get; }
        internal Seq<SKFontVariationAxis> Axes { get; }
        internal Lazy<Font> Font { get; }
        internal Lazy<int> DarkPalette { get; }
        internal Lazy<bool> HasColorBitmaps { get; }

        public void Dispose() {
            if (Font.IsValueCreated)
                Font.Value.Dispose();
            if (_ownsFace && _face.IsValueCreated)
                _face.Value.Dispose();
        }
    }

    // --- [RELEASE]

    private sealed class OpenTypeFace(Blob blob, int index) : Face(blob, index) {
        protected override void Dispose(bool disposing) => base.Dispose(disposing: true);
    }

    private sealed class OpenTypeFont(Face face) : Font(face) {
        protected override void Dispose(bool disposing) => base.Dispose(disposing: true);
    }

    private sealed class ShapeBuffer : HarfBuzzSharp.Buffer {
        protected override void Dispose(bool disposing) => base.Dispose(disposing: true);
    }

    internal readonly ref struct Scope(ReaderWriterLockSlim lifetime) : IDisposable {
        public void Dispose() => lifetime.ExitReadLock();
    }

    internal Scope Borrow() {
        _lifetime.EnterReadLock();
        if (!_disposed)
            return new Scope(_lifetime);
        _lifetime.ExitReadLock();
        throw new ObjectDisposedException(nameof(Shaping));
    }

    internal T Read<T>(Lazy<T> value) {
        using Scope scope = Borrow();
        return value.Value;
    }

    public void Dispose() {
        _lifetime.EnterWriteLock();
        try {
            if (_disposed)
                return;
            _disposed = true;
            foreach (Instanced instance in _instances.Select(static entry => entry.Value))
                instance.Dispose();
            foreach (Scratch scratch in _scratch.Values)
                scratch.Dispose();
            _clones.Dispose();
            _fallbacks.Clear();
            _mapped.Clear();
            _languages.Clear();
            _instances.Clear();
            _scratch.Dispose();
        } finally {
            _lifetime.ExitWriteLock();
        }
    }
}
