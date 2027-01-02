using System.Collections.Concurrent;
using System.Globalization;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using HarfBuzzSharp;
using Singulink.Collections;
using SkiaSharp;
using SkiaSharp.HarfBuzz;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class FontCatalog(Seq<SKTypeface> embedded = default, SKFontManager? manager = null, int familyCapacity = 512, int fallbackCapacity = 4096) : IDisposable {
    private sealed class Instanced : IDisposable {
        private readonly bool _ownsFace;
        private readonly Lazy<Face> _face;
        private readonly Lazy<(int Count, int Light, int Dark)> _palettes;

        internal Seq<SKFontVariationPositionCoordinate> Position { get; }
        internal Seq<SKFontVariationAxis> Axes { get; }
        internal ThreadLocal<OpenTypeFont> Fonts { get; }

        internal Instanced(SKTypeface typeface, Option<Instanced> origin) {
            (_ownsFace, Position, Axes) = (origin.IsNone, toSeq(typeface.VariationDesignPosition).Strict(), toSeq(typeface.VariationDesignParameters).Strict());
            _face = origin.Map(static held => held._face).IfNone(() => new(() => {
                using Blob blob = Optional(typeface.OpenStream(out int index)).Map(static stream => stream.ToHarfBuzzBlob()).IfNone(Blob.Empty);
                Face face = new OpenTypeFace(blob, index);
                face.MakeImmutable();
                return face;
            }));
            Fonts = new(() => {
                OpenTypeFont font = new(_face.Value);
                font.SetScale(font.Scale, font.Scale);
                font.SetVariations([.. Position.Map(static at => new Variation { Tag = (uint)at.Axis, Value = at.Value })]);
                return font;
            }, trackAllValues: true);
            _palettes = origin.Map(static held => held._palettes).IfNone(() => new(() => {
                int count = _face.Value.PaletteCount;
                return (count, First(OpenTypeColorPaletteFlags.UsableWithLightBackground), First(OpenTypeColorPaletteFlags.UsableWithDarkBackground));

                int First(OpenTypeColorPaletteFlags flags) => Range(0, count).Find(index => _face.Value.GetPaletteFlags(index).HasFlag(flags)).IfNone(0);
            }));
        }

        internal int Palette(FontPalette requested) => requested.Index.Filter(index => index is 0 || (index > 0 && index < _palettes.Value.Count))
            .IfNone(() => requested.Dark ? _palettes.Value.Dark : _palettes.Value.Light);

        public void Dispose() {
            foreach (Font font in Fonts.Values)
                font.Dispose();
            Fonts.Dispose();
            if (_ownsFace && _face.IsValueCreated)
                _face.Value.Dispose();
        }
    }

    private sealed class OpenTypeFace(Blob blob, int index) : Face(blob, index) {
        protected override void Dispose(bool disposing) => base.Dispose(disposing: true);
    }

    internal sealed class OpenTypeFont(Face face) : Font(face) {
        private (float Size, SKFontMetrics Metrics) _measured;
        internal int Scale { get; } = face.UnitsPerEm << 6;
        internal bool HasColorBitmaps { get; } = face.HasColorPng;

        internal SKFontMetrics Metrics(SKTypeface typeface, float size) {
            if (_measured.Size.CompareTo(size) is 0)
                return _measured.Metrics;
            using SKFont font = TextRuns.FontAt(typeface, size);
            return (_measured = (size, font.Metrics)).Metrics;
        }

        protected override void Dispose(bool disposing) => base.Dispose(disposing: true);
    }

    private sealed class ShapeBuffer : HarfBuzzSharp.Buffer {
        protected override void Dispose(bool disposing) => base.Dispose(disposing: true);
    }

    internal readonly ref struct Scope(ReaderWriterLockSlim lifetime) : IDisposable {
        public void Dispose() => lifetime.ExitReadLock();
    }

    private static readonly ParagraphStyle s_plain = new();
    private static readonly float[] s_widthPercents = [50f, 62.5f, 75f, 87.5f, 100f, 112.5f, 125f, 150f, 200f];

    private static readonly HashMap<Tag, Func<ResolvedStyle, SKFontVariationAxis, float>> s_derived = [
        (Tag.Parse("wght"), static (style, _) => (float)style.Weight),
        (Tag.Parse("wdth"), static (style, _) => s_widthPercents[int.Clamp((int)style.Width - 1, 0, s_widthPercents.Length - 1)]),
        (Tag.Parse("ital"), static (style, axis) => style.Slant is SKFontStyleSlant.Italic ? axis.Max : axis.Min),
        (Tag.Parse("slnt"), static (style, axis) => style.Slant is SKFontStyleSlant.Upright ? axis.Default : axis.Min < 0f ? axis.Min : axis.Max),
        (Tag.Parse("opsz"), static (style, _) => style.FontSize),
    ];

    private readonly Seq<SKTypeface> _embedded = embedded.Strict();
    private readonly ReaderWriterLockSlim _lifetime = new(LockRecursionPolicy.SupportsRecursion);
    private readonly Lock _cloneGate = new();

    private readonly ICache<(string? Family, SKFontStyleWeight Weight, SKFontStyleWidth Width, SKFontStyleSlant Slant), Option<SKTypeface>> _mapped =
        new ConcurrentLruBuilder<(string?, SKFontStyleWeight, SKFontStyleWidth, SKFontStyleSlant), Option<SKTypeface>>()
            .WithCapacity(familyCapacity).WithAtomicGetOrAdd().Build();

    private readonly ConditionalWeakTable<SKTypeface, Lazy<Instanced>> _instances = [];

    private readonly WeakValueDictionary<(Instanced, Seq<SKFontVariationPositionCoordinate>, int, HashMap<ushort, SKColor>), SKTypeface> _clones = [];

    private readonly WeakValueDictionary<(Seq<TextRun> Runs, TextStyle TextStyle, CultureInfo Culture, ParagraphStyle Style), Paragraph> _paragraphs = [];
    private readonly ThreadLocal<ShapeBuffer> _buffers = new(static () => new ShapeBuffer(), trackAllValues: true);

    private readonly ICache<(string Family, SKFontStyleWeight Weight, SKFontStyleWidth Width, SKFontStyleSlant Slant, string Tag, int Point), Option<SKTypeface>> _fallbacks =
        new ConcurrentLruBuilder<(string, SKFontStyleWeight, SKFontStyleWidth, SKFontStyleSlant, string, int), Option<SKTypeface>>()
            .WithCapacity(fallbackCapacity).WithAtomicGetOrAdd().Build();

    private readonly ConcurrentDictionary<string, Lazy<Language>> _languages = new(StringComparer.OrdinalIgnoreCase);
    private bool _disposed;

    public SKFontManager Manager { get; } = manager ?? SKFontManager.Default;
    internal HarfBuzzSharp.Buffer Buffer => _buffers.Value!;

    public TextLayout Layout(Seq<TextRun> runs, TextStyle textStyle, CultureInfo culture, ParagraphStyle? style = null, float width = float.PositiveInfinity) {
        using Scope scope = Borrow();
        (Seq<TextRun> Runs, TextStyle TextStyle, CultureInfo Culture, ParagraphStyle Style) written = (runs.Strict(), textStyle, culture, style ?? s_plain);
        return (_paragraphs.TryGetValue(written, out Paragraph? kept) ? kept : _paragraphs[written] = new(this, written.Runs, textStyle, culture, written.Style)).At(width);
    }

    // --- [TYPEFACES]

    public SKFont Font(TextStyle textStyle) {
        using Scope scope = Borrow();
        ResolvedStyle style = new(textStyle);
        return TextRuns.FontAt(Typeface(style), style.FontSize);
    }

    public Option<SKTypeface> Match(string? family, SKFontStyleWeight weight, SKFontStyleWidth width, SKFontStyleSlant slant) {
        using Scope scope = Borrow();
        return _mapped.GetOrAdd((family, weight, width, slant), key => {
            if (_embedded.Filter(face => string.Equals(face.FamilyName, key.Family, StringComparison.OrdinalIgnoreCase))
                .AsEnumerable().MinBy(face => (face.FontSlant != key.Slant, (face.FontSlant is SKFontStyleSlant.Upright) != (key.Slant is SKFontStyleSlant.Upright),
                    int.Abs(face.FontWeight - (int)key.Weight), int.Abs(face.FontWidth - (int)key.Width))) is { } matched)
                return matched;
            using SKFontStyle style = new(key.Weight, key.Width, key.Slant);
            return Optional(Manager.MatchFamily(key.Family, style));
        });
    }

    internal Language LanguageOf(CultureInfo culture) => _languages.GetOrAdd(culture.IetfLanguageTag, static tag => new Lazy<Language>(() => new Language(tag))).Value;

    internal SKTypeface Typeface(ResolvedStyle style)
        => Instance((Match(style.FontFamily, style.Weight, style.Width, style.Slant)
            || Match(family: null, style.Weight, style.Width, style.Slant)).IfNone(static () => SKTypeface.Default), style);

    internal Option<SKTypeface> Covering(ResolvedStyle style, string tag, int point)
        => _fallbacks.GetOrAdd((style.FontFamily, style.Weight, style.Width, style.Slant, tag, point), key => {
            using SKFontStyle matched = new(key.Weight, key.Width, key.Slant);
            return Optional(Manager.MatchCharacter(key.Family, matched, [key.Tag], key.Point));
        });

    internal OpenTypeFont HarfBuzzFont(SKTypeface typeface) => Held(typeface).Value.Fonts.Value!;

    internal SKTypeface Instance(SKTypeface based, ResolvedStyle style) {
        Instanced origin = Held(based).Value;
        Seq<SKFontVariationPositionCoordinate> position = origin.Axes.Map(axis => {
            Tag tag = (uint)axis.Tag;
            return new SKFontVariationPositionCoordinate {
                Axis = axis.Tag,
                Value = float.Clamp((style.Stated.Variations.Find(tag) || s_derived.Find(tag).Map(derive => derive(style, axis))
                    || origin.Position.Find(at => at.Axis == axis.Tag).Map(static at => at.Value)).IfNone(axis.Default), axis.Min, axis.Max),
            };
        }).Strict();
        int palette = origin.Palette(style.Palette);
        if (position == origin.Position && palette is 0 && style.Palette.Colors.IsEmpty)
            return based;
        lock (_cloneGate) {
            (Instanced, Seq<SKFontVariationPositionCoordinate>, int, HashMap<ushort, SKColor>) key = (origin, position, palette, style.Palette.Colors);
            return _clones.TryGetValue(key, out SKTypeface? kept) ? kept
                : Optional(based.Clone(new SKFontArguments {
                    VariationDesignPosition = [.. position],
                    PaletteIndex = palette,
                    PaletteOverrides = [.. style.Palette.Colors.AsIterable().Select(static entry => new SKFontPaletteOverride { Index = entry.Key, Color = (uint)entry.Value })],
                }))
                    .Filter(clone => !ReferenceEquals(clone, based))
                    .Map(clone => {
                        _ = Held(clone, origin);
                        return _clones[key] = clone;
                    }).IfNone(based);
        }
    }

    private Lazy<Instanced> Held(SKTypeface typeface, Option<Instanced> origin = default)
        => _instances.GetOrAdd(typeface, static (face, source) => new Lazy<Instanced>(() => new Instanced(face, source)), origin);

    // --- [LIFECYCLE]

    internal Scope Borrow() {
        _lifetime.EnterReadLock();
        if (!_disposed)
            return new Scope(_lifetime);
        _lifetime.ExitReadLock();
        throw new ObjectDisposedException(nameof(FontCatalog));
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
            foreach (Lazy<Instanced> instance in _instances.Select(static entry => entry.Value))
                if (instance.IsValueCreated)
                    instance.Value.Dispose();
            foreach (ShapeBuffer buffer in _buffers.Values)
                buffer.Dispose();
            _paragraphs.Dispose();
            _clones.Dispose();
            _fallbacks.Clear();
            _mapped.Clear();
            foreach (Lazy<Language> language in _languages.Values)
                if (language.IsValueCreated)
                    language.Value.Dispose();
            _languages.Clear();
            _instances.Clear();
            _buffers.Dispose();
        } finally {
            _lifetime.ExitWriteLock();
        }
    }
}
