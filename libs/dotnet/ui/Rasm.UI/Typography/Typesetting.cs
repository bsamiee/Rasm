using System.Globalization;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using System.Unicode;
using HarfBuzzSharp;
using ICU4N;
using ICU4N.Globalization;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;
using Topten.RichTextKit.Utils;

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record TextStyle : IStyle {
    public required string FontFamily { get; init; }
    internal Seq<string> FallbackFamilies { get; init; }
    public float FontSize { get; init; }
    public int FontWeight { get; init; }
    public SKFontStyleWidth FontWidth { get; init; }
    public bool FontItalic { get; init; }
    public float LineHeight { get; init; }
    UnderlineStyle IStyle.Underline => UnderlineStyle.None;
    StrikeThroughStyle IStyle.StrikeThrough => StrikeThroughStyle.None;
    SKColor IStyle.TextColor => SKColors.Transparent;
    SKColor IStyle.BackgroundColor => SKColors.Transparent;
    SKColor IStyle.HaloColor => SKColors.Transparent;
    float IStyle.HaloWidth => 0f;
    float IStyle.HaloBlur => 0f;
    public float LetterSpacing { get; init; }
    public FontVariant FontVariant => FontVariant.Normal;
    public TextDirection TextDirection { get; init; }
    public char ReplacementCharacter { get; init; }
    public Seq<Feature> Features { get; init; }
    public Option<FontVariant> Variant { get; init; }
    public HashMap<Tag, float> Variations { get; init; }
    public Seq<SKFontPaletteOverride> Palette { get; init; }
    public bool Dark { get; init; }
    public Option<SKTypeface> Fallback { get; init; }
    public Option<CultureInfo> Language { get; init; }
    public Option<Script> Script { get; init; }
    public Option<float> Cell { get; init; }
    public Option<int> Ordinal { get; init; }
    public Option<int> Part { get; init; }
}

internal sealed record GlyphInk(SKColorF Color, UnderlineStyle Underline, StrikeThroughStyle StrikeThrough,
    Option<SKColorF> Ground, Option<(SKColorF Color, float Width, float Blur)> Halo) {
    internal bool InheritsColor { get; init; }
}

internal sealed record Inking(GlyphInk Plain, Seq<GlyphInk> Spans, Option<float> Stroked, Option<((int Start, int End) Range, SKColorF Color)> Selection) {
    internal GlyphInk Of(Typeset.Run run) => run.Style.Ordinal.Bind(index => Spans.At(index)).IfNone(Plain);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Typesetting {

    // --- [RESOLUTION]

    private static readonly Style s_plain = new();

    internal static TextStyle Face(Shaping shaping, TextFace face, float size, float tracking) {
        float points = face.Size.IfNone(size);
        TextStyle resolved = new() {
            FontFamily = face.Family.IfNone(s_plain.FontFamily),
            FallbackFamilies = face.FallbackFamilies,
            FontSize = points,
            FontWeight = face.Weight.Map(static weight => (int)weight).IfNone(s_plain.FontWeight),
            FontWidth = face.Width.IfNone(s_plain.FontWidth),
            FontItalic = face.Italic.IfNone(s_plain.FontItalic),
            LineHeight = face.LineHeight.IfNone(s_plain.LineHeight),
            LetterSpacing = face.LetterSpacing.IfNone(s_plain.LetterSpacing) + tracking * points,
            TextDirection = face.Direction.IfNone(s_plain.TextDirection),
            ReplacementCharacter = face.Replacement.IfNone(s_plain.ReplacementCharacter),
            Features = toSeq(face.Features.AsIterable().Select(static feature => new Feature(feature.Key, feature.Value))),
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
        Seq<(string Text, TextStyle Style, GlyphInk Ink)> spans = text.Placeholder.Filter(_ => text.Spans.ForAll(static span => span.Text.Length is 0)).Match(
            Some: placeholder => Seq((Cased(placeholder, plain.Case, culture), plain.Face with { Ordinal = 0, ReplacementCharacter = s_plain.ReplacementCharacter },
                inherited.Ink with { Color = Colored(cascade.Resolve(StyleRole.Placeholder, States(style))) })),
            None: () => Headed(text.Spans, selection.Bind(static held => held.Marked))
                .Map((held, index) => Spanned(held, index, culture, held.Span is { Role.IsNone: true, States.IsEmpty: true }
                ? plain
                : Resolved(shaping, cascade.Resolve(held.Span.Role.IfNone(style.Role), held.Span.States.Union(States(style))))))).Strict();
        return (new Passage(shaping, culture, plain.Face, spans.Map(static span => (span.Text, span.Style))
            .Strict(), text.Alignment, text.MaxLines, text.MaxHeight, text.Truncation),
            new Inking(plain.Ink, spans.Map(static span => span.Ink).Strict(), style.Face.Stroked | style.Type.Face.Stroked,
                from held in selection
                let chosen = cascade.Resolve(StyleRole.Selection, [])
                from fill in chosen.Solid
                from color in chosen.Color(fill)
                let decoded = new Utf32Buffer(held.Text)
                let range = held.Range
                select ((decoded.Utf16OffsetToUtf32Offset(range.Start), decoded.Utf16OffsetToUtf32Offset(range.End)), color)));
    }

    private static Seq<(Span Span, int Head, bool Marked)> Headed(Seq<Span> spans, Option<(int Start, int End)> marked) {
        Seq<(Span Span, int Head)> grouped = spans.Fold(Seq<(Span Span, int Head)>(), static (held, span) =>
            held.Add((span, held.Last.Filter(prior => span.Part.IsSome && prior.Span.Part == span.Part).Map(static prior => prior.Head).IfNone(held.Count))));
        return marked.Match(
            Some: range => grouped.Offsets(0, static (start, held) => start + held.Span.Text.Length,
                (held, start) => Span.Cut([held.Span], Seq(range.Start - start, range.End - start))
                .Offsets(start, static (at, piece) => at + piece.Text.Length, (piece, at) =>
                    (Span: piece, held.Head, Marked: at >= range.Start && at < range.End))).Flatten().Strict(),
            None: () => grouped.Filter(static held => held.Span.Text.Length > 0).Map(static held => (held.Span, held.Head, Marked: false)).Strict());
    }

    private static (string Text, TextStyle Style, GlyphInk Ink) Spanned((Span Span, int Head, bool Marked) held,
        int index, CultureInfo culture, (TextStyle Face, GlyphInk Ink, TextCase Case) resolved)
        => (Cased(held.Span.Text, resolved.Case, held.Span.Language.IfNone(culture)), resolved.Face
            with { Language = held.Span.Language, Ordinal = index, Part = held.Span.Part.Map(_ => held.Head) },
            held.Marked ? resolved.Ink with { Underline = UnderlineStyle.ImeInput } : resolved.Ink);

    private static (TextStyle Face, GlyphInk Ink, TextCase Case) Resolved(Shaping shaping, RoleStyle style) {
        TextFace face = style.Type.Face.Combine(style.Face);
        TextStyle resolved = Face(shaping, face, style.Type.Size, style.Type.Tracking) with {
            Palette = toSeq(face.Palette.AsIterable()).Choose(entry => style.Color(entry.Value)
                .Map(color => new SKFontPaletteOverride { Index = entry.Key, Color = (uint)(SKColor)color })),
            Dark = style.Phase.Has(StyleState.Dark),
        };
        return (resolved, new GlyphInk(Colored(style), face.Underline.IfNone(s_plain.Underline), face.StrikeThrough.IfNone(s_plain.StrikeThrough),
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

    private static HashSet<StyleState> States(RoleStyle style) => style.Phase.Marks.TryAdd(style.Phase.Tone);

    private static string Cased(string text, TextCase textCase, CultureInfo culture)
        => textCase.Switch(text, written: static held => held, upper: culture.TextInfo.ToUpper, lower: culture.TextInfo.ToLower);

    // --- [RUNS]

    private const int TextPresentation = 0xFE0E;
    private const int EmojiPresentation = 0xFE0F;
    private const char FirstEmoji = '\u231A';
    private const int FirstRightToLeft = 0x0590;
    private const string EmojiScript = "und-Zsye";

    internal static Seq<(Slice<int> Text, TextStyle Style, SKTypeface Typeface, TextDirection Direction, float Visual)> Itemized(Shaping shaping, TextBlock block)
        => (block.BaseDirection is TextDirection.LTR && block.StyleRuns.All(static run =>
            run.Style.TextDirection is TextDirection.Auto) && !Bidirectional(block.CodePoints.AsSlice())
            ? toSeq(block.StyleRuns).Map(run => (Text: run.CodePoints, Style: (TextStyle)run.Style,
                Typeface: shaping.Typeface((TextStyle)run.Style), Direction: TextDirection.LTR, Visual: (float)run.CodePoints.Start)).Strict()
            : toSeq(block.FontRuns).Map(static run => (Text: run.CodePoints, Style: (TextStyle)run.Style, run.Typeface, run.Direction, Visual: run.XCoord)).Strict())
            .Bind(static run => Scripts(run.Text, run.Style).Map(piece => (piece.Text, piece.Style, run.Typeface, run.Direction, run.Visual))).Strict();

    private static Seq<(Slice<int> Text, TextStyle Style)> Scripts(Slice<int> text, TextStyle style) {
        int[] scripts = style.ReplacementCharacter is not '\0' || style.Script.IsSome || !text.AsSpan().ContainsAnyExceptInRange(0, 0x7f)
            ? [] : [.. text.Select(UScript.GetScript)];
        int first = System.Array.Find(scripts, Specific);
        return scripts.Any(script => script != first && Specific(script))
            ? toSeq(SuperEnumerable.Scan(scripts, first, static (held, script) => Specific(script) ? script : held).Skip(1).Index()
                .GroupAdjacent(static point => point.Item)
                .Select(run => (text.SubSlice(run.First().Index, run.Count()),
                    style with { Script = Script.Parse(UScript.GetShortName(run.Key)) }))).Strict()
            : [(text, style)];

        static bool Specific(int script) => script is not (UScript.Common or UScript.Inherited or UScript.Unknown or UScript.InvalidCode);
    }

    private static bool Bidirectional(Slice<int> points)
        => points.AsSpan().ContainsAnyExceptInRange(0, FirstRightToLeft - 1) && points.Any(static point => point >= FirstRightToLeft && UChar.GetDirection(point)
            is UCharacterDirection.RightToLeft or UCharacterDirection.RightToLeftArabic or UCharacterDirection.ArabicNumber
            or UCharacterDirection.LeftToRightEmbedding or UCharacterDirection.LeftToRightOverride
                or UCharacterDirection.RightToLeftEmbedding or UCharacterDirection.RightToLeftOverride or UCharacterDirection.PopDirectionalFormat
            or UCharacterDirection.FirstStrongIsolate or UCharacterDirection.LeftToRightIsolate
                or UCharacterDirection.RightToLeftIsolate or UCharacterDirection.PopDirectionalIsolate);

    internal static Seq<(string Text, TextStyle Style)> FaceRuns(Shaping shaping, string text, TextStyle style, CultureInfo culture) {
        TextStyle shown = style.ReplacementCharacter is '\0' ? style : style with {
            Fallback = Fallback(shaping, style.ReplacementCharacter.ToString(), style, shaping.HarfBuzzFont(shaping.Typeface(style)), culture),
        };
        Font primary = shaping.HarfBuzzFont(shaping.Typeface(shown));
        return shown.ReplacementCharacter is not '\0' || (!text.AsSpan().ContainsAnyExceptInRange('\0',
            (char)(FirstEmoji - 1)) && text.EnumerateRunes().All(rune => Covered(primary, rune)))
            ? [(text, shown)]
            : toSeq(Graphemes(text).GroupAdjacent(segment => Fallback(shaping, text[segment.Start..segment.End], shown, primary, culture),
                (face, segments) => (Text: text[segments[0].Start..segments[^1].End], Style: face.Map(fallback => shown with { Fallback = fallback }).IfNone(shown)))).Strict();
    }

    private static bool Covered(Font font, Rune rune)
        => font.TryGetGlyph(rune.Value, out uint _) || Rune.IsControl(rune) || UChar.HasBinaryProperty(rune.Value, UProperty.Default_Ignorable_Code_Point);

    private static Option<SKTypeface> Fallback(Shaping shaping, string grapheme, TextStyle style, Font primary, CultureInfo culture) {
        Seq<Rune> runes = toSeq(grapheme.EnumerateRunes()).Strict();
        Seq<int> points = runes.Map(static rune => rune.Value).Strict();
        Seq<(int Point, uint Selector)> variations = points.Zip(points.Tail)
            .Filter(static pair => UChar.HasBinaryProperty(pair.Second, UProperty.Variation_Selector))
            .Map(static pair => (pair.First, (uint)pair.Second)).Strict();
        Option<SKTypeface> presentation = (points.Exists(static point => point is TextPresentation) ? None : Presenting(points))
            .Bind(point => shaping.Covering(style, EmojiScript, point));
        bool nominal = runes.ForAll(rune => Covered(primary, rune));
        if (nominal && variations.IsEmpty && presentation.IsNone) return None;
        if (nominal && !variations.IsEmpty && Exact(primary)) return None;
        Seq<SKTypeface> candidates = presentation.ToSeq() + style.FallbackFamilies.Choose(family =>
            shaping.Matching(family, (SKFontStyleWeight)style.FontWeight, style.FontWidth, style.FontItalic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright))
            + (nominal && variations.IsEmpty ? [] : runes.Choose(rune =>
                shaping.Covering(style, style.Language.IfNone(culture).IetfLanguageTag, rune.Value)));
        Seq<(SKTypeface Face, Font Font)> covering = toSeq(candidates.AsEnumerable().Distinct())
            .Map(face => (Face: face, Font: shaping.HarfBuzzFont(face))).Filter(held => runes.ForAll(rune => Covered(held.Font, rune)));
        return (variations.IsEmpty ? None : covering.Find(held => Exact(held.Font)).Map(static held => held.Face))
            || (nominal && presentation.IsNone ? None : covering.Head.Map(static held => held.Face));

        bool Exact(Font font) => variations.ForAll(held => font.TryGetVariationGlyph(held.Point, held.Selector, out uint _));
    }

    private static Option<int> Presenting(Seq<int> points) {
        Seq<(int Point, EmojiProperties Properties)> info = points.Map(static point => (Point: point, Properties: UnicodeInfo.GetCharInfo(point).EmojiProperties)).Strict();
        return info.Find(static held => held.Properties.HasFlag(EmojiProperties.EmojiPresentation)
            && !held.Properties.HasFlag(EmojiProperties.EmojiComponent)).Map(static held => held.Point)
            || points.Zip(points.Tail).Find(static pair => pair.Second is EmojiPresentation).Map(static pair => pair.First)
            || info.Find(static held => held.Properties.HasFlag(EmojiProperties.EmojiModifier)).Map(static held => held.Point)
            || info.Find(static held => held.Properties.HasFlag(EmojiProperties.EmojiPresentation)).Map(static held => held.Point);
    }

    private static Seq<(int Start, int End)> Graphemes(string text)
        => toSeq(SuperEnumerable.Generate(0, start => start + StringInfo.GetNextTextElementLength(text.AsSpan(start)))
            .TakeUntil(start => start >= text.Length).Window(2, static pair => (pair[0], pair[1])));

    internal static float Width(Seq<Typeset.Run> runs) => runs.Filter(static run => run.Kind is not FontRunKind.TrailingWhitespace).Sum(static run => run.Width);

    internal static float Alignment(TextAlignment alignment, TextDirection direction)
        => (alignment, direction) switch {
            (TextAlignment.Center, _) => 0.5f,
            (TextAlignment.Right, _) or (TextAlignment.Auto, TextDirection.RTL) => 1f,
            _ => 0f,
        };

    // --- [SHAPES]

    internal static Typeset.Run Shaped(Shaping shaping, Slice<int> text, Slice<int> context, int offset, TextStyle style,
        SKTypeface typeface, TextDirection direction, float visual, CultureInfo culture, FontRunKind kind = FontRunKind.Normal) {
        Font font = shaping.HarfBuzzFont(typeface);
        HarfBuzzSharp.Buffer buffer = shaping.Buffer;
        bool rtl = direction is TextDirection.RTL;
        bool masked = style.ReplacementCharacter is not '\0';
        Option<(Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> variant = style.Variant.Filter(_ => !masked).Bind(Varied);
        GlyphInfo[] unfeatured = variant.IsSome ? Shape([.. style.Features]).Infos : [];
        (GlyphInfo[] infos, GlyphPosition[] at) = masked ? Mask() : Shape([.. style.Features + variant.Map(static value => value.Feature).ToSeq()]);
        bool same = variant.IsSome && unfeatured.Select(static info => info.Codepoint).SequenceEqual(infos.Select(static info => info.Codepoint));
        float scale = PerUnit(typeface, style.FontSize);
        (float em, float raised) = (from value in variant
                                    where same
                                    from size in Position(font, value.Size)
                                    from rise in Position(font, value.Offset)
                                    select (Em: PerUnit(typeface, size), Rise: value.Direction * rise * scale)).IfNone((Em: 1f, Rise: 0f));
        int[] clusters = System.Array.ConvertAll(infos, info => (int)info.Cluster - offset + text.Start);
        float[] natural = [.. at.Select((place, index) => place.XAdvance is 0
            && text[clusters[index] - text.Start] is 0x2029 ? style.FontSize * 2f / 3f : place.XAdvance * scale * em)];
        int[] edges = [.. Enumerable.Range(0, clusters.Length).Where(index => index is 0 || clusters[index] != clusters[index - 1]), clusters.Length];
        float[] advances = [.. Enumerable.Range(0, edges.Length - 1)
            .Select(group => TensorPrimitives.Sum<float>(natural.AsSpan(edges[group]..edges[group + 1])))];
        float[] snapped = style.Cell.Filter(_ => !masked).Map(cell => System.Array.ConvertAll(advances, advance => advance > 0f
            ? float.Max(1f, MathF.Round(advance / cell, MidpointRounding.ToEven)) * cell : advance)).IfNone(advances);
        float[] pens = [.. SuperEnumerable.Scan(snapped, 0f, (pen, advance) => pen + (advance > 0f ? float.Max(0f, advance + style.LetterSpacing) : 0f))];
        using SKFont sized = new(typeface, style.FontSize * em);
        return new Typeset.Run(text, style, typeface, direction, visual,
            System.Array.ConvertAll(infos, static info => (ushort)info.Codepoint),
            (SKPoint[])[.. Enumerable.Range(0, advances.Length).SelectMany(group => Enumerable.Range(edges[group], edges[group + 1] - edges[group]).Select(index => new SKPoint(
                pens[group] + (snapped[group] - advances[group]) / 2f + TensorPrimitives.Sum<float>(natural.AsSpan(edges[group]..index)) + at[index].XOffset * scale * em,
                -raised - at[index].YOffset * scale * em)))],
            clusters,
            advances.Length is 0 ? new float[text.Length + 1] : [.. (rtl ? Enumerable.Range(0, advances.Length)
                .Reverse() : Enumerable.Range(0, advances.Length)).SelectMany(group => Carets(group)), rtl ? 0f : pens[^1]],
            (int[])[.. infos.Zip(clusters).Where(static held => held.First.GlyphFlags.HasFlag(GlyphFlags.UnsafeToBreak)).Select(static held => held.Second)],
            sized.Metrics, em, raised, kind);

        Seq<float> Carets(int group) {
            int next = rtl ? group - 1 : group + 1;
            int stop = next >= 0 && next < advances.Length ? clusters[edges[next]] : text.Start + text.Length;
            return toSeq(Enumerable.Repeat(rtl ? pens[group + 1] : pens[group], stop - clusters[edges[group]]));
        }

        (GlyphInfo[] Infos, GlyphPosition[] At) Mask() {
            uint glyph = font.TryGetGlyph(style.ReplacementCharacter, out uint mask) ? mask : 0u;
            string value = Utf32Utils.FromUtf32(text);
            Utf32Buffer decoded = [with(value)];
            Seq<GlyphInfo> held = Graphemes(value).Map(grapheme => new GlyphInfo {
                Codepoint = glyph,
                Cluster = (uint)(offset + decoded.Utf16OffsetToUtf32Offset(grapheme.Start)),
            }).Strict();
            return ([.. rtl ? held.Rev() : held], [.. Enumerable.Repeat(new GlyphPosition { XAdvance = font.GetHorizontalGlyphAdvance(glyph) }, held.Count)]);
        }

        (GlyphInfo[] Infos, GlyphPosition[] At) Shape(Feature[] features) {
            buffer.Reset();
            buffer.Flags = (offset is 0 ? BufferFlags.BeginningOfText : BufferFlags.Default)
                | (offset + text.Length == context.Length ? BufferFlags.EndOfText : BufferFlags.Default);
            buffer.Direction = rtl ? Direction.RightToLeft : Direction.LeftToRight;
            buffer.Language = shaping.LanguageOf(style.Language.IfNone(culture));
            style.Script.Iter(script => buffer.Script = script);
            buffer.AddUtf32(context.AsSpan(), offset, text.Length);
            buffer.GuessSegmentProperties();
            font.Shape(buffer, features);
            return (buffer.GlyphInfos, buffer.GlyphPositions);
        }
    }

    internal static Option<int> Position(Font font, OpenTypeMetricsTag tag) => font.OpenTypeMetrics.TryGetPosition(tag, out int units) ? Some(units) : None;

    internal static float PerUnit(SKTypeface typeface, float size) => size / typeface.UnitsPerEm;

    // --- [OUTLINES]

    internal static SKRect Bounds(Paragraph paragraph, Seq<Typeset.Line> lines)
        => GlyphRuns(paragraph, lines).AsEnumerable().SelectMany(static held => {
            using SKFont font = new(held.Run.Typeface, held.Run.FontSize);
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
            using SKFont font = new(run.Typeface, run.FontSize);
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
            using SKPath? along = measure.GetSegment(offset + held.Start, length, startWithMoveTo: true);
            Optional(along).Iter(segment => {
                using SKFont font = new(held.Run.Typeface, held.Run.FontSize);
                builder.AddPathPositionedRun(held.Run.Glyphs.Span, font, held.Advances, held.Offsets, segment);
            });
        });
        return Optional(builder.Build());
    }

    internal static Seq<(Typeset.Run Run, float Start, float[] Advances, SKPoint[] Offsets, float Outset)> PathRuns(Paragraph paragraph, Seq<Typeset.Line> lines) {
        float baseline = lines.Head.Map(static line => line.Y + line.Metrics.Baseline).IfNone(0f);
        return GlyphRuns(paragraph, lines).Map(held => {
            (Typeset.Run run, SKPoint origin) = held;
            float start = run.Origin;
            SKPoint[] offsets = [.. MemoryMarshal.ToEnumerable(run.Positions).Select(at => new SKPoint(at.X - start, at.Y + origin.Y - baseline))];
            float[] advances = [.. MemoryMarshal.ToEnumerable(run.Positions).Select(static at => at.X).Append(start + run.Width).Window(2, static pair => pair[1] - pair[0])];
            float outset = advances.Zip(offsets, (advance, at) => float.Hypot(
                float.Max(float.Abs(run.Metrics.XMin - advance / 2f), float.Abs(run.Metrics.XMax - advance / 2f)),
                float.Max(float.Abs(run.Metrics.Top + at.Y), float.Abs(run.Metrics.Bottom + at.Y)))).Max();
            return (run, origin.X + start, advances, offsets, outset);
        }).Strict();
    }

    internal static Seq<(Typeset.Run Run, SKPoint Origin)> GlyphRuns(Paragraph paragraph, Seq<Typeset.Line> lines)
        => lines.Bind(line => line.Runs
            .Filter(static held => held.Run.Kind is not FontRunKind.TrailingWhitespace && held.Run.Glyphs.Length > 0)
            .Map(held => (held.Run, new SKPoint(held.X - held.Run.Origin + held.Run.Style.LetterSpacing * paragraph.Lean, line.Y + line.Metrics.Baseline))));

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
        Seq<(Typeset.Run Run, SKRect Frame)> laid = (from line in set.Lines from held in line.Runs
                                                     select (held.Run, SKRect.Create(held.X, line.Y, held.Run.Width, line.Metrics.Height))).Strict();
        Seq<(Typeset.Run Run, (int Start, int End) Range, SKRect Frame, SKColorF Color, float From, float To)> selected = (
            from selection in inking.Selection.ToSeq()
            from held in laid
            where held.Run.Kind is not FontRunKind.Ellipsis && selection.Range.End > held.Run.Text.Start && selection.Range.Start < held.Run.End
            select (held.Run, selection.Range, held.Frame, selection.Color,
                held.Frame.Left + held.Run.Caret(int.Max(held.Run.Text.Start, selection.Range.Start)),
                held.Frame.Left + held.Run.Caret(int.Min(held.Run.End, selection.Range.End)))).Strict();
        (laid.Filter(static held => held.Run.Kind is FontRunKind.Normal).Choose(held => inking.Of(held.Run).Ground.Map(ground => (held.Frame, Color: ground)))
            + selected.Map(static held => (Frame: new SKRect(float.Min(held.From, held.To),
                held.Frame.Top, float.Max(held.From, held.To), held.Frame.Bottom), held.Color)))
            .Iter(held => canvas.DrawRect(held.Frame, cache.Solid(held.Color, None)));
        return fun(() => Handles(canvas, selected, cache.Raster))();
    }

    private static void Handles(SKCanvas canvas,
        Seq<(Typeset.Run Run, (int Start, int End) Range, SKRect Frame, SKColorF Color, float From, float To)> selected, TextPaintOptions raster)
        => (from held in raster.SelectionHandleScale > 0f ? selected : []
            from edge in Seq(
                (Shown: held.Range.Start >= held.Run.Text.Start, At: new SKPoint(held.From, held.Frame.Top)),
                (Shown: held.Range.End <= held.Run.End, At: new SKPoint(held.To, held.Frame.Bottom)))
            where edge.Shown
            select (held.Frame, edge.At)).Iter(held => {
                using SKPaint handle = new() { Color = raster.SelectionHandleColor };
                canvas.DrawRect(new SKRect(held.At.X - raster.SelectionHandleScale, held.Frame.Top, held.At.X + raster.SelectionHandleScale, held.Frame.Bottom), handle);
                canvas.DrawCircle(held.At, 5f * raster.SelectionHandleScale, handle);
            });

    private static void Inked(SKCanvas canvas, Typeset set, int index, Typeset.Run run, GlyphInk ink, SKColorF color, SKTextBlob blob, SKPoint at, PaintCache cache) {
        ink.Halo.Iter(halo => canvas.DrawText(blob, at.X, at.Y, cache.GlyphPaint(halo.Color, halo.Width, halo.Blur)));
        canvas.DrawText(blob, at.X, at.Y, cache.GlyphPaint(color));
        _ = run.Kind is FontRunKind.Normal && run.Width > 0f && (ink.StrikeThrough is not StrikeThroughStyle.None || ink.Underline is not UnderlineStyle.None)
            ? Ruled()
            : unit;

        Unit Ruled() {
            float inset = run.Style.LetterSpacing * set.Paragraph.Lean;
            return cache.TextRules.GetOrAdd((set, index, ink.Underline, ink.StrikeThrough), () => Rules(run, ink, blob, inset)).Iter(rule => {
                float dash = rule.Dashed ? rule.Weight : 0f;
                ink.Halo.Iter(halo => Draw(cache.GlyphPaint(halo.Color, rule.Weight + halo.Width, halo.Blur, dash)));
                Draw(cache.GlyphPaint(color, rule.Weight, dashLength: dash));

                void Draw(SKPaint paint) => rule.Segments.Iter(segment => canvas.DrawLine(
                    at.X - inset + segment.Start, at.Y + rule.Position, at.X - inset + segment.End, at.Y + rule.Position, paint));
            });
        }
    }

    private static Seq<(float Position, float Weight, bool Dashed, Seq<(float Start, float End)> Segments)> Rules(Typeset.Run run, GlyphInk ink, SKTextBlob blob, float inset) {
        float end = run.Origin + run.Width;
        float thickness = float.Max(1f, run.Metrics.UnderlineThickness ?? 1f);
        float position = float.Max(1f, run.Metrics.UnderlinePosition ?? 0f) - run.Rise;
        Seq<(float Start, float End)> full = [(run.Origin, end)];
        Seq<(float Start, float End)> underline = ink.Underline is UnderlineStyle.Gapped
            ? toSeq(new[] { run.Origin }.Concat(blob.GetIntercepts(position - thickness / 2f, position + thickness)
                .Select((gap, index) => float.Clamp(gap + inset - float.CosPi(index) * thickness, run.Origin, end))).Append(end)
                .Chunk(2)).Choose(static segment => segment is [var start, var finish] && start < finish ? Some((start, finish)) : None).Strict()
            : full;
        return (ink.StrikeThrough is not StrikeThroughStyle.None
                ? Seq((Position: (run.Metrics.StrikeoutPosition ?? 0f) - run.Rise, Weight: float.Max(1f, run.Metrics.StrikeoutThickness ?? 1f),
                    Dashed: false, Segments: full))
                : [])
            + (ink.Underline is not UnderlineStyle.None
                ? Seq((Position: position, Weight: ink.Underline is UnderlineStyle.ImeTargetConverted ? thickness * 2f : thickness,
                    Dashed: ink.Underline is UnderlineStyle.ImeInput or UnderlineStyle.ImeConverted, Segments: underline))
                : []);
    }
}
