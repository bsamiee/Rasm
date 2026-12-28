using System.Globalization;
using HarfBuzzSharp;
using Meziantou.Framework;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record GlyphInk(SKColorF Color, UnderlineStyle Underline, StrikeThroughStyle StrikeThrough,
    Option<SKColorF> Ground, Option<(SKColorF Color, float Width, float Blur)> Halo) {
    internal bool InheritsColor { get; init; }
    internal Option<SKColorF> UnderlineColor { get; init; }
}

internal sealed record Inking(GlyphInk Plain, Seq<GlyphInk> Spans, Option<float> Stroked, Option<((int Start, int End) Range, SKColorF Color)> Selection) {
    internal GlyphInk Of(Typeset.Run run) => run.Style.Ordinal.Bind(index => Spans.At(index)).IfNone(Plain);
}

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
    internal Option<CultureInfo> Language { get; init; }
    internal Option<Script> Script { get; init; }
    internal Option<float> Cell { get; init; }
    internal Option<(int Columns, float Column)> Tab { get; init; }
    internal Option<int> Ordinal { get; init; }
    internal Option<int> Part { get; init; }
    internal TextCase Case { get; init; } = TextCase.Written;

    internal SKFontStyleSlant Slant => FontItalic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Typesetting {
    private const float DefaultFontSize = 16f;
    private const float DefaultLineHeight = 1f;

    internal static TextStyle Face(Shaping shaping, TextFace face, float size, float tracking, Func<ColorValue, Option<SKColorF>>? palette = null, bool dark = false) {
        using Shaping.Scope scope = shaping.Borrow();
        float points = face.Size.IfNone(size > 0f ? size : DefaultFontSize);
        Func<ColorValue, Option<SKColorF>> resolve = palette ?? (static value => value.Literal.Map(static color => color.ToSKColorF()));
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
            Variant = face.Variant.Filter(static variant => TextRuns.Variant(variant).IsSome),
            Variations = face.Variations,
            Palette = toSeq(face.Palette.AsIterable()).Choose(entry => resolve(entry.Value)
                .Map(color => new SKFontPaletteOverride { Index = entry.Key, Color = (uint)(SKColor)color })).Strict(),
            Dark = dark,
        };
        SKTypeface primary = shaping.Instance(shaping.Typeface(resolved), resolved);
        Font font = shaping.HarfBuzzFont(primary);
        return resolved with {
            Cell = primary.IsFixedPitch ? Advance('0') : None,
            Tab = from columns in face.Tab.Filter(static columns => columns > 0)
                  from space in Advance(' ')
                  let column = space + resolved.LetterSpacing
                  where column > 0f
                  select (columns, column),
        };

        Option<float> Advance(char symbol)
            => (font.TryGetGlyph(symbol, out uint glyph) ? Some(font.GetHorizontalGlyphAdvance(glyph) * TextRuns.PerUnit(primary, points)) : None).Filter(static width => width > 0f);
    }

    internal static (Passage Passage, Inking Inking) Composed(Shaping shaping, Cascade cascade, View.Text text, Option<TextSelection> selection, CultureInfo culture) {
        RoleStyle style = cascade.Enclosing;
        (TextStyle Face, GlyphInk Ink) inherited = Resolved(shaping, style);
        (TextStyle Face, GlyphInk Ink) plain = (inherited.Face, inherited.Ink with { InheritsColor = true });
        Seq<ImeClause> clauses = selection.Match(
            Some: static held => held.Clauses.IsEmpty
                ? held.Marked.Map(static range => Seq(new ImeClause(range.Start, range.End, ImeClauseRole.Input))).IfNone([])
                : held.Clauses,
            None: static () => []);
        HashSet<StyleState> states = style.Phase.Marks.TryAdd(style.Phase.Tone);
        SKColorF inputColor = Colored(cascade.Resolve(StyleRole.Quiet, states));
        SKColorF convertedColor = inherited.Ink.Color;
        SKColorF targetColor = Colored(cascade.Resolve(StyleRole.Link, states));
        Seq<(string Text, TextStyle Style, GlyphInk Ink)> spans = text.Placeholder.Filter(_ => text.Spans.ForAll(static span => span.Text.Length is 0)).Match(
            Some: placeholder => Seq((placeholder, plain.Face with { Ordinal = 0, ReplacementCharacter = '\0' },
                inherited.Ink with { Color = Colored(cascade.Resolve(StyleRole.Placeholder, states)) })),
            None: () => Headed(text.Spans, clauses)
                .Map((held, index) => Spanned(held, index, held.Span is { Role.IsNone: true, States.IsEmpty: true }
                    ? plain
                    : Resolved(shaping, cascade.Resolve(held.Span.Role.IfNone(style.Role), held.Span.States.Union(states))),
                    inputColor, convertedColor, targetColor))).Strict();
        return (new Passage(shaping, culture, plain.Face, spans.Map(static span => (span.Text, span.Style))
            .Strict(), new ParagraphStyle { Alignment = text.Alignment, MaxLines = text.MaxLines, MaxHeight = text.MaxHeight, Truncation = text.Truncation }),
            new Inking(plain.Ink, spans.Map(static span => span.Ink).Strict(), style.Face.Stroked | style.Type.Face.Stroked,
                from held in selection
                let chosen = cascade.Resolve(StyleRole.Selection, [])
                from fill in chosen.Solid
                from color in chosen.Color(fill)
                select (held.Range, color)));
    }

    internal static (string RawText, Seq<(int Start, int Length, TextStyle Style)> RawStyles,
        string DisplayText, Seq<(int Start, int Length, TextStyle Style)> DisplayStyles, int[]? ToDisplay, int[]? ToSource) Display(Passage passage) {
        string rawText = string.Concat(passage.Faces.Map(static face => face.Text));
        Option<(int Columns, float Column)> tab = passage.Style.Tab.Filter(_ => rawText.Contains('\t', StringComparison.Ordinal));
        Seq<(string Text, TextStyle Style)> faces = passage.Faces.Filter(static face => face.Text.Length > 0)
            .Map(face => (face.Text, face.Style with { Tab = face.Style.ReplacementCharacter is '\0' ? tab : None })).Strict();
        Seq<(int Start, int Length, TextStyle Style)> rawStyles = Located(faces);
        if (!faces.Exists(static face => face.Style.Case != TextCase.Written))
            return (rawText, rawStyles, rawText, rawStyles, null, null);
        Seq<(string Raw, string Shown, TextStyle Style, CultureInfo Culture)> rows = faces.Map(face => {
            CultureInfo lang = face.Style.Language.IfNone(passage.Culture);
            return (face.Text, Cased(face.Text, face.Style.Case, lang), face.Style, lang);
        }).Strict();
        string displayText = string.Concat(rows.Map(static row => row.Shown));
        Seq<(int Start, int Length, TextStyle Style)> displayStyles = Located(rows.Map(static row => (row.Shown, row.Style)));
        Seq<(int Source, int Display)> spans = rows.Bind(static row => {
            if (ReferenceEquals(row.Raw, row.Shown) || !row.Raw.AsSpan().ContainsAnyExceptInRange('\0', '\u007f'))
                return Seq((row.Raw.Length, row.Shown.Length));
            Seq<int> edges = Shaping.GraphemeBreaks(row.Raw);
            return edges.Zip(edges.Tail, (first, last) => (last - first, Cased(row.Raw[first..last], row.Style.Case, row.Culture).Length));
        }).Strict();
        if (spans.ForAll(static span => span.Source == span.Display))
            return (rawText, rawStyles, displayText, displayStyles, null, null);
        int[] toDisplay = new int[rawText.Length + 1];
        int[] toSource = new int[displayText.Length + 1];
        (int rawAt, int dispAt) = (0, 0);
        foreach ((int source, int display) in spans) {
            if (source == display)
                for (int index = 0; index < source; index++)
                    (toDisplay[rawAt + index], toSource[dispAt + index]) = (dispAt + index, rawAt + index);
            else {
                toDisplay.AsSpan(rawAt, source).Fill(dispAt);
                toSource.AsSpan(dispAt, display).Fill(rawAt);
            }

            (rawAt, dispAt) = (rawAt + source, dispAt + display);
        }

        (toDisplay[rawText.Length], toSource[displayText.Length]) = (displayText.Length, rawText.Length);
        return (rawText, rawStyles, displayText, displayStyles, toDisplay, toSource);

        static Seq<(int Start, int Length, TextStyle Style)> Located(Seq<(string Text, TextStyle Style)> runs)
            => runs.Filter(static run => run.Text.Length > 0)
                .Offsets(0, static (offset, run) => offset + run.Text.Length, static (run, start) => (start, run.Text.Length, run.Style)).Strict();
    }

    private static string Cased(string text, TextCase textCase, CultureInfo culture)
        => textCase.Switch((text, culture.Name),
            written: static held => held.text,
            upper: static held => UnicodeCaseMapping.ToUpper(held.text, held.Name),
            lower: static held => UnicodeCaseMapping.ToLower(held.text, held.Name));

    private static Seq<(Span Span, int Head, Option<ImeClauseRole> Clause)> Headed(Seq<Span> spans, Seq<ImeClause> clauses) {
        Seq<(Span Span, int Head)> grouped = toSeq(spans.AsEnumerable().Index()
            .GroupAdjacent(static entry => (entry.Item.Part, entry.Item.Part.IsSome ? -1 : entry.Index),
                static (_, group) => group.Select(entry => (entry.Item, group[0].Index)))
            .SelectMany(identity));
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
        int index, (TextStyle Face, GlyphInk Ink) resolved, SKColorF inputColor, SKColorF convertedColor, SKColorF targetColor)
        => (held.Span.Text,
            resolved.Face with { Language = held.Span.Language, Ordinal = index, Part = held.Span.Part.Map(_ => held.Head) },
            held.Clause.Match(
                Some: role => role switch {
                    ImeClauseRole.Input => resolved.Ink with { Underline = UnderlineStyle.ImeInput, UnderlineColor = Some(inputColor) },
                    ImeClauseRole.Converted => resolved.Ink with { Underline = UnderlineStyle.ImeConverted, UnderlineColor = Some(convertedColor) },
                    ImeClauseRole.TargetConverted => resolved.Ink with { Underline = UnderlineStyle.ImeTargetConverted, UnderlineColor = Some(targetColor) },
                },
                None: () => resolved.Ink));

    private static (TextStyle Face, GlyphInk Ink) Resolved(Shaping shaping, RoleStyle style) {
        TextFace face = style.Type.Face.Combine(style.Face);
        TextStyle resolved = Face(shaping, face, style.Type.Size, style.Type.Tracking, style.Color, style.Phase.Has(StyleState.Dark)) with { Case = style.Type.Case };
        return (resolved, new GlyphInk(Colored(style), face.Underline.IfNone(UnderlineStyle.None), face.StrikeThrough.IfNone(StrikeThroughStyle.None),
            face.Background.Bind(style.Color),
            face.Halo.Bind(halo => style.Color(halo.Color).Map(color => (color, halo.Width, halo.Blur)))));
    }

    private static SKColorF Colored(RoleStyle style) => style.Color(style.Text).IfNone(SKColors.Transparent);
}
