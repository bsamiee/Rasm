using System.Globalization;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Typography;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Skia.Text;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record GlyphInk(SKColorF Color, Option<SKColorF> Ground, Seq<(Shadow Shadow, SKColorF Color)> Shadows) {
    internal bool InheritsColor { get; init; }
    internal Option<SKColorF> UnderlineColor { get; init; }
}

internal sealed record Inking(GlyphInk Plain, Seq<GlyphInk> Spans, Option<Stroke> Outline, Option<((int Start, int End) Range, SKColorF Color)> Selection) {
    internal Seq<(Shadow Shadow, SKColorF Color)> Shadows => Plain.Cons(Spans).Bind(static ink => ink.Shadows).Distinct().Rev().Strict();

    internal GlyphInk Of(Option<int> run) => run.Bind(index => Spans.At(index)).IfNone(Plain);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Typesetting {
    internal static (TextLayout Laid, Inking Inking) Composed(FontCatalog fonts, Cascade cascade, View.Text text, Option<TextSelection> selection, CultureInfo culture,
        float width = float.PositiveInfinity) {
        RoleStyle style = cascade.Enclosing;
        (TextStyle Style, GlyphInk Ink) inherited = Resolved(style);
        (TextStyle Style, GlyphInk Ink) plain = (inherited.Style, inherited.Ink with { InheritsColor = true });
        Seq<ImeClause> clauses = selection.Filter(static held => held.HasMarkedText || !held.Clauses.IsEmpty).Map(static held => {
            Seq<int> stops = TextBoundaries.Graphemes(held.Text);
            return (held.Clauses.IsEmpty ? held.Marked.Map(static range => new ImeClause(range.Start, range.End, ImeClauseRole.Input)).ToSeq() : held.Clauses)
                .Filter(clause => clause.Start < clause.End && clause.End > 0 && clause.Start < held.Length)
                .Map(clause => clause with {
                    Start = TextBoundaries.Nearest(stops, clause.Start),
                    End = TextBoundaries.Nearest(stops, clause.End, after: true),
                }).Strict();
        }).IfNone([]);
        Map<int, ImeClause> indexed = clauses.Count > 1 && clauses.Zip(clauses.Tail).ForAll(static pair => pair.First.End <= pair.Second.Start)
            ? toMap(clauses.Map(static clause => (clause.Start, clause))) : [];
        HashSet<StyleState> states = style.Phase.Marks.TryAdd(style.Phase.Tone);
        Seq<(TextRun Run, GlyphInk Ink)> spans = text.Placeholder.Filter(_ => text.Spans.ForAll(static span => span.Text.Length is 0)).Match(
            Some: placeholder => Seq((new TextRun(placeholder, plain.Style with { Replacement = None }),
                inherited.Ink with { Color = Colored(cascade.Resolve(StyleRole.Placeholder, states)) })),
            None: () => clauses.IsEmpty && text.Spans.ForAll(static span => span.Interaction.IsNone)
                ? text.Spans.Filter(static span => span.Text.Length > 0).Map(span => Spanned(span, None, None))
                : Span.Pieces(text.Spans, clauses.Bind(static clause => Seq(clause.Start, clause.End))).Map(piece => Spanned(piece.Span, piece.Group, Clause(piece.Start)))).Strict();
        return (fonts.Layout(spans.Map(static span => span.Run), plain.Style, culture, new ParagraphStyle {
            Alignment = text.Alignment, KashidaShare = text.KashidaShare.Map(static share => (float)share),
            MaxLines = text.MaxLines, MaxHeight = text.MaxHeight, Truncation = (float)text.Truncation,
        }, width), new Inking(plain.Ink, spans.Map(static span => span.Ink).Strict(), style.TextPaint.Outline,
            from held in selection
            let chosen = cascade.Resolve(StyleRole.Selection, [])
            from fill in chosen.Solid
            from color in chosen.Color(fill)
            select (held.Range, color)));

        Option<ImeClauseRole> Clause(int offset)
            => (indexed.IsEmpty ? clauses.Find(clause => offset >= clause.Start && offset < clause.End)
                : indexed.FindExactOrPredecessor(offset).Map(static pair => pair.Value).Filter(clause => offset < clause.End)).Map(static clause => clause.Role);

        (TextRun Run, GlyphInk Ink) Spanned(Span span, Option<int> group, Option<ImeClauseRole> clause) {
            (TextStyle Style, GlyphInk Ink) resolved = span is { Role.IsNone: true, States.IsEmpty: true }
                ? plain : Resolved(cascade.Resolve(span.Role.IfNone(style.Role), span.States.Union(states)));
            (TextStyle textStyle, GlyphInk ink) = clause.Match(
                Some: role => role switch {
                    ImeClauseRole.Input => Underlined(UnderlineStyle.Dashed, Colored(cascade.Resolve(StyleRole.Quiet, states))),
                    ImeClauseRole.Converted => Underlined(UnderlineStyle.Solid, inherited.Ink.Color),
                    ImeClauseRole.TargetConverted => Underlined(UnderlineStyle.Thick, Colored(cascade.Resolve(StyleRole.Link, states))),
                },
                None: () => resolved);
            return (new TextRun(span.Text, textStyle) { Language = span.Language, Group = group }, ink);

            (TextStyle Style, GlyphInk Ink) Underlined(UnderlineStyle underline, SKColorF color)
                => (resolved.Style with { Underline = underline }, resolved.Ink with { UnderlineColor = color });
        }
    }

    private static (TextStyle Style, GlyphInk Ink) Resolved(RoleStyle style) {
        TextStyle textStyle = style.Type.TextStyle.Combine(style.TextStyle);
        float size = textStyle.Size.IfNone(style.Type.Size);
        TextPaint paint = style.TextPaint;
        return (textStyle with {
            Size = size,
            LetterSpacing = textStyle.LetterSpacing.IfNone(0f) + style.Type.Tracking * size,
            Palette = textStyle.Palette || Some(new FontPalette {
                Dark = style.Phase.Has(StyleState.Dark),
                Colors = toHashMap(toSeq(paint.Palette.AsIterable()).Choose(entry => style.Color(entry.Value).Map(color => (entry.Key, (SKColor)color)))),
            }),
        }, new GlyphInk(Colored(style), paint.Background.Bind(style.Color),
            style.Cast(paint.Shadows.IfNone([]).Filter(static shadow => !shadow.Inside))));
    }

    private static SKColorF Colored(RoleStyle style) => style.Color(style.Text).IfNone(SKColors.Transparent);
}
