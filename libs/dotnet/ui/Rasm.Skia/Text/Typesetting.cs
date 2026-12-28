using System.Globalization;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;
using SuperLinq;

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
        Seq<ImeClause> clauses = selection.Match(
            Some: static held => held.Clauses.IsEmpty
                ? held.Marked.Map(static range => Seq(new ImeClause(range.Start, range.End, ImeClauseRole.Input))).IfNone([])
                : held.Clauses,
            None: static () => []);
        HashSet<StyleState> states = style.Phase.Marks.TryAdd(style.Phase.Tone);
        SKColorF inputColor = Colored(cascade.Resolve(StyleRole.Quiet, states));
        SKColorF convertedColor = inherited.Ink.Color;
        SKColorF targetColor = Colored(cascade.Resolve(StyleRole.Link, states));
        Seq<(TextRun Run, GlyphInk Ink)> spans = text.Placeholder.Filter(_ => text.Spans.ForAll(static span => span.Text.Length is 0)).Match(
            Some: placeholder => Seq((new TextRun(placeholder, plain.Style with { Replacement = None }),
                inherited.Ink with { Color = Colored(cascade.Resolve(StyleRole.Placeholder, states)) })),
            None: () => Headed(text.Spans, clauses)
                .Map(held => Spanned(held, held.Span is { Role.IsNone: true, States.IsEmpty: true }
                    ? plain
                    : Resolved(cascade.Resolve(held.Span.Role.IfNone(style.Role), held.Span.States.Union(states))),
                    inputColor, convertedColor, targetColor))).Strict();
        return (fonts.Layout(spans.Map(static span => span.Run), plain.Style, culture, new ParagraphStyle {
            Alignment = text.Alignment, KashidaShare = text.KashidaShare.Map(static share => (float)share),
            MaxLines = text.MaxLines, MaxHeight = text.MaxHeight, Truncation = (float)text.Truncation,
        }, width), new Inking(plain.Ink, spans.Map(static span => span.Ink).Strict(), style.TextPaint.Outline,
            from held in selection
            let chosen = cascade.Resolve(StyleRole.Selection, [])
            from fill in chosen.Solid
            from color in chosen.Color(fill)
            select (held.Range, color)));
    }

    private static Seq<(Span Span, int Head, Option<ImeClauseRole> Clause)> Headed(Seq<Span> spans, Seq<ImeClause> clauses) {
        Seq<(Span Span, int Head)> grouped = toSeq(spans.AsEnumerable().Index()
            .GroupAdjacent(static entry => (entry.Item.Interaction, entry.Item.Interaction.IsSome ? -1 : entry.Index),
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

    private static (TextRun Run, GlyphInk Ink) Spanned((Span Span, int Head, Option<ImeClauseRole> Clause) held,
        (TextStyle Style, GlyphInk Ink) resolved, SKColorF inputColor, SKColorF convertedColor, SKColorF targetColor) {
        (TextStyle textStyle, GlyphInk ink) = held.Clause.Match(
            Some: role => role switch {
                ImeClauseRole.Input => Underlined(UnderlineStyle.Dashed, inputColor),
                ImeClauseRole.Converted => Underlined(UnderlineStyle.Solid, convertedColor),
                ImeClauseRole.TargetConverted => Underlined(UnderlineStyle.Thick, targetColor),
            },
            None: () => resolved);
        return (new TextRun(held.Span.Text, textStyle) { Language = held.Span.Language, Group = held.Span.Interaction.Map(_ => held.Head) }, ink);

        (TextStyle Style, GlyphInk Ink) Underlined(UnderlineStyle underline, SKColorF color)
            => (resolved.Style with { Underline = underline }, resolved.Ink with { UnderlineColor = color });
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
