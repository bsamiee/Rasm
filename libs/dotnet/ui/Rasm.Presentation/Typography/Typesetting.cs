using System.Collections.Generic;
using System.Globalization;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using HarfBuzzSharp;
using ICU4N;
using ICU4N.Globalization;
using Meziantou.Framework;
using Rasm.Presentation.Rendering;
using Rasm.Presentation.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.Presentation.Typography;

// --- [MODELS] --------------------------------------------------------------------------

internal enum RunKind {
    Normal,
    TrailingWhitespace,
    Ellipsis,
}

internal readonly record struct TextRasterOptions(SKFontEdging Edging, SKFontHinting Hinting, bool SubpixelPositioning);

internal sealed record TextStyle {
    internal required string FontFamily { get; init; }
    internal Seq<string> FallbackFamilies { get; init; }
    internal float FontSize { get; init; }
    internal int FontWeight { get; init; }
    internal SKFontStyleWidth FontWidth { get; init; }
    internal bool FontItalic { get; init; }
    internal float LineHeight { get; init; }
    internal float LetterSpacing { get; init; }
    internal TextDirection TextDirection { get; init; }
    internal char ReplacementCharacter { get; init; }
    internal Seq<Feature> Features { get; init; }
    internal Option<FontVariant> Variant { get; init; }
    internal HashMap<Tag, float> Variations { get; init; }
    internal Seq<SKFontPaletteOverride> Palette { get; init; }
    internal bool Dark { get; init; }
    internal Option<SKTypeface> Fallback { get; init; }
    internal Option<CultureInfo> Language { get; init; }
    internal Option<Script> Script { get; init; }
    internal Option<float> Cell { get; init; }
    internal Option<int> Ordinal { get; init; }
    internal Option<int> Part { get; init; }
}

internal sealed record GlyphInk(SKColorF Color, UnderlineStyle Underline, StrikeThroughStyle StrikeThrough,
    Option<SKColorF> Ground, Option<(SKColorF Color, float Width, float Blur)> Halo) {
    internal bool InheritsColor { get; init; }
    internal Option<SKColorF> UnderlineColor { get; init; }
}

internal sealed record Inking(GlyphInk Plain, Seq<GlyphInk> Spans, Option<float> Stroked, Option<((int Start, int End) Range, SKColorF Color)> Selection) {
    internal GlyphInk Of(Typeset.Run run) => run.Style.Ordinal.Bind(index => Spans.At(index)).IfNone(Plain);
}

// --- [BIDI] ----------------------------------------------------------------------------

internal static class Bidi {
    internal sealed record Result(string Text, byte[] Levels, Seq<(int End, byte Level)> Paragraphs) {
        internal byte BaseLevel => Paragraphs.Head.Map(static paragraph => paragraph.Level).IfNone(0);
        internal TextDirection BaseDirection => Direction(BaseLevel);

        internal byte LevelAt(int offset)
            => Paragraphs.Find(paragraph => offset < paragraph.End).Map(static paragraph => paragraph.Level)
                .IfNone(() => Paragraphs.Last.Map(static paragraph => paragraph.Level).IfNone(BaseLevel));

        internal byte[] LineLevels(int start, int end) {
            byte[] line = Levels[start..end];
            UnicodeBidi.ResetLineLevels(Text.AsSpan(start, end - start), LevelAt(start), line);
            return line;
        }
    }

    internal static Result Resolve(string text, TextDirection requested, CultureInfo culture, Seq<(int Start, int Length, TextStyle Style)> styles = default) {
        byte[] levels = new byte[text.Length];
        Seq<int> ends = toSeq(text
            .Select((character, index) => (character, index))
            .Where(at => IsParagraphSeparator(at.character)
                && (at.character is not '\r' || at.index + 1 >= text.Length || text[at.index + 1] is not '\n'))
            .Select(static at => at.index + 1)
            .Append(text.Length).Distinct());
        Seq<(int End, byte Level)> paragraphs = toSeq(ends.Prepend(0).Zip(ends, (start, end) => (
            End: end,
            Level: ResolveParagraph(start, end)))).Strict();
        return new Result(text, levels, paragraphs);

        byte ResolveParagraph(int start, int end) {
            int contentEnd = end - Enumerable.Range(start, end - start).Reverse().TakeWhile(index => IsParagraphSeparator(text[index])).Count();
            Seq<(int First, int Last, TextDirection Direction)> isolated = (
                from row in styles
                where row.Style.TextDirection is not TextDirection.Auto && row.Style.TextDirection != requested
                    && row.Start < contentEnd && row.Start + row.Length > start
                select (int.Max(row.Start, start), int.Min(row.Start + row.Length, contentEnd), row.Style.TextDirection)).Strict();
            return isolated.IsEmpty
                ? (byte)UnicodeBidi.ResolveLevels(text.AsSpan(start, end - start), Requested(text, start, end, requested, culture), levels.AsSpan(start, end - start))
                : Isolated(text, start, end, isolated, requested, culture, levels);
        }
    }

    private static bool IsParagraphSeparator(char value) => UnicodeProperties.GetBidiClass(value) is UnicodeBidirectionalCategory.ParagraphSeparator;

    private static byte Isolated(string text, int start, int end, Seq<(int First, int Last, TextDirection Direction)> isolated, TextDirection requested,
        CultureInfo culture, byte[] levels) {
        const char PopDirectionalIsolate = '\u2069';
        Seq<(char Value, int Source)> encoded = toSeq(isolated.Prepend((First: start, Last: start, Direction: TextDirection.Auto)).Append((First: end, Last: end, Direction: TextDirection.Auto))
            .Window(2, pair => {
                (int first, int last, TextDirection direction) = pair[0];
                IEnumerable<(char Value, int Source)> rest = Enumerable.Range(last, pair[1].First - last).Select(index => (text[index], index));
                IEnumerable<(char Value, int Source)> isolatedText = direction switch {
                    TextDirection.Auto => [],
                    TextDirection.LTR => Enumerable.Range(first, last - first).Select(index => (text[index], index)).Prepend(('\u2066', -1)).Append((PopDirectionalIsolate, -1)),
                    TextDirection.RTL => Enumerable.Range(first, last - first).Select(index => (text[index], index)).Prepend(('\u2067', -1)).Append((PopDirectionalIsolate, -1)),
                };
                return isolatedText.Concat(rest);
            }).SelectMany(identity)).Strict();
        char[] characters = [.. encoded.Map(static character => character.Value)];
        string expanded = new(characters);
        byte[] expandedLevels = new byte[expanded.Length];
        int level = UnicodeBidi.ResolveLevels(expanded, Requested(expanded, 0, expanded.Length, requested, culture), expandedLevels);
        toSeq(encoded.AsEnumerable().Index().Where(static row => row.Item.Source >= 0))
            .Iter(row => levels[row.Item.Source] = expandedLevels[row.Index]);
        return (byte)level;
    }

    internal static TextDirection Direction(byte level) => (level & 1) is 1 ? TextDirection.RTL : TextDirection.LTR;

    internal static Seq<T> VisualOrder<T>(Seq<T> logical, Func<T, byte> levelOf) {
        return logical.Count <= 1 ? logical : Reordered();

        Seq<T> Reordered() {
            T[] items = [.. logical];
            int[] visual = new int[items.Length];
            UnicodeBidi.GetVisualOrder(System.Array.ConvertAll(items, item => levelOf(item)), visual);
            return toSeq(visual.Select(index => items[index]));
        }
    }

    private static UnicodeBidiDirection Requested(string text, int start, int end, TextDirection requested, CultureInfo culture)
        => requested switch {
            TextDirection.LTR => UnicodeBidiDirection.LeftToRight,
            TextDirection.RTL => UnicodeBidiDirection.RightToLeft,
            TextDirection.Auto => culture.TextInfo.IsRightToLeft && !HasStrong(text[start..end])
                ? UnicodeBidiDirection.RightToLeft
                : UnicodeBidiDirection.Auto,
        };

    private static bool HasStrong(string text)
        => SuperEnumerable.Scan(text.EnumerateRunes().Select(static rune => UnicodeProperties.GetBidiClass(rune.Value)),
            (Depth: 0, Strong: false), static (state, category) => (
                Depth: (category is UnicodeBidirectionalCategory.LeftToRightIsolate or UnicodeBidirectionalCategory.RightToLeftIsolate
                    or UnicodeBidirectionalCategory.FirstStrongIsolate) ? state.Depth + 1
                    : category is UnicodeBidirectionalCategory.PopDirectionalIsolate ? int.Max(0, state.Depth - 1) : state.Depth,
                Strong: state.Depth is 0 && category is UnicodeBidirectionalCategory.LeftToRight
                    or UnicodeBidirectionalCategory.RightToLeft or UnicodeBidirectionalCategory.RightToLeftArabic)).Any(static state => state.Strong);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Typesetting {

    // --- [RESOLUTION]

    private const float DefaultFontSize = 16f;
    private const float DefaultLineHeight = 1f;

    internal static TextStyle Face(Shaping shaping, TextFace face, float size, float tracking) {
        float points = face.Size.IfNone(size > 0f ? size : DefaultFontSize);
        TextStyle resolved = new() {
            FontFamily = face.Family.IfNone(static () => SKTypeface.Default.FamilyName),
            FallbackFamilies = face.FallbackFamilies,
            FontSize = points,
            FontWeight = face.Weight.Map(static weight => (int)weight).IfNone((int)SKFontStyleWeight.Normal),
            FontWidth = face.Width.IfNone(SKFontStyleWidth.Normal),
            FontItalic = face.Italic.Exists(static italic => italic),
            LineHeight = face.LineHeight.IfNone(DefaultLineHeight),
            LetterSpacing = face.LetterSpacing.IfNone(0f) + tracking * points,
            TextDirection = face.Direction.IfNone(TextDirection.Auto),
            ReplacementCharacter = face.Replacement.IfNone('\0'),
            Features = toSeq(face.Features.AsIterable().Select(static feature => new Feature(feature.Key, value: feature.Value))),
            Variant = face.Variant.Filter(static variant => Varied(variant).IsSome),
            Variations = face.Variations,
        };
        return resolved with {
            Cell = (from primary in Some(shaping.Instance(shaping.Typeface(resolved), resolved))
                .Filter(static primary => primary.IsFixedPitch)
                    let font = shaping.HarfBuzzFont(primary)
                    from zero in font.TryGetGlyph('0', out uint glyph) ? Some(glyph) : None
                    select font.GetHorizontalGlyphAdvance(zero) * PerUnit(primary, resolved.FontSize)).Filter(static width => width > 0f),
        };
    }

    internal static (Passage Passage, Inking Inking) Composed(Shaping shaping, Cascade cascade, View.Text text, Option<TextSelection> selection, CultureInfo culture) {
        RoleStyle style = cascade.Enclosing;
        (TextStyle Face, GlyphInk Ink, TextCase Case) inherited = Resolved(shaping, style);
        (TextStyle Face, GlyphInk Ink, TextCase Case) plain = (inherited.Face, inherited.Ink with { InheritsColor = true }, inherited.Case);
        Seq<ImeClause> clauses = selection.Match(
            Some: static held => held.Clauses.IsEmpty
                ? held.Marked.Map(static range => Seq(new ImeClause(range.Start, range.End, ImeClauseRole.Input))).IfNone([])
                : held.Clauses,
            None: static () => []);
        LanguageExt.HashSet<StyleState> states = style.Phase.Marks.TryAdd(style.Phase.Tone);
        SKColorF inputColor = Colored(cascade.Resolve(StyleRole.Quiet, states));
        SKColorF convertedColor = inherited.Ink.Color;
        SKColorF targetColor = Colored(cascade.Resolve(StyleRole.Link, states));
        Seq<(string Text, TextStyle Style, GlyphInk Ink)> spans = text.Placeholder.Filter(_ => text.Spans.ForAll(static span => span.Text.Length is 0)).Match(
            Some: placeholder => Seq((Cased(placeholder, plain.Case, culture), plain.Face with { Ordinal = 0, ReplacementCharacter = '\0' },
                inherited.Ink with { Color = Colored(cascade.Resolve(StyleRole.Placeholder, states)) })),
            None: () => Headed(text.Spans, clauses)
                .Map((held, index) => Spanned(held, index, culture, held.Span is { Role.IsNone: true, States.IsEmpty: true }
                    ? plain
                    : Resolved(shaping, cascade.Resolve(held.Span.Role.IfNone(style.Role), held.Span.States.Union(states))),
                    inputColor, convertedColor, targetColor))).Strict();
        return (new Passage(shaping, culture, plain.Face, spans.Map(static span => (span.Text, span.Style))
            .Strict(), text.Alignment, text.MaxLines, text.MaxHeight, text.Truncation),
            new Inking(plain.Ink, spans.Map(static span => span.Ink).Strict(), style.Face.Stroked | style.Type.Face.Stroked,
                from held in selection
                let chosen = cascade.Resolve(StyleRole.Selection, [])
                from fill in chosen.Solid
                from color in chosen.Color(fill)
                select (held.Range, color)));
    }

    private static Seq<(Span Span, int Head, Option<ImeClauseRole> Clause)> Headed(Seq<Span> spans, Seq<ImeClause> clauses) {
        Seq<(Span Span, int Head)> grouped = spans.Fold(Seq<(Span Span, int Head)>(), static (held, span) =>
            held.Add((span, held.Last.Filter(prior => span.Part.IsSome && prior.Span.Part == span.Part).Map(static prior => prior.Head).IfNone(held.Count))));
        return clauses.IsEmpty
            ? grouped.Filter(static held => held.Span.Text.Length > 0).Map(static held => (held.Span, held.Head, Option<ImeClauseRole>.None)).Strict()
            : grouped.Offsets(0, static (start, held) => start + held.Span.Text.Length,
                (held, start) => Span.Cut([held.Span], clauses.Bind(clause => Seq(clause.Start - start, clause.End - start)))
                    .Offsets(start, static (at, piece) => at + piece.Text.Length, (piece, at) => (
                        Span: piece,
                        held.Head,
                        Clause: clauses.Find(clause => at >= clause.Start && at < clause.End).Map(static clause => clause.Role)))).Flatten().Strict();
    }

    private static (string Text, TextStyle Style, GlyphInk Ink) Spanned((Span Span, int Head, Option<ImeClauseRole> Clause) held,
        int index, CultureInfo culture, (TextStyle Face, GlyphInk Ink, TextCase Case) resolved, SKColorF inputColor, SKColorF convertedColor, SKColorF targetColor)
        => (Cased(held.Span.Text, resolved.Case, held.Span.Language.IfNone(culture)),
            resolved.Face with { Language = held.Span.Language, Ordinal = index, Part = held.Span.Part.Map(_ => held.Head) },
            held.Clause.Match(
                Some: role => role switch {
                    ImeClauseRole.Input => resolved.Ink with { Underline = UnderlineStyle.ImeInput, UnderlineColor = Some(inputColor) },
                    ImeClauseRole.Converted => resolved.Ink with { Underline = UnderlineStyle.ImeConverted, UnderlineColor = Some(convertedColor) },
                    ImeClauseRole.TargetConverted => resolved.Ink with { Underline = UnderlineStyle.ImeTargetConverted, UnderlineColor = Some(targetColor) },
                },
                None: () => resolved.Ink));

    private static (TextStyle Face, GlyphInk Ink, TextCase Case) Resolved(Shaping shaping, RoleStyle style) {
        TextFace face = style.Type.Face.Combine(style.Face);
        TextStyle resolved = Face(shaping, face, style.Type.Size, style.Type.Tracking) with {
            Palette = toSeq(face.Palette.AsIterable()).Choose(entry => style.Color(entry.Value)
                .Map(color => new SKFontPaletteOverride { Index = entry.Key, Color = (uint)(SKColor)color })),
            Dark = style.Phase.Has(StyleState.Dark),
        };
        return (resolved, new GlyphInk(Colored(style), face.Underline.IfNone(UnderlineStyle.None), face.StrikeThrough.IfNone(StrikeThroughStyle.None),
            face.Background.Bind(style.Color),
            face.Halo.Bind(halo => style.Color(halo.Color).Map(color => (color, halo.Width, halo.Blur)))), style.Type.Case);
    }

    private static Option<(Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> Varied(FontVariant variant)
        => variant switch {
            FontVariant.SuperScript => (new Feature(Tag.Parse("sups")), OpenTypeMetricsTag.SuperScriptEmYSize, OpenTypeMetricsTag.SuperScriptEmYOffset, 1f),
            FontVariant.SubScript => (new Feature(Tag.Parse("subs")), OpenTypeMetricsTag.SubScriptEmYSize, OpenTypeMetricsTag.SubScriptEmYOffset, -1f),
            FontVariant.Normal => None,
        };

    private static SKColorF Colored(RoleStyle style) => style.Color(style.Text).IfNone(SKColors.Transparent);

    private static string Cased(string text, TextCase textCase, CultureInfo culture)
        => textCase.Switch(text, written: static held => held, upper: culture.TextInfo.ToUpper, lower: culture.TextInfo.ToLower);

    // --- [RUNS]

    private const int TextPresentation = 0xFE0E;
    private const int EmojiPresentation = 0xFE0F;
    private const char FirstEmoji = '\u231A';
    private const string EmojiScript = "und-Zsye";

    internal static Seq<(int Start, int Length, TextStyle Style, SKTypeface Typeface, byte Level)> Itemize(
        Shaping shaping, string fullText, Seq<(int Start, int Length, TextStyle Style)> styleRuns, Bidi.Result bidi, CultureInfo culture)
        => styleRuns
            .Bind(run => FaceSegments(shaping, fullText, run.Start, run.Length, run.Style, culture))
            .Bind(run => LevelSegments(run.Start, run.Length, run.Style, bidi.Levels))
            .Bind(run => (run.Style.ReplacementCharacter is '\0' && run.Style.Script.IsNone
                    ? ScriptSegments(fullText, run.Start, run.Length, run.Style)
                    : Seq((run.Start, run.Length, run.Style)))
                .Map(piece => (piece.Start, piece.Length, piece.Style, shaping.Instance(shaping.Typeface(piece.Style), piece.Style), run.Level)))
            .Strict();

    private static Seq<(int Start, int Length, TextStyle Style, byte Level)> LevelSegments(int start, int length, TextStyle style, byte[] levels)
        => toSeq(Enumerable.Range(start, length).GroupAdjacent(index => levels[index],
            (level, indices) => (Start: indices[0], Length: indices.Count, Style: style, Level: level)));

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

    internal static float Width(Seq<Typeset.Run> runs) => runs.Filter(static run => run.Kind is not RunKind.TrailingWhitespace).Sum(static run => run.Width);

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
        Option<(Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> variant = style.Variant.Filter(_ => !masked).Bind(Varied);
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
        using SKFont sized = new(typeface, style.FontSize * em) { LinearMetrics = true, Subpixel = true };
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

    internal static Option<int> Position(Font font, OpenTypeMetricsTag tag) => font.OpenTypeMetrics.TryGetPosition(tag, out int units) ? Some(units) : None;

    internal static float PerUnit(SKTypeface typeface, float size) => typeface.UnitsPerEm is > 0 and var units ? size / units : 0f;

    // --- [OUTLINES]

    internal static SKRect Bounds(Seq<(Typeset.Run Run, SKPoint Origin)> glyphs)
        => glyphs.AsEnumerable().SelectMany(static held => {
            using SKFont font = new(held.Run.Typeface, held.Run.FontSize) { LinearMetrics = true, Subpixel = true };
            SKRect[] bounds = new SKRect[held.Run.Glyphs.Length];
            font.GetGlyphWidths(held.Run.Glyphs.Span, [], bounds);
            return bounds.Zip(MemoryMarshal.ToEnumerable(held.Run.Positions))
                .Where(static glyph => !glyph.First.IsEmpty)
                .Select(glyph => SKRect.Create(glyph.First.Location + glyph.Second + held.Origin, glyph.First.Size));
        })
            .DefaultIfEmpty(SKRect.Empty)
            .Aggregate(SKRect.Union);

    internal static SKPath Outline(Typeset set) {
        using SKPathBuilder builder = new();
        set.Glyphs.Iter(held => {
            (Typeset.Run run, SKPoint origin) = held;
            using SKFont font = new(run.Typeface, run.FontSize) { LinearMetrics = true, Subpixel = true };
            using SKPath glyphs = font.GetTextPath(MemoryMarshal.AsBytes(run.Glyphs.Span), SKTextEncoding.GlyphId, run.Positions.Span);
            builder.AddPath(glyphs, origin.X, origin.Y);
        });
        return builder.Detach();
    }

    internal static Option<SKTextBlob> Along(Typeset set, SKPath path, float offset) {
        using SKTextBlobBuilder builder = new();
        using SKPathMeasure measure = new(path);
        float length = measure.Length;
        set.PathRuns.Iter(held => {
            (ushort Glyph, SKRotationScaleMatrix Transform)[] placed = [.. toSeq(
                MemoryMarshal.ToEnumerable(held.Run.Glyphs).Zip(held.Offsets, MemoryMarshal.ToEnumerable(held.Run.Advances))
                    .Select(static glyph => (Glyph: glyph.First, At: glyph.Second, Half: glyph.Third / 2f)))
                .Choose(at => offset + at.At.X + at.Half is var center && center >= 0f && center < length
                    && measure.GetPositionAndTangent(center, out SKPoint point, out SKPoint tangent)
                    ? Some((at.Glyph, new SKRotationScaleMatrix(tangent.X, tangent.Y,
                        point.X - tangent.X * at.Half - tangent.Y * at.At.Y, point.Y - tangent.Y * at.Half + tangent.X * at.At.Y)))
                    : None)];
            _ = when(placed.Length > 0, IO.lift(() => {
                using SKFont font = new(held.Run.Typeface, held.Run.FontSize) { LinearMetrics = true, Subpixel = true };
                builder.AddRotationScaleRun(System.Array.ConvertAll(placed, static glyph => glyph.Glyph),
                    font, System.Array.ConvertAll(placed, static glyph => glyph.Transform));
            })).As().Run();
        });
        return Optional(builder.Build());
    }

    internal static Seq<(Typeset.Run Run, SKPoint[] Offsets, float Outset)> PathRuns(Seq<(Typeset.Run Run, SKPoint Origin)> glyphs, Seq<Typeset.Line> lines) {
        float baseline = lines.Head.Map(static line => line.Y + line.Metrics.Baseline).IfNone(0f);
        return glyphs.Map(held => {
            (Typeset.Run run, SKPoint origin) = held;
            SKPoint[] offsets = [.. MemoryMarshal.ToEnumerable(run.Positions).Select(at => new SKPoint(at.X + origin.X, at.Y + origin.Y - baseline))];
            float outset = MemoryMarshal.ToEnumerable(run.Advances).Zip(offsets, (advance, at) => float.Hypot(
                float.Max(float.Abs(run.Metrics.XMin - advance / 2f), float.Abs(run.Metrics.XMax - advance / 2f)),
                float.Max(float.Abs(run.Metrics.Top + at.Y), float.Abs(run.Metrics.Bottom + at.Y)))).Max();
            return (run, offsets, outset);
        }).Strict();
    }

    internal static Seq<(Typeset.Run Run, SKPoint Origin)> GlyphRuns(Seq<Typeset.Line> lines)
        => lines.Bind(line => line.Runs
            .Filter(static held => held.Run.Kind is not RunKind.TrailingWhitespace && held.Run.Glyphs.Length > 0)
            .Map(held => (held.Run, new SKPoint(held.X - held.Run.Origin, line.Y + line.Metrics.Baseline))));

    // --- [DRAWING]

    internal static void Paint(SKCanvas canvas, Typeset set, Inking inking, SKPoint origin, SKColorF tint, PaintCache cache) {
        using SKAutoCanvasRestore restore = new(canvas);
        canvas.Translate(origin);
        _ = inking.Plain.Ground.IsSome || inking.Spans.Exists(static ink => ink.Ground.IsSome) || inking.Selection.IsSome
            ? Grounded(canvas, set, inking, cache)
            : unit;
        set.Glyphs.AsIterable().Iter((held, index) => cache.Blob(held.Run).Iter(blob => {
            GlyphInk ink = inking.Of(held.Run);
            Inked(canvas, set, index, held.Run, ink, ink.InheritsColor ? tint : ink.Color, blob, held.Origin, cache);
        }));
    }

    private static Unit Grounded(SKCanvas canvas, Typeset set, Inking inking, PaintCache cache) {
        Seq<(SKRect Frame, SKColorF Color)> grounds = (
            from line in set.Lines
            from held in line.Runs
            where held.Run.Kind is RunKind.Normal
            from ground in inking.Of(held.Run).Ground.ToSeq()
            select (SKRect.Create(held.X, line.Y, held.Run.Width, line.Metrics.Height), ground)).Strict();
        Seq<(SKRect Frame, SKColorF Color)> selected = (
            from selection in inking.Selection.ToSeq()
            where selection.Range.Start < selection.Range.End
            from rect in set.SelectionRects(selection.Range.Start, selection.Range.End)
            select (rect, selection.Color)).Strict();
        return (grounds + selected).Iter(held => canvas.DrawRect(held.Frame, cache.Solid(held.Color, None)));
    }

    private static void Inked(SKCanvas canvas, Typeset set, int index, Typeset.Run run, GlyphInk ink, SKColorF color, SKTextBlob blob, SKPoint at, PaintCache cache) {
        ink.Halo.Iter(halo => canvas.DrawText(blob, at.X, at.Y, cache.GlyphPaint(halo.Color, halo.Width, halo.Blur)));
        canvas.DrawText(blob, at.X, at.Y, cache.GlyphPaint(color));
        _ = run.Kind is RunKind.Normal && run.Width > 0f && (ink.StrikeThrough is not StrikeThroughStyle.None || ink.Underline is not UnderlineStyle.None)
            ? Ruled()
            : unit;

        Unit Ruled()
            => cache.TextRules.GetOrAdd((set, index, ink.Underline, ink.StrikeThrough), () => Rules(run, ink, blob)).Iter(rule => {
                float dash = rule.Dashed ? rule.Weight : 0f;
                SKColorF strokeColor = rule.Underline ? ink.UnderlineColor.IfNone(color) : color;
                ink.Halo.Iter(halo => Draw(cache.GlyphPaint(halo.Color, rule.Weight + halo.Width, halo.Blur, dash)));
                Draw(cache.GlyphPaint(strokeColor, rule.Weight, dashLength: dash));

                void Draw(SKPaint paint) => rule.Segments.Iter(segment => canvas.DrawLine(
                    at.X + segment.Start, at.Y + rule.Position, at.X + segment.End, at.Y + rule.Position, paint));
            });
    }

    private static Seq<(float Position, float Weight, bool Dashed, bool Underline, Seq<(float Start, float End)> Segments)> Rules(Typeset.Run run, GlyphInk ink, SKTextBlob blob) {
        float end = run.Origin + run.Width;
        float thickness = float.Max(1f, run.Metrics.UnderlineThickness ?? 1f);
        float position = float.Max(1f, run.Metrics.UnderlinePosition ?? 0f) - run.Rise;
        Seq<(float Start, float End)> full = [(run.Origin, end)];
        Seq<(float Start, float End)> underline = ink.Underline is UnderlineStyle.Gapped
            ? toSeq(new[] { run.Origin }.Concat(blob.GetIntercepts(position - thickness / 2f, position + thickness)
                .Select((gap, index) => float.Clamp(gap - float.CosPi(index) * thickness, run.Origin, end))).Append(end)
                .Chunk(2)).Choose(static segment => segment is [var start, var finish] && start < finish ? Some((start, finish)) : None).Strict()
            : full;
        return (ink.StrikeThrough is not StrikeThroughStyle.None
                ? Seq((Position: (run.Metrics.StrikeoutPosition ?? 0f) - run.Rise, Weight: float.Max(1f, run.Metrics.StrikeoutThickness ?? 1f),
                    Dashed: false, Underline: false, Segments: full))
                : [])
            + (ink.Underline is not UnderlineStyle.None
                ? Seq((Position: position, Weight: ink.Underline is UnderlineStyle.ImeTargetConverted ? thickness * 2f : thickness,
                    Dashed: ink.Underline is UnderlineStyle.ImeInput, Underline: true, Segments: underline))
                : []);
    }
}
