using System.Collections.Generic;
using System.Globalization;
using System.Text;
using HarfBuzzSharp;
using Meziantou.Framework;
using Rasm.Traversals;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextRun(string Text, Option<TextStyle> TextStyle = default) {
    public Option<CultureInfo> Language { get; init; }
    public Option<int> Group { get; init; }

    public static implicit operator TextRun(string text) => new(text);
    public static implicit operator TextRun((string Text, TextStyle TextStyle) run) => new(run.Text, run.TextStyle);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TextRuns {
    private const char EnclosingKeycap = '\u20E3';

    private static readonly Feature[] s_separated = [new(Tag.Parse("liga"), 0u), new(Tag.Parse("clig"), 0u)];

    private static bool Holds(ReadOnlySpan<char> text, Func<Rune, bool> matches) {
        foreach (Rune rune in text.EnumerateRunes())
            if (matches(rune))
                return true;
        return false;
    }

    // --- [ITEMIZATION]

    internal static Seq<GlyphRun> Itemize(
        FontCatalog fonts, string fullText, Seq<(int Start, int Length, ResolvedStyle Style)> styleRuns, Bidi bidi, CultureInfo culture, RunKind kind = RunKind.Normal)
        => (from run in styleRuns
            from face in FaceSegments(fonts, fullText.AsSpan(run.Start, run.Length), run.Style, culture)
            let start = run.Start + face.Start
            from piece in bidi.Runs(start, start + face.Length)
            from script in ScriptSegments(fullText, piece.Start, piece.End - piece.Start, run.Style)
            select script.Style.Tab.IsSome && fullText[script.Start] is '\t'
                ? Shaped(fonts, " ", 0, script.Start, script.Length, script.Style, face.Typeface, piece.Level, culture).Tabbed(0f, piece.Level, kind)
                : Shaped(fonts, fullText, script.Start, script.Start, script.Length, script.Style, face.Typeface, piece.Level, culture, kind)).Strict();

    private static Seq<(int Start, int Length, ResolvedStyle Style)> ScriptSegments(string fullText, int start, int length, ResolvedStyle style) {
        if (style.Stated.Masks)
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

    private static Seq<(int Start, int Length, SKTypeface Typeface)> FaceSegments(FontCatalog fonts, ReadOnlySpan<char> text, ResolvedStyle style, CultureInfo culture) {
        SKTypeface face = fonts.Typeface(style);
        Font primary = fonts.HarfBuzzFont(face);
        if (style.Stated.Mask.ToNullable() is { } mask)
            return [(0, text.Length, Fallback(fonts, mask.ToString(), style, primary, culture).IfNone(face))];
        if (Covers(primary, text))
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

    private static bool Covers(Font font, ReadOnlySpan<char> text)
        => !Holds(text, rune => (!rune.IsAscii && (rune.Value is EnclosingKeycap || UnicodeEmoji.HasEmojiPresentation(rune.Value)
                || UnicodeEmoji.IsEmojiModifier(rune.Value) || UnicodeProperties.HasBinaryProperty(rune.Value, UnicodeBinaryProperty.VariationSelector)))
            || (!Rune.IsControl(rune) && !UnicodeProperties.IsDefaultIgnorable(rune.Value) && !font.TryGetGlyph(rune.Value, out uint _)));

    private static Option<SKTypeface> Fallback(FontCatalog fonts, ReadOnlySpan<char> grapheme, ResolvedStyle style, Font primary, CultureInfo culture) {
        if (Covers(primary, grapheme))
            return None;
        List<int> points = [];
        foreach (Rune rune in grapheme.EnumerateRunes())
            points.Add(rune.Value);
        Seq<int> codes = toSeq(points);
        Seq<int> visible = codes.Filter(static point => !Rune.IsControl(new Rune(point)) && !UnicodeProperties.IsDefaultIgnorable(point)).Strict();
        bool nominal = visible.ForAll(point => primary.TryGetGlyph(point, out uint _));
        Seq<(int Base, int Mark)> pairs = codes.Zip(codes.Tail, static (point, mark) => (point, mark)).Strict();
        Seq<(int Base, int Mark)> variations = pairs.Filter(static pair => UnicodeProperties.HasBinaryProperty(pair.Mark, UnicodeBinaryProperty.VariationSelector)).Strict();
        if (nominal && !variations.IsEmpty && Exact(primary))
            return None;
        Option<SKTypeface> presentation = (points.Contains(0xFE0E) ? None
            : codes.Find(static point => UnicodeEmoji.HasEmojiPresentation(point) && !UnicodeEmoji.IsEmojiComponent(point))
                || pairs.Find(static pair => pair.Mark is 0xFE0F or EnclosingKeycap).Map(static pair => pair.Base)
                || codes.Find(static point => UnicodeEmoji.IsEmojiModifier(point))
                || codes.Find(static point => UnicodeEmoji.HasEmojiPresentation(point))).Bind(point => fonts.Covering(style, "und-Zsye", point));
        if (nominal && variations.IsEmpty && presentation.IsNone)
            return None;
        Seq<SKTypeface> candidates = presentation.ToSeq() + style.Stated.FallbackFamilies.Choose(family =>
            fonts.Match(family, style.Weight, style.Width, style.Slant));
        string language = style.Language.IfNone(culture).IetfLanguageTag;
        if (!nominal || !variations.IsEmpty)
            candidates += visible.Choose(point => fonts.Covering(style, language, point));
        Seq<(SKTypeface Face, FontCatalog.OpenTypeFont Font)> covered =
            from candidate in toSeq(candidates.AsEnumerable().Distinct())
            let face = fonts.Instance(candidate, style)
            let font = fonts.HarfBuzzFont(face)
            where visible.ForAll(point => font.TryGetGlyph(point, out uint _))
            select (face, font);
        return (covered.Find(candidate => Exact(candidate.Font)) || covered.Head.Filter(_ => !nominal || presentation.IsSome)).Map(static item => item.Face);

        bool Exact(Font font) => variations.ForAll(pair => font.TryGetVariationGlyph(pair.Base, (uint)pair.Mark, out uint _));
    }

    // --- [SHAPING]

    internal static GlyphRun Shaped(FontCatalog fonts, string context, int contextOffset, int start, int length, ResolvedStyle style,
        SKTypeface typeface, byte bidiLevel, CultureInfo culture, RunKind kind = RunKind.Normal) {
        FontCatalog.OpenTypeFont font = fonts.HarfBuzzFont(typeface);
        bool rtl = Bidi.Direction(bidiLevel) is TextDirection.RightToLeft;
        float tracking = style.Stated.LetterSpacing.IfNone(0f);
        Option<(Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, bool Raised)> variant =
            style.Stated.Variant.IfNone(FontVariant.Normal) switch {
                FontVariant.Superscript => (new Feature(Tag.Parse("sups")), OpenTypeMetricsTag.SuperScriptEmYSize, OpenTypeMetricsTag.SuperScriptEmYOffset, true),
                FontVariant.Subscript => (new Feature(Tag.Parse("subs")), OpenTypeMetricsTag.SubScriptEmYSize, OpenTypeMetricsTag.SubScriptEmYOffset, false),
                FontVariant.Normal => None,
            };
        int[] graphemes = [.. TextBoundaries.Graphemes(context.AsSpan(contextOffset, length)).Map(offset => offset + start)];
        float spacing = tracking is 0f || (!style.Stated.Masks && Holds(context.AsSpan(contextOffset, length), static rune => UnicodeProperties.GetJoiningType(rune.Value)
            is UnicodeJoiningType.DualJoining or UnicodeJoiningType.LeftJoining or UnicodeJoiningType.RightJoining)) ? 0f : tracking;
        bool continues = rtl ? contextOffset > 0 : contextOffset + length < context.Length;
        Feature[] features = [.. spacing is 0f ? [] : s_separated, .. style.Stated.Features.AsIterable().Select(static feature => new Feature(feature.Key, value: feature.Value))];
        HarfBuzzSharp.Buffer buffer = fonts.Buffer;
        using HarfBuzzSharp.Buffer? alternate = variant.IsSome && !style.Stated.Masks && typeface.GetTableSize(Tag.Parse("GSUB")) > 0 ? new() : null;
        float scale = style.FontSize / font.Scale;
        (float em, float raised) = (1f, 0f);
        ReadOnlySpan<GlyphInfo> glyphs;
        ReadOnlySpan<GlyphPosition> placements;
        if (style.Stated.Mask.ToNullable() is { } mask) {
            uint id = font.TryGetGlyph(mask.Value, out uint found) ? found : 0;
            GlyphPosition advance = new() { XAdvance = font.GetHorizontalGlyphAdvance(id) };
            int count = graphemes.Length - 1;
            glyphs = (GlyphInfo[])[.. Enumerable.Range(0, count).Select(index => new GlyphInfo {
                Codepoint = id, Cluster = (uint)(graphemes[rtl ? count - 1 - index : index] - start + contextOffset),
            })];
            placements = Enumerable.Repeat(advance, count).ToArray();
        } else {
            Shape(buffer, features);
            if (variant.ToNullable() is { } choice) {
                if (alternate is not null)
                    Shape(alternate, [.. features, choice.Feature]);
                if (alternate is not null && Substituted(buffer.GetGlyphInfoSpan(), alternate.GetGlyphInfoSpan()))
                    buffer = alternate;
                else {
                    FontExtents extents = font.GetFontExtentsForDirection(Direction.LeftToRight);
                    em = Position(choice.Size).Map(size => size / style.FontSize).Filter(static size => size < 1f).IfNone(2f / 3f);
                    raised = (choice.Raised ? 1f : -1f) * Position(choice.Offset).IfNone(() =>
                        scale * (choice.Raised ? extents.Ascender * (1f - em) : -extents.Descender));
                }
            }

            glyphs = buffer.GetGlyphInfoSpan();
            placements = buffer.GetGlyphPositionSpan();
        }

        float unit = scale * em;
        ushort[] glyphIds = new ushort[glyphs.Length];
        int[] clusters = new int[glyphs.Length];
        float[] advances = new float[glyphs.Length];
        SKPoint[] positions = new SKPoint[glyphs.Length];
        float[] carets = new float[length + 1];
        List<int> unsafeClusters = [];
        List<int> joins = [];
        double pen = 0;
        int end = start + length;
        int previous = end;
        for (int first = 0; first < glyphs.Length;) {
            int cluster = start + ((int)glyphs[first].Cluster - contextOffset);
            int next = first;
            float advance = 0f;
            GlyphFlags flags = default;
            do {
                GlyphInfo glyph = glyphs[next];
                (glyphIds[next], clusters[next]) = ((ushort)glyph.Codepoint, cluster);
                float step = placements[next].XAdvance is 0 && context[(int)glyph.Cluster] is '\u2029'
                    ? style.FontSize * 2f / 3f : placements[next].XAdvance * unit;
                advances[next++] = step;
                (advance, flags) = (advance + step, flags | glyph.GlyphFlags);
            } while (next < glyphs.Length && glyphs[next].Cluster == glyphs[first].Cluster);

            if (flags.HasFlag(GlyphFlags.UnsafeToBreak))
                unsafeClusters.Add(cluster);
            if (cluster > start && flags.HasFlag(GlyphFlags.SafeToInsertTatweel))
                joins.Add(cluster);
            float cell = style.Cell.Filter(_ => !style.Stated.Masks && advance > 0f)
                .Map(width => float.Max(1f, MathF.Round(advance / width, MidpointRounding.ToEven)) * width).IfNone(advance);
            double edge = pen + (cell > 0f ? float.Max(0f, cell + (next < glyphs.Length || continues ? spacing : 0f)) : cell);
            (float x, float y) = ((float)pen + (cell - advance) / 2f, -raised);
            for (int index = first; index < next; index++) {
                GlyphPosition placed = placements[index];
                positions[index] = new SKPoint(x + placed.XOffset * unit, y - placed.YOffset * unit);
                (x, y) = (x + advances[index], y - placed.YAdvance * unit);
            }

            int limit = rtl ? previous : next < glyphs.Length ? start + ((int)glyphs[next].Cluster - contextOffset) : end;
            WriteCarets(cluster, limit, (float)(rtl ? edge : pen), (float)(rtl ? pen : edge));
            (first, previous, pen) = (next, cluster, edge);
        }

        GC.KeepAlive(buffer);
        carets.AsSpan(rtl ? ..(previous - start) : length..).Fill((float)pen);
        return new GlyphRun(style, typeface) {
            Start = start,
            BidiLevel = bidiLevel,
            Glyphs = glyphIds,
            Positions = positions,
            Advances = advances,
            Clusters = clusters,
            Carets = carets,
            Unsafe = unsafeClusters.ToArray(),
            Kashida = joins.Count > 0 && font.TryGetGlyph(0x0640, out uint tatweel) && font.TryGetGlyphExtents(tatweel, out GlyphExtents ink)
                && ink.Width > 0 && font.GetHorizontalGlyphAdvance(tatweel) is > 0 and var elongation
                ? Some((toSeq(joins).Strict(), (ushort)tatweel, ink.XBearing * unit, ink.Width * unit, elongation * unit)) : None,
            Metrics = font.Metrics(typeface, style.FontSize * em),
            Size = style.FontSize * em,
            Rise = raised,
            Kind = kind,
            HasColorBitmaps = font.HasColorBitmaps,
        };

        void WriteCarets(int lo, int hi, float lead, float trail) {
            (int first, int last) = (graphemes.UpperBound(lo - 1), graphemes.UpperBound(hi - 1));
            carets.AsSpan(lo - start, int.Min(graphemes[first], hi) - lo).Fill(lead);
            for (int index = first; index < last; index++)
                carets.AsSpan(graphemes[index] - start, int.Min(hi, graphemes[index + 1]) - graphemes[index])
                    .Fill(float.Lerp(lead, trail, (float)(index - first) / (last - first)));
        }

        Option<float> Position(OpenTypeMetricsTag tag)
            => font.OpenTypeMetrics.TryGetPosition(tag, out int units) && units > 0 ? Some(units * scale) : None;

        static bool Substituted(ReadOnlySpan<GlyphInfo> plain, ReadOnlySpan<GlyphInfo> shaped) {
            for (int index = 0; index < int.Min(plain.Length, shaped.Length); index++)
                if (shaped[index].Codepoint == plain[index].Codepoint || shaped[index].Cluster != plain[index].Cluster)
                    return false;
            return plain.Length == shaped.Length;
        }

        void Shape(HarfBuzzSharp.Buffer buffer, Feature[] features) {
            buffer.Reset();
            buffer.ClusterLevel = ClusterLevel.MonotoneGraphemes;
            buffer.Flags = BufferFlags.ProduceSafeToInsertTatweel | (contextOffset is 0 ? BufferFlags.BeginningOfText : BufferFlags.Default)
                | (contextOffset + length == context.Length ? BufferFlags.EndOfText : BufferFlags.Default);
            buffer.Direction = rtl ? Direction.RightToLeft : Direction.LeftToRight;
            buffer.Language = fonts.LanguageOf(style.Language.IfNone(culture));
            style.Script.Iter(script => buffer.Script = script);
            buffer.AddUtf16(context, contextOffset, length);
            buffer.GuessSegmentProperties();
            font.Shape(buffer, features);
        }
    }

    internal static SKFont FontAt(SKTypeface typeface, float size, SKSurfaceProperties? surface = null, bool embeddedBitmaps = false) => new(typeface, size) {
        EmbeddedBitmaps = embeddedBitmaps,
        LinearMetrics = true,
        Subpixel = true,
        Edging = surface?.PixelGeometry is null or SKPixelGeometry.Unknown ? SKFontEdging.Antialias : SKFontEdging.SubpixelAntialias,
        Hinting = surface switch { null => SKFontHinting.Normal, { IsUseDeviceIndependentFonts: true } => SKFontHinting.None, _ => SKFontHinting.Slight },
    };

    internal static float Width(Seq<GlyphRun> runs) => (float)runs.Sum(static run => run.Kind is RunKind.TrailingWhitespace ? 0d : run.Width);
}
