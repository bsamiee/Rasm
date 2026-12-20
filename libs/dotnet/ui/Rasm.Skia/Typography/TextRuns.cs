using System.Collections.Generic;
using System.Globalization;
using System.Numerics.Tensors;
using System.Text;
using HarfBuzzSharp;
using ICU4N;
using ICU4N.Globalization;
using Meziantou.Framework;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.Skia.Typography;

internal enum RunKind {
    Normal,
    TrailingWhitespace,
    Ellipsis,
}

internal static class TextRuns {

    // --- [ITEMIZATION]

    private const int TextPresentation = 0xFE0E;
    private const int EmojiPresentation = 0xFE0F;
    private const char FirstEmoji = '\u231A';
    private const string EmojiScript = "und-Zsye";

    internal static Seq<(int Start, int Length, TextStyle Style, SKTypeface Typeface, byte Level)> Itemize(
        Shaping shaping, string fullText, Seq<(int Start, int Length, TextStyle Style)> styleRuns, Bidi.Result bidi, CultureInfo culture)
        => styleRuns
            .Bind(run => FaceSegments(shaping, fullText, run.Start, run.Length, run.Style, culture))
            .Bind(run => toSeq(Bidi.Segments(run.Start, run.Start + run.Length, bidi.Levels)
                .Select(piece => (piece.Start, Length: piece.End - piece.Start, run.Style, piece.Level))))
            .Bind(run => (run.Style.ReplacementCharacter is '\0' && run.Style.Script.IsNone
                    ? ScriptSegments(fullText, run.Start, run.Length, run.Style)
                    : Seq((run.Start, run.Length, run.Style)))
                .Map(piece => (piece.Start, piece.Length, piece.Style, shaping.Instance(shaping.Typeface(piece.Style), piece.Style), run.Level)))
            .Strict();

    private static Seq<(int Start, int Length, TextStyle Style)> ScriptSegments(string fullText, int start, int length, TextStyle style) {
        List<(int Start, int Length, TextStyle Style)> scripts = [];
        foreach (UnicodeScriptRun run in Unicode.EnumerateScriptRuns(fullText.AsSpan(start, length)))
            scripts.Add((start + run.Index, run.Length, style with { Script = Script.Parse(UnicodeScripts.GetIso15924Code(run.Script)) }));

        return toSeq(scripts).Strict();
    }

    private static Seq<(int Start, int Length, TextStyle Style)> FaceSegments(Shaping shaping, string fullText, int start, int length, TextStyle style, CultureInfo culture) {
        Font primary = shaping.HarfBuzzFont(shaping.Typeface(style));
        return (length, style.ReplacementCharacter) switch {
            ( <= 0, _) => [],
            (_, not '\0' and var replacement) => [(start, length, style with { Fallback = Fallback(shaping, replacement.ToString(), style, primary, culture) })],
            _ when !fullText.AsSpan(start, length).ContainsAnyExceptInRange('\0', (char)(FirstEmoji - 1))
                && fullText[start..(start + length)].EnumerateRunes().All(rune => Covered(primary, rune)) => [(start, length, style)],
            _ => CoveredSegments(fullText[start..(start + length)]),
        };

        Seq<(int Start, int Length, TextStyle Style)> CoveredSegments(string text)
            => toSeq(Graphemes(text).GroupAdjacent(segment => Fallback(shaping, text[segment.Start..segment.End], style, primary, culture),
                (face, segments) => (
                    Start: start + segments[0].Start,
                    Length: segments[^1].End - segments[0].Start,
                    Style: face.Map(fallback => style with { Fallback = fallback }).IfNone(style)))).Strict();
    }

    private static bool Covered(Font font, Rune rune)
        => font.TryGetGlyph(rune.Value, out uint _) || Rune.IsControl(rune)
            || UnicodeProperties.IsDefaultIgnorable(rune.Value);

    private static Option<SKTypeface> Fallback(Shaping shaping, string grapheme, TextStyle style, Font primary, CultureInfo culture) {
        Seq<Rune> runes = toSeq(grapheme.EnumerateRunes()).Strict();
        Seq<int> points = runes.Map(static rune => rune.Value).Strict();
        Seq<(int Point, uint Selector)> variations = points.Zip(points.Tail)
            .Filter(static pair => UChar.HasBinaryProperty(pair.Second, UProperty.Variation_Selector))
            .Map(static pair => (pair.First, (uint)pair.Second)).Strict();
        Option<SKTypeface> presentation = (points.Exists(static point => point is TextPresentation)
                ? None
                : points.Find(static point => UnicodeEmoji.HasEmojiPresentation(point) && !UnicodeEmoji.IsEmojiComponent(point))
                    || points.Zip(points.Tail).Find(static pair => pair.Second is EmojiPresentation).Map(static pair => pair.First)
                    || points.Find(UnicodeEmoji.IsEmojiModifier)
                    || points.Find(UnicodeEmoji.HasEmojiPresentation))
            .Bind(point => shaping.Covering(style, EmojiScript, point));
        bool nominal = runes.ForAll(rune => Covered(primary, rune));
        return (nominal, variations.IsEmpty, presentation.IsNone) switch {
            (true, true, true) => None,
            (true, false, _) when Exact(primary) => None,
            _ => FindFace(),
        };

        Option<SKTypeface> FindFace() {
            Seq<SKTypeface> candidates = presentation.ToSeq() + style.FallbackFamilies.Choose(family =>
                shaping.Matching(family, (SKFontStyleWeight)style.FontWeight, style.FontWidth, style.FontItalic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright))
                + (nominal && variations.IsEmpty ? [] : runes.Choose(rune =>
                    shaping.Covering(style, style.Language.IfNone(culture).IetfLanguageTag, rune.Value)));
            Seq<(SKTypeface Face, Font Font)> covering = toSeq(candidates.AsEnumerable().Distinct())
                .Map(face => (Face: face, Font: shaping.HarfBuzzFont(face))).Filter(held => runes.ForAll(rune => Covered(held.Font, rune)));
            return (variations.IsEmpty ? None : covering.Find(held => Exact(held.Font)).Map(static held => held.Face))
                | (nominal && presentation.IsNone ? None : covering.Head.Map(static held => held.Face));
        }

        bool Exact(Font font) => variations.ForAll(held => font.TryGetVariationGlyph(held.Point, held.Selector, out uint _));
    }

    private static Seq<(int Start, int End)> Graphemes(string text)
        => toSeq(Shaping.GraphemeBreaks(text).Window(2, static pair => (pair[0], pair[1])));

    internal static float Width(Seq<Typeset.Run> runs) => runs.Sum(static run => run.Kind is RunKind.TrailingWhitespace ? 0f : run.Width);

    internal static float Alignment(TextAlignment alignment, TextDirection direction)
        => (alignment, direction) switch {
            (TextAlignment.Center, _) => 0.5f,
            (TextAlignment.Right, _) or (TextAlignment.Auto, TextDirection.RTL) => 1f,
            _ => 0f,
        };

    // --- [SHAPES]

    private readonly record struct Glyph(ushort Id, int Cluster, GlyphPosition Position, bool Unsafe);

    internal static Typeset.Run Shaped(Shaping shaping, string context, int contextOffset, int start, int length, TextStyle style,
        SKTypeface typeface, byte bidiLevel, CultureInfo culture, RunKind kind = RunKind.Normal) {
        Font font = shaping.HarfBuzzFont(typeface);
        HarfBuzzSharp.Buffer buffer = shaping.Buffer;
        bool rtl = Bidi.Direction(bidiLevel) is TextDirection.RTL;
        bool masked = style.ReplacementCharacter is not '\0';
        Option<(Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> variant = style.Variant.Filter(_ => !masked).Bind(Variant);
        int[] graphemes = [.. Shaping.GraphemeBreaks(context.AsSpan(contextOffset, length)).Map(offset => offset + start)];
        Glyph[] glyphs = masked ? Mask() : Shape([.. style.Features + variant.Map(static value => value.Feature).ToSeq()]);
        bool synthesized = variant.IsSome && glyphs.Select(static glyph => glyph.Id).SequenceEqual(Shape([.. style.Features]).Select(static glyph => glyph.Id));
        float scale = PerUnit(typeface, style.FontSize);
        (float em, float raised) = (from value in variant
                                    where synthesized
                                    from size in Position(font, value.Size)
                                    from rise in Position(font, value.Offset)
                                    select (Em: PerUnit(typeface, size), Rise: value.Direction * rise * scale)).IfNone((Em: 1f, Rise: 0f));
        float unit = scale * em;
        int[] edges = [.. Enumerable.Range(0, glyphs.Length).Where(index => index is 0 || glyphs[index].Cluster != glyphs[index - 1].Cluster), glyphs.Length];
        float[] advances = [.. glyphs.Select(glyph => glyph.Position.XAdvance is 0
            && glyph.Cluster >= start && glyph.Cluster < start + length
            && context[contextOffset + (glyph.Cluster - start)] is '\u2029' ? style.FontSize * 2f / 3f : glyph.Position.XAdvance * unit)];
        (int First, int Last, float Advance, float Cell)[] groups = [.. edges.Window(2, pair => {
            float advance = TensorPrimitives.Sum<float>(advances.AsSpan(pair[0]..pair[1]));
            float cell = style.Cell.Filter(_ => !masked && advance > 0f)
                .Map(width => float.Max(1f, MathF.Round(advance / width, MidpointRounding.ToEven)) * width).IfNone(advance);
            return (pair[0], pair[1], advance, cell);
        })];
        float[] pens = [.. SuperEnumerable.Scan(groups.Select((group, index) => group.Cell > 0f
            ? float.Max(0f, group.Cell + (index + 1 < groups.Length ? style.LetterSpacing : 0f))
            : group.Cell), 0f, static (pen, advance) => pen + advance)];
        SKPoint[] positions = [.. groups.SelectMany((group, index) =>
            SuperEnumerable.Scan(Enumerable.Range(group.First, group.Last - group.First),
                (X: pens[index] + (group.Cell - group.Advance) / 2f, Y: -raised, Point: SKPoint.Empty), (pen, at) => (
                    X: pen.X + advances[at],
                    Y: pen.Y - glyphs[at].Position.YAdvance * unit,
                    Point: new SKPoint(pen.X + glyphs[at].Position.XOffset * unit, pen.Y - glyphs[at].Position.YOffset * unit)))
                .Skip(1).Select(static pen => pen.Point))];
        float[] carets = BuildCarets();
        using SKFont sized = FontAt(typeface, style.FontSize * em);
        return new Typeset.Run(start, length, style, typeface, bidiLevel,
            System.Array.ConvertAll(glyphs, static glyph => glyph.Id),
            positions,
            advances,
            System.Array.ConvertAll(glyphs, static glyph => glyph.Cluster),
            carets,
            graphemes,
            glyphs.Where(static glyph => glyph.Unsafe).Select(static glyph => glyph.Cluster).Distinct().ToArray(),
            sized.Metrics, em, raised, kind);

        float[] BuildCarets() {
            IEnumerable<int> logical = rtl ? Enumerable.Range(0, groups.Length).Reverse() : Enumerable.Range(0, groups.Length);
            int covered = groups.Length is 0 ? start + length : glyphs[edges[rtl ? groups.Length - 1 : 0]].Cluster;
            return [
                .. Enumerable.Repeat(rtl ? pens[^1] : 0f, int.Clamp(covered - start, 0, length)),
                .. logical.SelectMany(ClusterCarets),
                rtl ? 0f : pens[^1],
            ];
        }

        IEnumerable<float> ClusterCarets(int group) {
            int next = rtl ? group - 1 : group + 1;
            int lo = int.Clamp(glyphs[edges[group]].Cluster, start, start + length);
            int hi = next >= 0 && next < groups.Length ? int.Clamp(glyphs[edges[next]].Cluster, lo, start + length) : start + length;
            float lead = rtl ? pens[group + 1] : pens[group];
            float trail = rtl ? pens[group] : pens[group + 1];
            int first = graphemes.AsSpan().BinarySearch(lo) switch { < 0 and var after => ~after, var exact => exact };
            int last = graphemes.AsSpan().BinarySearch(hi) switch { < 0 and var after => ~after, var exact => exact };
            return Enumerable.Repeat(lead, int.Min(graphemes[first], hi) - lo)
                .Concat(Enumerable.Range(first, last - first).SelectMany(index => Enumerable.Repeat(
                    float.Lerp(lead, trail, (float)(index - first) / (last - first)),
                    int.Min(hi, graphemes[index + 1]) - graphemes[index])));
        }

        Glyph[] Mask() {
            uint id = font.TryGetGlyph(style.ReplacementCharacter, out uint mask) ? mask : 0u;
            GlyphPosition advance = new() { XAdvance = font.GetHorizontalGlyphAdvance(id) };
            IEnumerable<int> clusters = graphemes.Take(graphemes.Length - 1);
            return [.. (rtl ? clusters.Reverse() : clusters).Select(offset => new Glyph((ushort)id, offset, advance, Unsafe: false))];
        }

        Glyph[] Shape(Feature[] features) {
            buffer.Reset();
            buffer.ClusterLevel = ClusterLevel.MonotoneGraphemes;
            buffer.Flags = (contextOffset is 0 ? BufferFlags.BeginningOfText : BufferFlags.Default)
                | (contextOffset + length == context.Length ? BufferFlags.EndOfText : BufferFlags.Default);
            buffer.Direction = rtl ? Direction.RightToLeft : Direction.LeftToRight;
            buffer.Language = shaping.LanguageOf(style.Language.IfNone(culture));
            style.Script.Iter(script => buffer.Script = script);
            buffer.AddUtf16(context, contextOffset, length);
            buffer.GuessSegmentProperties();
            font.Shape(buffer, features);
            ReadOnlySpan<GlyphInfo> infos = buffer.GetGlyphInfoSpan();
            ReadOnlySpan<GlyphPosition> placed = buffer.GetGlyphPositionSpan();
            Glyph[] result = new Glyph[infos.Length];
            for (int index = 0; index < infos.Length; index++)
                result[index] = new((ushort)infos[index].Codepoint, start + ((int)infos[index].Cluster - contextOffset),
                    placed[index], infos[index].GlyphFlags.HasFlag(GlyphFlags.UnsafeToBreak));

            return result;
        }
    }

    internal static Option<(Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> Variant(FontVariant variant)
        => variant switch {
            FontVariant.SuperScript => (new Feature(Tag.Parse("sups")), OpenTypeMetricsTag.SuperScriptEmYSize, OpenTypeMetricsTag.SuperScriptEmYOffset, 1f),
            FontVariant.SubScript => (new Feature(Tag.Parse("subs")), OpenTypeMetricsTag.SubScriptEmYSize, OpenTypeMetricsTag.SubScriptEmYOffset, -1f),
            FontVariant.Normal => None,
        };

    private static Option<int> Position(Font font, OpenTypeMetricsTag tag) => font.OpenTypeMetrics.TryGetPosition(tag, out int units) ? Some(units) : None;

    internal static float PerUnit(SKTypeface typeface, float size) => typeface.UnitsPerEm is > 0 and var units ? size / units : 0f;

    internal static SKFont FontAt(SKTypeface typeface, float size, SKSurfaceProperties? surface = null) => new(typeface, size) {
        LinearMetrics = true,
        Subpixel = true,
        Edging = surface?.PixelGeometry is null or SKPixelGeometry.Unknown ? SKFontEdging.Antialias : SKFontEdging.SubpixelAntialias,
        Hinting = surface switch { null => SKFontHinting.Normal, { IsUseDeviceIndependentFonts: true } => SKFontHinting.None, _ => SKFontHinting.Slight },
    };
}
