using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Text;
using HarfBuzzSharp;
using Meziantou.Framework;
using Rasm.Traversals;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextRun(string Text, [property: Description("Whole style of the run, or none for that of the paragraph")] Option<TextStyle> TextStyle = default) {
    public Option<CultureInfo> Language { get; init; }

    [Description("Number shared by the runs of one link or chip, which a point and a box then answer as one")]
    public Option<int> Group { get; init; }

    public static implicit operator TextRun(string text) => new(text);

    public static implicit operator TextRun((string Text, TextStyle TextStyle) run) => new(run.Text, run.TextStyle);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TextRuns {
    private readonly record struct Glyph(ushort Id, int Cluster, GlyphPosition Position, GlyphFlags Flags = 0);

    private const int TextPresentation = 0xFE0E;
    private const int EmojiPresentation = 0xFE0F;
    private const char EnclosingKeycap = '\u20E3';
    private const string EmojiScript = "und-Zsye";

    private static readonly Feature[] s_separated = [new(Tag.Parse("liga"), 0u), new(Tag.Parse("clig"), 0u)];

    // --- [ITEMIZATION]

    internal static Seq<(int Start, int Length, ResolvedStyle Style, SKTypeface Typeface, byte Level)> Itemize(
        FontCollection fonts, string fullText, Seq<(int Start, int Length, ResolvedStyle Style)> styleRuns, Bidi bidi, CultureInfo culture)
        => (from run in styleRuns
            from face in FaceSegments(fonts, fullText.AsSpan(run.Start, run.Length), run.Style, culture)
            let instance = fonts.Instance(face.Typeface, run.Style)
            let start = run.Start + face.Start
            from piece in bidi.Runs(start, start + face.Length)
            from script in ScriptSegments(fullText, piece.Start, piece.End - piece.Start, run.Style)
            select (script.Start, script.Length, script.Style, instance, piece.Level)).Strict();

    private static Seq<(int Start, int Length, ResolvedStyle Style)> ScriptSegments(string fullText, int start, int length, ResolvedStyle style) {
        if (style.Mask.IsSome || style.Script.IsSome)
            return [(start, length, style)];
        List<(int Start, int Length, ResolvedStyle Style)> scripts = [];
        foreach (UnicodeScriptRun run in Meziantou.Framework.Unicode.EnumerateScriptRuns(fullText.AsSpan(start, length))) {
            ResolvedStyle scripted = style with { Script = Script.Parse(UnicodeScripts.GetIso15924Code(run.Script)) };
            (int first, int end) = (start + run.Index, start + run.Index + run.Length);
            while (first < end) {
                int count = (style.Tab.IsSome ? fullText.AsSpan(first, end - first).IndexOf('\t') : -1) switch { 0 => 1, < 0 => end - first, var before => before };
                scripts.Add((first, count, scripted));
                first += count;
            }
        }

        return toSeq(scripts).Strict();
    }

    private static Seq<(int Start, int Length, SKTypeface Typeface)> FaceSegments(FontCollection fonts, ReadOnlySpan<char> text, ResolvedStyle style, CultureInfo culture) {
        SKTypeface face = fonts.Typeface(style);
        Font primary = fonts.HarfBuzzFont(face);
        if (style.Mask.ToNullable() is { } mask)
            return [(0, text.Length, Fallback(fonts, [mask], style, primary, culture).IfNone(face))];

        if (!text.ContainsAnyExceptInRange('\0', (char)(EnclosingKeycap - 1)) && Covers(primary, text))
            return [(0, text.Length, face)];
        List<(int Start, int Length, SKTypeface Typeface)> clusters = [];
        foreach (System.Range cluster in Meziantou.Framework.Unicode.EnumerateGraphemeClusters(text)) {
            (int start, int length) = cluster.GetOffsetAndLength(text.Length);
            SKTypeface fallback = Fallback(fonts, text.Slice(start, length), style, primary, culture).IfNone(face);
            if (clusters.Count > 0 && ReferenceEquals(clusters[^1].Typeface, fallback))
                clusters[^1] = clusters[^1] with { Length = clusters[^1].Length + length };
            else
                clusters.Add((start, length, fallback));
        }

        return toSeq(clusters).Strict();
    }

    private static bool Holds(ReadOnlySpan<char> text, Func<Rune, bool> matches) {
        foreach (Rune rune in text.EnumerateRunes())
            if (matches(rune))
                return true;
        return false;
    }

    private static bool Covers(Font font, ReadOnlySpan<char> text)
        => !Holds(text, rune => !Rune.IsControl(rune) && !UnicodeProperties.IsDefaultIgnorable(rune.Value) && !font.TryGetGlyph(rune.Value, out uint _));

    private static Option<SKTypeface> Fallback(FontCollection fonts, ReadOnlySpan<char> grapheme, ResolvedStyle style, Font primary, CultureInfo culture) {
        bool nominal = Covers(primary, grapheme);
        List<int> points = [];
        foreach (Rune rune in grapheme.EnumerateRunes())
            points.Add(rune.Value);
        (int Base, int Mark)[] pairs = [.. points.Zip(points.Skip(1))];
        (int Base, int Mark)[] variations = [.. pairs.Where(static pair => UnicodeProperties.HasBinaryProperty(pair.Mark, UnicodeBinaryProperty.VariationSelector))];
        if (nominal && variations.Length > 0 && Exact(primary))
            return None;
        Option<SKTypeface> presentation = (points.Contains(TextPresentation) ? None
            : toSeq(points).Find(static point => UnicodeEmoji.HasEmojiPresentation(point) && !UnicodeEmoji.IsEmojiComponent(point))
                | toSeq(pairs).Find(static pair => pair.Mark is EmojiPresentation or EnclosingKeycap || (Regional(pair.Base) && Regional(pair.Mark))).Map(static pair => pair.Base)
                | toSeq(points).Find(static point => UnicodeEmoji.IsEmojiModifier(point))
                | toSeq(points).Find(static point => UnicodeEmoji.HasEmojiPresentation(point))).Bind(point => fonts.Covering(style, EmojiScript, point));
        if (nominal && variations.Length is 0 && presentation.IsNone)
            return None;

        Seq<SKTypeface> candidates = presentation.ToSeq() + style.Stated.FallbackFamilies.Choose(family =>
            fonts.Match(family, style.Weight, style.Width, style.Slant));
        if (!nominal || variations.Length > 0) {
            string language = style.Language.IfNone(culture).IetfLanguageTag;
            candidates += toSeq(points).Filter(static point => !Rune.IsControl(new Rune(point)) && !UnicodeProperties.IsDefaultIgnorable(point))
                .Choose(point => fonts.Covering(style, language, point));
        }

        Option<SKTypeface> covering = None;
        foreach (SKTypeface face in candidates.AsEnumerable().Distinct()) {
            Font font = fonts.HarfBuzzFont(face);
            if (!Covers(font, grapheme))
                continue;
            if (variations.Length is 0 || Exact(font))
                return Some(face);
            covering |= Some(face);
        }

        return nominal && presentation.IsNone ? None : covering;

        bool Exact(Font font) => System.Array.TrueForAll(variations, pair => font.TryGetVariationGlyph(pair.Base, (uint)pair.Mark, out uint _));
        static bool Regional(int point) => UnicodeProperties.GetGraphemeClusterBreak(point) is UnicodeGraphemeClusterBreak.RegionalIndicator;
    }

    // --- [MEASUREMENT]

    internal static float Width(Seq<GlyphRun> runs) => runs.Sum(static run => run.Kind is RunKind.TrailingWhitespace ? 0f : run.Width);

    internal static float Alignment(TextAlignment alignment, TextDirection direction)
        => (alignment, direction) switch {
            (TextAlignment.Center, _) => 0.5f,
            (TextAlignment.Right, _) or (TextAlignment.End, TextDirection.LeftToRight)
                or (TextAlignment.Auto or TextAlignment.Justified or TextAlignment.JustifiedAll, TextDirection.RightToLeft) => 1f,
            _ => 0f,
        };

    // --- [SHAPING]

    internal static GlyphRun Shaped(FontCollection fonts, string context, int contextOffset, int start, int length, ResolvedStyle style,
        SKTypeface typeface, byte bidiLevel, CultureInfo culture, RunKind kind = RunKind.Normal) {
        using FontCollection.Scope scope = fonts.Borrow();
        Font font = fonts.HarfBuzzFont(typeface);
        bool rtl = Bidi.Direction(bidiLevel) is TextDirection.RightToLeft;
        bool masked = style.Mask.IsSome;
        float tracking = style.Stated.LetterSpacing.IfNone(0f);
        Option<(Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> variant = style.Stated.Variant.Filter(_ => !masked).Bind(Variant);
        int[] graphemes = [.. TextBoundaries.Graphemes(context.AsSpan(contextOffset, length)).Map(offset => offset + start)];
        float spacing = tracking is 0f || (!masked && Holds(context.AsSpan(contextOffset, length), static rune => UnicodeProperties.GetJoiningType(rune.Value)
            is UnicodeJoiningType.DualJoining or UnicodeJoiningType.LeftJoining or UnicodeJoiningType.RightJoining)) ? 0f : tracking;
        bool continues = rtl ? contextOffset > 0 : contextOffset + length < context.Length;
        Feature[] features = [.. spacing is 0f ? [] : s_separated, .. style.Stated.Features.AsIterable().Select(static feature => new Feature(feature.Key, value: feature.Value))];
        Glyph[] glyphs = masked ? Mask() : Shape(variant.Map(value => (Feature[])[.. features, value.Feature]).IfNone(features));
        bool synthesized = variant.IsSome && Shape(features) is var plain
            && glyphs.Length == plain.Length && !glyphs.Where((glyph, index) => glyph.Id != plain[index].Id).Any();
        font.GetScale(out int xScale, out _);
        float scale = xScale > 0 ? style.FontSize / xScale : PerUnit(typeface, style.FontSize);
        (float em, float raised) = (from value in variant
                                    where synthesized
                                    from size in Position(font, value.Size)
                                    from rise in Position(font, value.Offset)
                                    select (Em: PerUnit(typeface, size), Rise: value.Direction * rise * scale)).IfNone((Em: 1f, Rise: 0f));
        float unit = scale * em;
        ushort[] glyphIds = new ushort[glyphs.Length];
        int[] clusters = new int[glyphs.Length];
        float[] advances = new float[glyphs.Length];
        SKPoint[] positions = new SKPoint[glyphs.Length];
        float[] carets = new float[length + 1];
        List<int> unsafeClusters = [];
        List<int> joins = [];
        float pen = 0f;
        int end = start + length;
        int previous = end;
        for (int first = 0; first < glyphs.Length;) {
            int cluster = glyphs[first].Cluster;
            int next = first;
            float advance = 0f;
            GlyphFlags flags = 0;
            do {
                Glyph glyph = glyphs[next];
                (glyphIds[next], clusters[next]) = (glyph.Id, cluster);
                float step = glyph.Position.XAdvance is 0 && cluster >= start && cluster < end && context[contextOffset + (cluster - start)] is '\u2029'
                    ? style.FontSize * 2f / 3f : glyph.Position.XAdvance * unit;
                advances[next++] = step;
                (advance, flags) = (advance + step, flags | glyph.Flags);
            } while (next < glyphs.Length && glyphs[next].Cluster == cluster);

            if (flags.HasFlag(GlyphFlags.UnsafeToBreak))
                unsafeClusters.Add(cluster);
            if (flags.HasFlag(GlyphFlags.SafeToInsertTatweel))
                joins.Add(cluster);
            float cell = style.Cell.Filter(_ => !masked && advance > 0f)
                .Map(width => float.Max(1f, MathF.Round(advance / width, MidpointRounding.ToEven)) * width).IfNone(advance);
            float edge = pen + (cell > 0f ? float.Max(0f, cell + (next < glyphs.Length || continues ? spacing : 0f)) : cell);
            (float x, float y) = (pen + (cell - advance) / 2f, -raised);
            for (int index = first; index < next; index++) {
                GlyphPosition placed = glyphs[index].Position;
                positions[index] = new SKPoint(x + placed.XOffset * unit, y - placed.YOffset * unit);
                (x, y) = (x + advances[index], y - placed.YAdvance * unit);
            }

            int limit = rtl ? previous : next < glyphs.Length ? glyphs[next].Cluster : end;
            WriteCarets(int.Clamp(cluster, start, end), int.Clamp(limit, start, end), rtl ? edge : pen, rtl ? pen : edge);
            (first, previous, pen) = (next, cluster, edge);
        }

        if (rtl)
            carets.AsSpan(0, int.Clamp(previous - start, 0, length)).Fill(pen);
        else
            carets[length] = pen;
        using SKFont sized = FontAt(typeface, style.FontSize * em);
        return new GlyphRun(style, typeface) {
            Start = start,
            Length = length,
            BidiLevel = bidiLevel,
            Glyphs = glyphIds,
            Positions = positions,
            Advances = advances,
            Clusters = clusters,
            Carets = carets,
            Unsafe = unsafeClusters.ToArray(),
            Joins = sized.GetGlyph(Justification.Kashida) is 0 ? [] : joins.ToArray(),
            Metrics = sized.Metrics,
            Em = em,
            Rise = raised,
            Kind = kind,
            HasColorBitmaps = fonts.HasColorBitmaps(typeface),
        };

        void WriteCarets(int lo, int hi, float lead, float trail) {
            (int first, int last) = (graphemes.UpperBound(lo - 1), graphemes.UpperBound(hi - 1));
            carets.AsSpan(lo - start, int.Min(graphemes[first], hi) - lo).Fill(lead);
            for (int index = first; index < last; index++)
                carets.AsSpan(graphemes[index] - start, int.Min(hi, graphemes[index + 1]) - graphemes[index])
                    .Fill(float.Lerp(lead, trail, (float)(index - first) / (last - first)));
        }

        Glyph[] Mask() {
            uint id = style.Mask.Bind(mask => font.TryGetGlyph(mask, out uint glyph) ? Some(glyph) : None).IfNone(0u);
            GlyphPosition advance = new() { XAdvance = font.GetHorizontalGlyphAdvance(id) };
            int count = graphemes.Length - 1;
            return [.. Enumerable.Range(0, count).Select(index => new Glyph((ushort)id, graphemes[rtl ? count - 1 - index : index], advance))];
        }

        Glyph[] Shape(Feature[] features) {
            Language language = fonts.LanguageOf(style.Language.IfNone(culture));
            HarfBuzzSharp.Buffer buffer = fonts.Buffer;
            buffer.Reset();
            buffer.ClusterLevel = ClusterLevel.MonotoneGraphemes;
            buffer.Flags = BufferFlags.ProduceSafeToInsertTatweel | (contextOffset is 0 ? BufferFlags.BeginningOfText : BufferFlags.Default)
                | (contextOffset + length == context.Length ? BufferFlags.EndOfText : BufferFlags.Default);
            buffer.Direction = rtl ? Direction.RightToLeft : Direction.LeftToRight;
            buffer.Language = language;
            style.Script.Iter(script => buffer.Script = script);
            buffer.AddUtf16(context, contextOffset, length);
            buffer.GuessSegmentProperties();
            font.Shape(buffer, features);
            ReadOnlySpan<GlyphInfo> infos = buffer.GetGlyphInfoSpan();
            ReadOnlySpan<GlyphPosition> placed = buffer.GetGlyphPositionSpan();
            Glyph[] result = new Glyph[infos.Length];
            for (int index = 0; index < infos.Length; index++)
                result[index] = new((ushort)infos[index].Codepoint, start + ((int)infos[index].Cluster - contextOffset),
                    placed[index], infos[index].GlyphFlags);
            GC.KeepAlive(buffer);
            return result;
        }
    }

    internal static Option<(Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> Variant(FontVariant variant)
        => variant switch {
            FontVariant.Superscript => (new Feature(Tag.Parse("sups")), OpenTypeMetricsTag.SuperScriptEmYSize, OpenTypeMetricsTag.SuperScriptEmYOffset, 1f),
            FontVariant.Subscript => (new Feature(Tag.Parse("subs")), OpenTypeMetricsTag.SubScriptEmYSize, OpenTypeMetricsTag.SubScriptEmYOffset, -1f),
            FontVariant.Normal => None,
        };

    private static Option<int> Position(Font font, OpenTypeMetricsTag tag) => font.OpenTypeMetrics.TryGetPosition(tag, out int units) ? Some(units) : None;

    internal static float PerUnit(SKTypeface typeface, float size) => typeface.UnitsPerEm is > 0 and var units ? size / units : 0f;

    internal static SKFont FontAt(SKTypeface typeface, float size, SKSurfaceProperties? surface = null, bool embeddedBitmaps = false) => new(typeface, size) {
        EmbeddedBitmaps = embeddedBitmaps,
        LinearMetrics = true,
        Subpixel = true,
        Edging = surface?.PixelGeometry is null or SKPixelGeometry.Unknown ? SKFontEdging.Antialias : SKFontEdging.SubpixelAntialias,
        Hinting = surface switch { null => SKFontHinting.Normal, { IsUseDeviceIndependentFonts: true } => SKFontHinting.None, _ => SKFontHinting.Slight },
    };
}
