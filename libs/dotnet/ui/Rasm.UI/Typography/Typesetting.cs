using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Unicode;
using HarfBuzzSharp;
using ICU4N;
using ICU4N.Globalization;
using ICU4N.Text;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;
using Topten.RichTextKit.Utils;

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed class Typeset(Shaping shaping, View.Text text, TextStyle style, float width, float minContent, Option<(TextRange Range, SKColorF Color)> selection, TextBlock source, Seq<Typeset.Line> lines, bool clipped) {
    private Lazy<SKRect> GlyphBounds => field ??= new(() => Typesetting.Bounds(this));
    private readonly Lazy<Option<float>> _capHeight = new(() =>
        from run in lines.Bind(static line => line.Runs).Head
        from units in Typesetting.Position(shaping.HarfBuzzFont(run.Run.Typeface), OpenTypeMetricsTag.CapHeight)
        select units * Typesetting.PerUnit(run.Run.Typeface, run.Run.FontSize));

    internal View.Text Text { get; } = text;
    internal TextStyle Style { get; } = style;
    internal float Width { get; } = width;
    internal float MinContent { get; } = minContent;
    internal Option<(TextRange Range, SKColorF Color)> Selection { get; } = selection;
    internal TextBlock Source { get; } = source;
    internal Seq<Line> Lines { get; } = lines;
    internal SKSize Size { get; } = new(lines.AsEnumerable().Aggregate(0f, static (widest, line) => float.MaxNumber(widest, line.Width)), lines.Last.Map(static line => line.Y + line.Metrics.Height).IfNone(0f));
    internal bool Truncated { get; } = clipped;
    internal Map<int, Seq<(Slice<int> Text, SKRect Bounds)>> Parts { get; } = (
        from line in lines.AsEnumerable()
        from run in line.Runs.AsEnumerable()
        where run.Run.Kind is FontRunKind.Normal
        select (run.Run, Bounds: SKRect.Create(run.X, line.Y, run.Run.Width, line.Metrics.Height)))
        .Aggregate(Map<int, Seq<(Slice<int>, SKRect)>>(), static (held, run) => run.Run.Style.Span.Map(head => held.AddOrUpdate(head, Some: runs => runs.Add((run.Run.Text, run.Bounds)), None: () => [(run.Run.Text, run.Bounds)])).IfNone(held));

    internal SKRect Overhang => GlyphBounds.Value switch {
        var bounds => new(float.Max(0f, -bounds.Left), float.Max(0f, -bounds.Top), float.Max(0f, bounds.Right - Size.Width), float.Max(0f, bounds.Bottom - Size.Height)),
    };

    internal Option<float> At(Baseline baseline)
        => from line in Lines.Skip(baseline.Line.GetOffset(Lines.Count)).Head
           from rise in (float)baseline.Rise switch {
               0f => Some(0f),
               var share => _capHeight.Value.Map(cap => cap * share),
           }
           select line.Y + line.Metrics.Baseline - rise;

    internal Option<int> PartAt(SKPoint local)
        => HitTest(local).OverCodePointIndex switch {
            < 0 => None,
            var index => ((TextStyle)Source.GetStyleAtOffset(index + 1)).Span,
        };

    internal HitTestResult HitTest(SKPoint at)
        => (from row in toSeq(Lines.AsEnumerable().Index().TakeUntil(row => at.Y < row.Item.Y + row.Item.Metrics.Height)).Last
            let line = row.Item
            let over = at.Y >= line.Y && at.Y < line.Y + line.Metrics.Height
            let hit = line.HitTest(at.X)
            select hit with {
                ClosestLine = row.Index,
                OverLine = over ? row.Index : -1,
                OverCodePointIndex = over ? hit.OverCodePointIndex : -1,
            }).IfNone(HitTestResult.None with { ClosestCodePointIndex = 0 });

    internal sealed record Run(Slice<int> Text, TextStyle Style, SKTypeface Typeface, TextDirection Direction, ReadOnlyMemory<ushort> Glyphs, ReadOnlyMemory<SKPoint> Positions, ReadOnlyMemory<int> Clusters, ReadOnlyMemory<float> Carets, SKFontMetrics Metrics, float Em = 1f, float Rise = 0f, FontRunKind Kind = FontRunKind.Normal) {
        private static readonly Comparer<int> s_descending = Comparer<int>.Create(static (first, second) => second.CompareTo(first));
        private readonly Lazy<Seq<int>> _stops = new(() => toSeq(MemoryMarshal.ToEnumerable(Clusters).Append(Text.Start).Append(Text.Start + Text.Length).Distinct().Order()));
        private Comparer<int> Order => Direction is TextDirection.RTL ? s_descending : Comparer<int>.Default;
        internal int End => Text.Start + Text.Length;
        internal float Width => Advance(Text.Start, End);
        internal float Origin => Direction is TextDirection.RTL ? Carets.Span[^1] : Carets.Span[0];
        internal float FontSize => Style.FontSize * Em;
        internal Seq<int> Stops => _stops.Value.Filter(stop => stop >= Text.Start && stop <= End);
        internal float Caret(int index) => Carets.Span[index - Text.Start] - Origin;
        internal float Advance(int first, int last) => Direction is TextDirection.RTL ? Carets.Span[first - Text.Start] - Carets.Span[last - Text.Start] : Carets.Span[last - Text.Start] - Carets.Span[first - Text.Start];
        internal bool HasBoundary(int point) => point == Text.Start || point == End || Clusters.Span.BinarySearch(point, Order) >= 0;

        internal Run Slice(int start, int end, FontRunKind kind) {
            System.Range glyphs = Direction is TextDirection.RTL ? Bound(end)..Bound(start) : Bound(start)..Bound(end);
            return (start == Text.Start && end == End, Kind == kind) switch {
                (true, true) => this,
                (true, false) => this with { Kind = kind },
                (false, _) => this with { Text = Text.SubSlice(start - Text.Start, end - start), Glyphs = Glyphs[glyphs], Positions = Positions[glyphs], Clusters = Clusters[glyphs], Carets = Carets.Slice(start - Text.Start, end - start + 1), Kind = kind },
            };

            int Bound(int point) => (Clusters.Span.BinarySearch(point, Order), Direction) switch {
                ( < 0 and var index, _) => ~index,
                (var index, TextDirection.RTL) => Clusters.Span[index..].IndexOfAnyExcept(point) switch { < 0 => Clusters.Length, var after => index + after },
                (var index, _) => Clusters.Span[..index].LastIndexOfAnyExcept(point) + 1,
            };
        }
    }

    internal sealed record Line(Seq<(Run Run, float X)> Runs, int End, float Y) {
        internal float Width { get; } = Typesetting.Width(Runs.AsEnumerable().Select(static held => held.Run));
        internal (float Baseline, float Height) Metrics { get; } = Measure(Runs.AsEnumerable().Select(static held => held.Run));

        internal HitTestResult HitTest(float x) => Runs[^1] switch {
            ( { Kind: FontRunKind.TrailingWhitespace or FontRunKind.Ellipsis, Text: [.., '\n' or 0x2029] } last, float lastX) when last.Direction switch { TextDirection.LTR => x >= lastX + last.Width, _ => x < lastX } =>
                HitTestResult.None with { ClosestCodePointIndex = last.End - 1 },
            _ => Runs.Filter(held => held.Run.Kind is not FontRunKind.Ellipsis && x >= held.X && x < held.X + held.Run.Width)
                .Bind(static held => toSeq(held.Run.Stops.AsEnumerable().Window(2, pair => (Start: pair[0], End: pair[1], held.Run, X1: held.X + held.Run.Caret(pair[0]), X2: held.X + held.Run.Caret(pair[1])))))
                .Find(cluster => x >= float.Min(cluster.X1, cluster.X2) && x < float.Max(cluster.X1, cluster.X2))
                .Map(cluster => (Index: (cluster.Run.Text[cluster.Start - cluster.Run.Text.Start] is '\n',
                    x < float.Lerp(float.Min(cluster.X1, cluster.X2), float.Max(cluster.X1, cluster.X2), 0.5f), cluster.Run.Direction is TextDirection.LTR) switch {
                        (true, _, _) or (false, true, true) or (false, false, false) => cluster.Start,
                        _ => cluster.End,
                    }, Over: cluster.Start))
                .IfNone(() => (Runs.Filter(held => held.Run.Kind is not FontRunKind.Ellipsis && (x < held.X || x >= held.X + held.Run.Width))
                    .Map(held => (x < held.X, held.Run.Direction) switch {
                        (true, TextDirection.LTR) => (Index: held.Run.Text.Start, held.X),
                        (true, _) => (Index: held.Run.End, held.X),
                        (false, TextDirection.RTL) => (Index: held.Run.Text.Start, X: held.X + held.Run.Width),
                        (false, _) => (Index: held.Run.End, X: held.X + held.Run.Width),
                    })
                    .AsEnumerable().DefaultIfEmpty((Index: -1, X: x)).MinBy(edge => MathF.Abs(edge.X - x)).Index, Over: -1)) switch {
                        var hit => new() { ClosestCodePointIndex = hit.Index, OverCodePointIndex = hit.Over, AltCaretPosition = hit.Index == End },
                    },
        };

        internal static (float Baseline, float Height) Measure(IEnumerable<Run> runs)
            => runs.Aggregate((Baseline: 0f, Descent: 0f), static (held, run) => {
                float leading = (((run.Metrics.Descent - run.Metrics.Ascent) * (run.Style.LineHeight - 1f)) + run.Metrics.Leading) / 2f;
                return (float.MaxNumber(held.Baseline, -run.Metrics.Ascent + run.Rise + leading), float.MaxNumber(held.Descent, run.Metrics.Descent - run.Rise + leading));
            }) switch { var metrics => (metrics.Baseline, metrics.Baseline + metrics.Descent) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Typesetting {

    // --- [RESOLUTION]

    private static readonly Style s_plain = new();
    private static readonly HashMap<FontVariant, (Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> s_variants = HashMap(
        (FontVariant.SuperScript, (new Feature(Tag.Parse("sups")), OpenTypeMetricsTag.SuperScriptEmYSize, OpenTypeMetricsTag.SuperScriptEmYOffset, 1f)),
        (FontVariant.SubScript, (new Feature(Tag.Parse("subs")), OpenTypeMetricsTag.SubScriptEmYSize, OpenTypeMetricsTag.SubScriptEmYOffset, -1f)));

    internal static TextStyle Resolve(Shaping shaping, Cascade cascade, RoleStyle style) {
        TextFace face = cascade.Theme.Face.Combine(style.Face);
        TextStyle resolved = new() {
            FontFamily = face.Family.IfNone(s_plain.FontFamily),
            FontSize = cascade.Theme.FontSize * style.Metrics[Metric.FontSize],
            FontWeight = face.Weight.Map(static weight => (int)weight).IfNone(s_plain.FontWeight),
            FontWidth = face.Width.IfNone(s_plain.FontWidth),
            FontItalic = face.Italic.IfNone(s_plain.FontItalic),
            Underline = face.Underline.IfNone(s_plain.Underline),
            StrikeThrough = face.StrikeThrough.IfNone(s_plain.StrikeThrough),
            LineHeight = face.LineHeight.IfNone(s_plain.LineHeight),
            TextColor = Colored(cascade, style),
            BackgroundColor = face.Background.Bind(color => cascade.Theme.Color(color, style)).IfNone(s_plain.BackgroundColor),
            HaloColor = face.Halo.Bind(halo => cascade.Theme.Color(halo.Color, style)).IfNone(s_plain.HaloColor),
            HaloWidth = face.Halo.Map(static halo => halo.Width).IfNone(s_plain.HaloWidth),
            HaloBlur = face.Halo.Map(static halo => halo.Blur).IfNone(s_plain.HaloBlur),
            LetterSpacing = face.LetterSpacing.IfNone(s_plain.LetterSpacing),
            TextDirection = face.Direction.IfNone(s_plain.TextDirection),
            ReplacementCharacter = face.Replacement.IfNone(s_plain.ReplacementCharacter),
            Features = toSeq(face.Features.AsIterable().Select(static feature => new Feature(feature.Key, feature.Value))),
            Variant = face.Variant.Filter(s_variants.ContainsKey),
            Variations = face.Variations,
            Palette = toSeq(face.Palette.AsIterable()).Choose(entry => cascade.Theme.Color(entry.Value, style).Map(color => new SKFontPaletteOverride { Index = entry.Key, Color = (uint)(SKColor)color })),
            Dark = cascade.Theme.States.Contains(StyleState.Dark),
            Stroked = face.Stroked,
        };
        return resolved with {
            Cell = (from primary in Some(shaping.Instance(shaping.Mapper.TypefaceFromStyle(resolved, ignoreFontVariants: false), resolved)).Filter(static primary => primary.IsFixedPitch)
                    let font = shaping.HarfBuzzFont(primary)
                    from zero in font.TryGetGlyph('0', out uint glyph) ? Some(glyph) : None
                    select font.GetHorizontalGlyphAdvance(zero) * PerUnit(primary, resolved.FontSize)).Filter(static width => width > 0f),
        };
    }

    private static SKColorF Colored(Cascade cascade, RoleStyle style)
        => cascade.Theme.Color(style.Text, style).Map(color => cascade.Theme.Legible(style, cascade.Background, color, Tone.Text)).IfNone(SKColors.Transparent);

    private static TextStyle SpanStyle(Shaping shaping, Cascade cascade, TextStyle face, Span span, int head)
        => (span switch {
            { Role.IsNone: true, States.IsEmpty: true } => face,
            _ => Resolve(shaping, cascade, cascade.Resolve(span.Role.IfNone(cascade.Enclosing.Role), span.States.Union(cascade.Enclosing.States))),
        }) with { Language = span.Language, Span = span.Part.Map(_ => head) };

    // --- [RUNS]

    private const int TextPresentation = 0xFE0E;
    private const int EmojiPresentation = 0xFE0F;

    private static readonly string[] s_emojiScript = ["und-Zsye"];

    private static Seq<(string Text, TextStyle Style)> FaceRuns(Shaping shaping, string text, TextStyle style, CultureInfo culture) {
        Font primary = shaping.HarfBuzzFont(shaping.Mapper.TypefaceFromStyle(style, ignoreFontVariants: false));
        return toSeq(Graphemes(text)
            .GroupAdjacent(segment => Fallback(text[segment.Start..segment.End], style, primary, culture),
                (face, segments) => (Text: text[segments[0].Start..segments[^1].End], Style: face.Map(fallback => style with { Fallback = fallback }).IfNone(style)))).Strict();
    }

    private static Option<SKTypeface> Fallback(string grapheme, TextStyle style, Font primary, CultureInfo culture) {
        Seq<int> points = toSeq(grapheme.EnumerateRunes()).Map(static rune => rune.Value).Strict();
        return (Some(points).Filter(static held => !held.Exists(static point => point is TextPresentation)).Bind(Presenting).Map(static point => (Tags: s_emojiScript, Point: point))
            | Some(points).Filter(held => held.Exists(point => !primary.TryGetGlyph(point, out uint _))).Bind(static held => held.Head).Map(point => (Tags: new[] { style.Language.IfNone(culture).Name }, Point: point)))
            .Bind(held => Optional(SKFontManager.Default.MatchCharacter(style.FontFamily, style.FontWeight, (int)style.FontWidth, style.FontItalic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright, held.Tags, held.Point)));
    }

    private static Option<int> Presenting(Seq<int> points)
        => points.Find(static point => UnicodeInfo.GetCharInfo(point).EmojiProperties is var held && held.HasFlag(EmojiProperties.EmojiPresentation) && !held.HasFlag(EmojiProperties.EmojiComponent))
        | points.Find(static point => point is EmojiPresentation)
        | points.Find(static point => UnicodeInfo.GetCharInfo(point).EmojiProperties.HasFlag(EmojiProperties.EmojiModifier))
        | points.Find(static point => UnicodeInfo.GetCharInfo(point).EmojiProperties.HasFlag(EmojiProperties.EmojiPresentation));

    private static Seq<(int Start, int End)> Graphemes(string text)
        => toSeq(SuperEnumerable.Generate((Start: 0, End: StringInfo.GetNextTextElementLength(text, 0)), prior => (prior.End, prior.End + StringInfo.GetNextTextElementLength(text, prior.End)))
            .TakeWhile(segment => segment.Start < text.Length)).Strict();

    // --- [SETS]

    internal static Typeset Set(Shaping shaping, View.Text text, Cascade cascade, TextStyle style, float width, CultureInfo culture) {
        TextBlock source = new() { FontMapper = shaping.Mapper, BaseDirection = culture.TextInfo.IsRightToLeft ? TextDirection.RTL : TextDirection.LTR };
        text.Placeholder.Filter(_ => text.Edited.IsNone && text.Content.Length is 0).Match(
                Some: placeholder => FaceRuns(shaping, placeholder, style with { TextColor = Colored(cascade, cascade.Resolve(StyleRole.Placeholder, cascade.Enclosing.States)) }, culture),
                None: () => text.Spans.AsEnumerable().Aggregate(Seq<(Span Span, int Head)>(), static (held, span) => held.Add((span, held.Last.Filter(prior => span.Part.IsSome && prior.Span.Part == span.Part).Map(static prior => prior.Head).IfNone(held.Count))))
                    .Bind(Seq<(string Text, TextStyle Style)> (held) => FaceRuns(shaping, held.Span.Text, SpanStyle(shaping, cascade, style, held.Span, held.Head), culture)))
            .Iter(run => source.AddText(run.Text, run.Style));
        Slice<int> context = source.CodePoints.AsSlice();
        BitArray unsafeBreaks = new(context.Length + 1);
        Seq<Typeset.Run> runs = toSeq(source.FontRuns).Map(run => Shaped(shaping, run.CodePoints, context, run.Start, (TextStyle)run.Style, shaping.Instance(run.Typeface, (TextStyle)run.Style), run.Direction, culture, unsafeBreaks: unsafeBreaks)).Strict();
        Seq<(int End, int Measure, bool Required)> breaks = Breaks();
        Lazy<Typeset.Run> mark = new(() => {
            Slice<int> points = new(Utf32Utils.ToUtf32("…"));
            TextStyle plain = style with { Span = None, Variant = None };
            SKTypeface face = FontFallback.GetFontRuns(points, shaping.Mapper.TypefaceFromStyle(plain, ignoreFontVariants: true)).First().Typeface;
            return Shaped(shaping, points, points, 0, plain, shaping.Instance(face, plain), source.BaseDirection, culture, FontRunKind.Ellipsis);
        });
        float minimum = text.MaxLines.Exists(static max => max is 1) ? mark.Value.Width
            : breaks.AsEnumerable().Window(2, static pair => (Start: pair[0].End, pair[1].Measure))
                .Select(segment => Width(Ranged(segment.Start, segment.Measure, segment.Measure))).Aggregate(0f, float.MaxNumber);
        float available = float.IsFinite(width) ? width : float.PositiveInfinity;
        Seq<(int Start, int End, Seq<Typeset.Run> Runs)> chunks = toSeq(LanguageExt.List.unfold((0, 0f, 0), (start, y, count) =>
            from first in Some(start)
            where first < source.Length && text.MaxLines.ForAll(max => count < max)
            let limit = breaks.Find(stop => stop.End > first && stop.Required).Map(static stop => stop.End).IfNone(source.Length)
            let choices = breaks.Filter(stop => stop.End > first && stop.End <= limit)
            let chosen = choices.Rev().Map(stop => (stop.End, Runs: Ranged(first, stop.End, stop.Measure))).Find(held => Width(held.Runs) <= available)
                .IfNone(() => Emergency(first, choices.Head.Map(static stop => stop.End).IfNone(limit)))
            let bottom = y + Typeset.Line.Measure(chosen.Runs).Height
            where !text.MaxHeight.Exists(max => bottom > max)
            select ((first, chosen.End, chosen.Runs), chosen.End, bottom, count + 1))).Strict();
        bool clipped = chunks.Last.Map(static chunk => chunk.End).IfNone(0) < source.Length || (text.MaxLines.Exists(static max => max is 1) && chunks.Exists(chunk => Width(chunk.Runs) > available));
        Seq<(int Start, int End, Seq<Typeset.Run> Runs)> plans = clipped
            ? toSeq(chunks.Zip(chunks.Scan(0f, static (height, chunk) => height + Typeset.Line.Measure(chunk.Runs).Height)).AsEnumerable()
                .Select(static (held, index) => (Chunk: held.First, Y: held.Second, Count: index + 1))).Rev()
                .Map(held => (Plan: Elision(held.Chunk), held.Y, held.Count))
                .Find(held => text.MaxHeight.ForAll(max => held.Y + Typeset.Line.Measure(held.Plan.Runs).Height <= max))
                .Map(held => chunks.Take(held.Count - 1).Add(held.Plan)).IfNone([])
            : chunks;
        float box = float.IsFinite(available) ? available : plans.AsEnumerable().Aggregate(0f, static (widest, plan) => float.MaxNumber(widest, Width(plan.Runs)));
        Seq<Typeset.Line> lines = plans.AsEnumerable().Aggregate(Seq<Typeset.Line>(), (held, plan) => held.Add(Positioned(plan, held.Last.Map(static line => line.Y + line.Metrics.Height).IfNone(0f))));
        return new Typeset(shaping, text, style, width, minimum,
            from range in text.Selected
            let selection = cascade.Resolve(StyleRole.Selection, [])
            from fill in selection.Solid
            from color in cascade.Theme.Color(fill, selection)
            select (range, color),
            source, lines, clipped || lines.Exists(line => line.Width > available));

        (int Start, int End, Seq<Typeset.Run> Runs) Elision((int Start, int End, Seq<Typeset.Run> Runs) chunk) {
            (int end, int measure) = text.MaxLines.Exists(static max => max is 1)
                ? breaks.Find(static stop => stop.Required).Map(static stop => (stop.End, stop.Measure)).IfNone((source.Length, source.Length))
                : (chunk.End, breaks.Find(stop => stop.End == chunk.End).Map(static stop => stop.Measure).IfNone(chunk.End));
            return (chunk.Start, end, Elided(Ranged(chunk.Start, end, measure).Filter(static run => run.Kind is not FontRunKind.TrailingWhitespace), mark.Value, available, text.MaxLines.Exists(static max => max is 1) ? (float)text.Truncation : 1f));
        }

        Seq<(int End, int Measure, bool Required)> Breaks() {
            BreakIterator iterator = shaping.LineBreaks(culture);
            iterator.SetText(source.ToString());
            return toSeq(SuperEnumerable.Generate(iterator.First(), _ => iterator.Next()).TakeWhile(static next => next != BreakIterator.Done).Select(source.CharacterToCodePointIndex)
                .Window(2, static pair => (At: pair[0], End: pair[1]))
                .Select(pair => (pair.End,
                    Measure: SuperEnumerable.Generate(pair.End, static measure => measure - 1).First(measure => measure <= pair.At
                        || UChar.GetIntPropertyValue(source.CodePoints[measure - 1], UProperty.Line_Break) is not (LineBreak.Space or LineBreak.CarriageReturn or LineBreak.LineFeed or LineBreak.NextLine or LineBreak.MandatoryBreak)),
                    Required: UChar.GetIntPropertyValue(source.CodePoints[pair.End - 1], UProperty.Line_Break) is LineBreak.CarriageReturn or LineBreak.LineFeed or LineBreak.NextLine or LineBreak.MandatoryBreak))
                .Prepend((0, 0, false))).Strict();
        }

        (int End, Seq<Typeset.Run> Runs) Emergency(int first, int last) {
            Seq<(int End, Seq<Typeset.Run> Runs)> choices = toSeq(runs.Bind(static run => run.Stops).Filter(stop => stop > first && stop <= last).Distinct().Order())
                .Map(stop => (End: stop, Runs: Ranged(first, stop, stop))).Strict();
            return choices.Rev().Find(held => Width(held.Runs) <= available).IfNone(() => choices[0]);
        }

        Seq<Typeset.Run> Ranged(int first, int last, int measure) {
            Slice<int> line = context.SubSlice(first - context.Start, last - first);
            return (from run in runs
                    where run.End > first && run.Text.Start < last
                    let start = Math.Max(first, run.Text.Start)
                    let stop = Math.Min(last, run.End)
                    let cut = Math.Clamp(measure, start, stop)
                    from piece in Seq((Begin: start, End: cut, Kind: FontRunKind.Normal), (Begin: cut, End: stop, Kind: FontRunKind.TrailingWhitespace))
                    where piece.Begin < piece.End
                    let direction = piece.Kind is FontRunKind.TrailingWhitespace ? source.BaseDirection : run.Direction
                    select direction != run.Direction || ((piece.Begin == first || piece.Begin != run.Text.Start) && unsafeBreaks[piece.Begin - context.Start])
                        || ((piece.End == last || piece.End != run.End) && unsafeBreaks[piece.End - context.Start]) || !run.HasBoundary(piece.Begin) || !run.HasBoundary(piece.End)
                        ? Shaped(shaping, context.SubSlice(piece.Begin - context.Start, piece.End - piece.Begin), line, piece.Begin - first, run.Style, run.Typeface, direction, culture, piece.Kind)
                        : run.Slice(piece.Begin, piece.End, piece.Kind)).Strict();
        }

        Seq<Typeset.Run> Elided(Seq<Typeset.Run> entries, Typeset.Run marker, float space, float headShare) {
            float budget = float.Max(0f, space - marker.Width);
            float headBudget = headShare is 0f ? 0f : budget * headShare;
            Seq<(int At, float Prefix, float Suffix)> stops = toSeq(entries.Bind(static run => run.Stops).Distinct().Order())
                .Map(stop => (At: stop,
                    Prefix: entries.AsEnumerable().Where(run => run.Text.Start < stop).Sum(run => run.Advance(run.Text.Start, Math.Min(stop, run.End))),
                    Suffix: entries.AsEnumerable().Where(run => run.End > stop).Sum(run => run.Advance(Math.Max(stop, run.Text.Start), run.End)))).Strict();
            return (from head in stops.Rev()
                    where head.Prefix <= headBudget
                    let prefix = entries.Filter(run => run.Text.Start < head.At).Map(run => run.Slice(run.Text.Start, Math.Min(head.At, run.End), run.Kind))
                    from tail in stops.Filter(stop => stop.At >= head.At)
                    where tail.Suffix <= budget - head.Prefix
                    let parts = prefix.Add(marker) + entries.Filter(run => run.End > tail.At).Map(run => run.Slice(Math.Max(tail.At, run.Text.Start), run.End, run.Kind))
                    let shaped = Joined(parts)
                    where Width(shaped) <= space
                    select shaped).Head.IfNone(Seq(marker));

            Seq<Typeset.Run> Joined(Seq<Typeset.Run> parts) {
                TextBlock display = new() { FontMapper = shaping.Mapper, BaseDirection = source.BaseDirection };
                parts.Iter(run => display.AddText(run.Text, run.Style));
                Seq<FontRun> directional = toSeq(display.FontRuns);
                Slice<int> displayed = display.CodePoints.AsSlice();
                return toSeq(from piece in parts.Zip(parts.Scan(0, static (offset, run) => offset + run.Text.Length)).AsEnumerable()
                             from run in directional.AsEnumerable()
                             where run.End > piece.Second && run.Start < piece.Second + piece.First.Text.Length
                             let begin = int.Max(piece.Second, run.Start)
                             let end = int.Min(piece.Second + piece.First.Text.Length, run.End)
                             select Shaped(shaping, piece.First.Text.SubSlice(begin - piece.Second, end - begin), displayed, begin,
                                 piece.First.Style, shaping.Instance(run.Typeface, piece.First.Style), run.Direction, culture, piece.First.Kind));
            }
        }

        Typeset.Line Positioned((int Start, int End, Seq<Typeset.Run> Runs) plan, float top) {
            float origin = (float.IsFinite(box) ? Alignment(text.Alignment, source.BaseDirection) * (box - Width(plan.Runs)) : 0f) - (source.BaseDirection is TextDirection.RTL ? plan.Runs.AsEnumerable().Where(static run => run.Kind is FontRunKind.TrailingWhitespace).Sum(static run => run.Width) : 0f);
            Seq<(TextDirection Direction, Seq<Typeset.Run> Runs, float Width)> groups = toSeq(plan.Runs.AsEnumerable().GroupAdjacent(static run => run.Direction,
                static (direction, members) => (direction, toSeq(members), members.Sum(static run => run.Width)))).Strict();
            float extent = groups.AsEnumerable().Sum(static group => group.Width);
            return new Typeset.Line(toSeq(
                from runGroup in groups.Zip(groups.Scan(0f, static (sum, directional) => sum + directional.Width)).AsEnumerable()
                let left = origin + (source.BaseDirection is TextDirection.LTR ? runGroup.Second : extent - runGroup.Second - runGroup.First.Width)
                from held in runGroup.First.Runs.Zip(runGroup.First.Runs.Scan(0f, static (sum, run) => sum + run.Width)).AsEnumerable()
                select (held.First, left + (runGroup.First.Direction is TextDirection.LTR ? held.Second : runGroup.First.Width - held.Second - held.First.Width))), plan.End, top);
        }
    }

    internal static float Width(IEnumerable<Typeset.Run> runs) => runs.Sum(static run => run.Kind is FontRunKind.TrailingWhitespace ? 0f : run.Width);

    private static float Alignment(TextAlignment alignment, TextDirection direction) => (alignment, direction) switch {
        (TextAlignment.Center, _) => 0.5f,
        (TextAlignment.Right, _) or (TextAlignment.Auto, TextDirection.RTL) => 1f,
        _ => 0f,
    };

    // --- [SHAPES]

    private static Typeset.Run Shaped(Shaping shaping, Slice<int> text, Slice<int> context, int offset, TextStyle style, SKTypeface typeface, TextDirection direction, CultureInfo culture, FontRunKind kind = FontRunKind.Normal, BitArray? unsafeBreaks = null) {
        Font font = shaping.HarfBuzzFont(typeface);
        return style.ReplacementCharacter is '\0' ? Natural() : Replacement();

        Typeset.Run Natural() {
            HarfBuzzSharp.Buffer buffer = shaping.Buffer;
            using Language language = new(style.Language.IfNone(culture).IetfLanguageTag);
            Option<(Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> variant = style.Variant.Bind(s_variants.Find);
            uint[] unfeatured = variant.IsSome ? GlyphIds(Shape([.. style.Features])) : [];
            ReadOnlySpan<GlyphInfo> infos = Shape([.. style.Features + variant.Map(static value => value.Feature).ToSeq()]);
            ReadOnlySpan<GlyphPosition> at = buffer.GetGlyphPositionSpan();
            bool same = variant.IsSome && unfeatured.AsSpan().SequenceEqual(GlyphIds(infos));
            float scale = PerUnit(typeface, style.FontSize);
            (float em, float raised) = (from value in variant
                                        where same
                                        from size in Position(font, value.Size)
                                        from rise in Position(font, value.Offset)
                                        select (Em: PerUnit(typeface, size), Rise: value.Direction * rise * scale)).IfNone((Em: 1f, Rise: 0f));
            using SKFont native = new(typeface, style.FontSize * em);
            ushort[] glyphs = new ushort[infos.Length];
            SKPoint[] positions = new SKPoint[infos.Length];
            int[] clusters = new int[infos.Length];
            float[] carets = new float[text.Length + 1];
            bool rtl = direction is TextDirection.RTL;
            float? cellWidth = style.Cell.ToNullable();
            float pen = 0f;
            for (int first = 0; first < infos.Length;) {
                int end = first + 1;
                while (end < infos.Length && infos[end].Cluster == infos[first].Cluster) end++;
                int cluster = (int)infos[first].Cluster - offset + text.Start;
                float opened = pen;
                for (int index = first; index < end; index++) {
                    glyphs[index] = (ushort)infos[index].Codepoint;
                    clusters[index] = cluster;
                    if (unsafeBreaks is not null && infos[index].GlyphFlags.HasFlag(GlyphFlags.UnsafeToBreak)) unsafeBreaks.Set(cluster - context.Start, value: true);
                    positions[index] = new SKPoint(pen + (at[index].XOffset * scale * em), -raised - (at[index].YOffset * scale * em));
                    pen += at[index].XAdvance is 0 && text[cluster - text.Start] is 0x2029 ? style.FontSize * 2f / 3f : at[index].XAdvance * scale * em;
                }

                float advance = pen + style.LetterSpacing - opened;
                float snapped = cellWidth is float cell && advance > 0f ? float.Max(1f, MathF.Round(advance / cell, MidpointRounding.ToEven)) * cell : advance;
                float shift = (snapped - advance) / 2f;
                for (int glyph = first; glyph < end; glyph++) {
                    SKPoint uncentered = positions[glyph];
                    positions[glyph] = new SKPoint(uncentered.X + shift, uncentered.Y);
                }

                pen = opened + snapped;
                int stop = rtl ? first is 0 ? text.Start + text.Length : (int)infos[first - 1].Cluster - offset + text.Start : end == infos.Length ? text.Start + text.Length : (int)infos[end].Cluster - offset + text.Start;
                carets.AsSpan(cluster - text.Start, stop - cluster).Fill(rtl ? pen : opened);
                first = end;
            }

            carets[^1] = rtl ? 0f : pen;
            return new Typeset.Run(text, style, typeface, direction, glyphs, positions, clusters, carets, native.Metrics, em, raised, kind);

            ReadOnlySpan<GlyphInfo> Shape(Feature[] features) {
                buffer.Reset();
                buffer.Flags = (offset is 0 ? BufferFlags.BeginningOfText : BufferFlags.Default)
                    | (offset + text.Length == context.Length ? BufferFlags.EndOfText : BufferFlags.Default);
                buffer.Direction = direction is TextDirection.RTL ? Direction.RightToLeft : Direction.LeftToRight;
                buffer.Language = language;
                buffer.AddUtf32(context.AsSpan(), offset, text.Length);
                buffer.GuessSegmentProperties();
                font.Shape(buffer, features);
                return buffer.GetGlyphInfoSpan();
            }
        }

        Typeset.Run Replacement() {
            font.TryGetGlyph(style.ReplacementCharacter, out uint glyph);
            float advance = (font.GetHorizontalGlyphAdvance(glyph) * PerUnit(typeface, style.FontSize)) + style.LetterSpacing;
            bool rightToLeft = direction is TextDirection.RTL;
            string value = Utf32Utils.FromUtf32(text);
            Utf32Buffer decoded = [with(value)];
            Seq<(int Start, int End)> graphemes = Graphemes(value).Map(held => (decoded.Utf16OffsetToUtf32Offset(held.Start), decoded.Utf16OffsetToUtf32Offset(held.End))).Strict();
            float[] boundaries = [.. graphemes.AsEnumerable().Index().SelectMany(held => Enumerable.Repeat((rightToLeft ? graphemes.Count - held.Index : held.Index) * advance, held.Item.End - held.Item.Start)), rightToLeft ? 0f : graphemes.Count * advance];
            using SKFont replacement = new(typeface, style.FontSize);
            return new Typeset.Run(text, style, typeface, direction,
                Enumerable.Repeat((ushort)glyph, graphemes.Count).ToArray(),
                Enumerable.Range(0, graphemes.Count).Select(index => new SKPoint(index * advance, 0f)).ToArray(),
                Enumerable.Range(0, graphemes.Count).Select(index => text.Start + graphemes[rightToLeft ? graphemes.Count - index - 1 : index].Start).ToArray(),
                boundaries, replacement.Metrics, Kind: kind);
        }

        static uint[] GlyphIds(ReadOnlySpan<GlyphInfo> infos) {
            uint[] glyphs = new uint[infos.Length];
            for (int index = 0; index < infos.Length; index++) glyphs[index] = infos[index].Codepoint;
            return glyphs;
        }
    }

    internal static Option<int> Position(Font font, OpenTypeMetricsTag tag) => font.OpenTypeMetrics.TryGetPosition(tag, out int units) ? Some(units) : None;

    internal static float PerUnit(SKTypeface typeface, float size) => size / typeface.UnitsPerEm;

    // --- [OUTLINES]

    internal static SKRect Bounds(Typeset set) {
        using SKTextBlobBuilder builder = new();
        GlyphRuns(set).ForEach(held => {
            (Typeset.Run run, SKPoint origin) = held;
            using SKFont font = new(run.Typeface, run.FontSize);
            SKRawRunBuffer<SKPoint> allocated = builder.AllocateRawPositionedRun(font, run.Glyphs.Length);
            run.Glyphs.Span.CopyTo(allocated.Glyphs);
            SKMatrix.CreateTranslation(origin.X, origin.Y).MapPoints(allocated.Positions, run.Positions.Span);
        });
        using SKTextBlob? blob = builder.Build();
        return blob?.Bounds ?? SKRect.Empty;
    }

    internal static SKPath Outline(Typeset set) {
        using SKPathBuilder builder = new();
        GlyphRuns(set).ForEach(held => {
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
        float baseline = set.At(Baseline.First).IfNone(0f);
        float length = measure.Length;
        GlyphRuns(set).ForEach(held => {
            (Typeset.Run run, SKPoint origin) = held;
            using SKPath? along = measure.GetSegment(offset + origin.X + run.Origin, length, startWithMoveTo: true);
            Optional(along).Iter(segment => {
                float[] widths = [.. MemoryMarshal.ToEnumerable(run.Positions).Select(static point => point.X).Append(run.Origin + run.Width).Window(2, static pair => pair[1] - pair[0])];
                SKPoint[] offsets = [.. MemoryMarshal.ToEnumerable(run.Positions).Select(point => new SKPoint(point.X - run.Origin, point.Y + origin.Y - baseline))];
                using SKFont font = new(run.Typeface, run.FontSize);
                builder.AddPathPositionedRun(run.Glyphs.Span, font, widths, offsets, segment);
            });
        });
        return Optional(builder.Build());
    }

    private static IEnumerable<(Typeset.Run Run, SKPoint Origin)> GlyphRuns(Typeset set) {
        float lean = Alignment(set.Text.Alignment, set.Source.BaseDirection);
        return from line in set.Lines.AsEnumerable()
               from held in line.Runs.AsEnumerable()
               where held.Run.Kind is not FontRunKind.TrailingWhitespace && held.Run.Glyphs.Length > 0
               select (held.Run, new SKPoint(held.X - held.Run.Origin + (held.Run.Style.LetterSpacing * lean), line.Y + line.Metrics.Baseline));
    }

    // --- [DRAWING]

    internal static void Paint(SKCanvas canvas, Typeset set, SKPoint origin, TextPaintOptions raster, SKColorF tint, Func<Typeset.Run, Option<SKTextBlob>> blobs) {
        using SKAutoCanvasRestore restore = new(canvas, doSave: true);
        canvas.Translate(origin);
        using SKPaint background = new();
        using SKPaint handle = new() { Color = raster.SelectionHandleColor };
        float scale = raster.SelectionHandleScale;
        (TextRange Range, SKColorF Color)? selection = set.Selection.ToNullable();
        (from line in set.Lines.AsEnumerable() from run in line.Runs.AsEnumerable() select (line.Y, line.Metrics.Height, run.Run, run.X)).ForEach(held => {
            (float top, float height, Typeset.Run run, float x) = held;
            if (run.Kind is FontRunKind.Normal && run.Style.BackgroundColor != SKColors.Transparent) {
                background.ColorF = run.Style.BackgroundColor;
                canvas.DrawRect(SKRect.Create(x, top, run.Width, height), background);
            }

            if (selection is not (TextRange selected, SKColorF color) || run.Kind is FontRunKind.Ellipsis || selected.Maximum <= run.Text.Start || selected.Minimum >= run.End) return;
            float startX = x + run.Caret(int.Max(run.Text.Start, selected.Minimum));
            float endX = x + run.Caret(int.Min(run.End, selected.Maximum));
            float bottom = top + height;
            background.ColorF = color;
            canvas.DrawRect(new SKRect(float.Min(startX, endX), top, float.Max(startX, endX), bottom), background);
            if (scale > 0f && selected.Minimum >= run.Text.Start && selected.Minimum < run.End) Handle(new SKPoint(startX, top));
            if (scale > 0f && selected.Maximum > run.Text.Start && selected.Maximum <= run.End) Handle(new SKPoint(endX, bottom));

            void Handle(SKPoint edge) {
                canvas.DrawRect(new SKRect(edge.X - scale, top, edge.X + scale, bottom), handle);
                canvas.DrawCircle(edge, 5f * scale, handle);
            }
        });
        using SKPaint fill = new() { IsAntialias = raster.Edging is not SKFontEdging.Alias };
        using SKPaint halo = new() { Style = SKPaintStyle.Stroke, StrokeCap = SKStrokeCap.Square, StrokeJoin = SKStrokeJoin.Round, IsAntialias = fill.IsAntialias };
        float alignment = Alignment(set.Text.Alignment, set.Source.BaseDirection);
        (from held in GlyphRuns(set) from blob in blobs(held.Run).ToSeq() select (held.Run, held.Origin, Blob: blob)).ForEach(held => {
            (Typeset.Run run, SKPoint at, SKTextBlob blob) = held;
            bool outlined = run.Style.HaloColor != SKColors.Transparent;
            fill.ColorF = run.Style.TextColor == set.Style.TextColor ? tint : run.Style.TextColor;
            fill.PathEffect = null;
            halo.ColorF = run.Style.HaloColor;
            halo.StrokeWidth = run.Style.HaloWidth;
            halo.PathEffect = null;
            using SKMaskFilter? blur = (outlined, run.Style.HaloBlur) switch { (true, > 0f and var sigma) => SKMaskFilter.CreateBlur(SKBlurStyle.Normal, sigma), _ => null };
            halo.MaskFilter = blur;
            if (outlined) canvas.DrawText(blob, at.X, at.Y, halo);
            canvas.DrawText(blob, at.X, at.Y, fill);
            if (run.Kind is not FontRunKind.Normal) return;
            float inset = run.Style.LetterSpacing * alignment;
            Decorated(run, blob, at - new SKPoint(inset, 0f), inset, outlined);
        });

        void Decorated(Typeset.Run run, SKTextBlob blob, SKPoint at, float inset, bool outlined) {
            float begin = run.Origin;
            float end = begin + run.Width;
            if (run.Style.StrikeThrough is not StrikeThroughStyle.None)
                Rule((run.Metrics.StrikeoutPosition ?? 0f) - run.Rise, float.Max(1f, run.Metrics.StrikeoutThickness ?? 1f), dashed: false);
            UnderlineStyle underline = run.Style.Underline;
            if (underline is UnderlineStyle.None) return;
            float thickness = float.Max(1f, run.Metrics.UnderlineThickness ?? 1f);
            float y = float.Max(1f, run.Metrics.UnderlinePosition ?? 0f) - run.Rise;
            Rule(y, underline is UnderlineStyle.ImeTargetConverted ? thickness * 2f : thickness, underline is UnderlineStyle.ImeInput or UnderlineStyle.ImeConverted,
                underline is UnderlineStyle.Gapped ? blob.GetIntercepts(y - (thickness / 2f), y + thickness) : []);

            void Rule(float position, float weight, bool dashed, ReadOnlySpan<float> intercepts = default) {
                using SKPathEffect? dash = dashed ? SKPathEffect.CreateDash([weight, weight], weight) : null;
                fill.PathEffect = dash;
                halo.PathEffect = dash;
                for (int index = 0; index <= intercepts.Length; index += 2)
                    Stroke(index is 0 ? begin : intercepts[index - 1] + inset + weight,
                        index == intercepts.Length ? end : intercepts[index] + inset - weight, position, weight);
            }

            void Stroke(float from, float to, float position, float weight) {
                if (from >= to) return;
                fill.StrokeWidth = weight;
                halo.StrokeWidth = weight + run.Style.HaloWidth;
                SKPoint start = new(at.X + from, at.Y + position);
                SKPoint finish = new(at.X + to, at.Y + position);
                if (outlined) canvas.DrawLine(start, finish, halo);
                canvas.DrawLine(start, finish, fill);
            }
        }
    }
}
