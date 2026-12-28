using System.Globalization;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Text;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record GlyphInk(SKColorF Color, UnderlineStyle Underline, StrikeThroughStyle StrikeThrough,
    Option<SKColorF> Ground, Option<(SKColorF Color, float Width, float Blur)> Halo) {
    internal bool InheritsColor { get; init; }
    internal Option<SKColorF> UnderlineColor { get; init; }
}

internal sealed record Inking(GlyphInk Plain, Seq<GlyphInk> Spans, Option<float> Outline, Option<((int Start, int End) Range, SKColorF Color)> Selection) {
    internal GlyphInk Of(GlyphRun run) => run.Source.Bind(index => Spans.At(index)).IfNone(Plain);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Typesetting {
    internal static (Passage Passage, Inking Inking) Composed(FontCollection fonts, Cascade cascade, View.Text text, Option<TextSelection> selection, CultureInfo culture) {
        RoleStyle style = cascade.Enclosing;
        (TextRun Run, GlyphInk Ink) inherited = Resolved(style);
        (TextRun Run, GlyphInk Ink) plain = (inherited.Run, inherited.Ink with { InheritsColor = true });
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
            Some: placeholder => Seq((plain.Run with { Text = placeholder, Face = plain.Run.Face with { Replacement = None } },
                inherited.Ink with { Color = Colored(cascade.Resolve(StyleRole.Placeholder, states)) })),
            None: () => Headed(text.Spans, clauses)
                .Map(held => Spanned(held, held.Span is { Role.IsNone: true, States.IsEmpty: true }
                    ? plain
                    : Resolved(cascade.Resolve(held.Span.Role.IfNone(style.Role), held.Span.States.Union(states))),
                    inputColor, convertedColor, targetColor))).Strict();
        return (new Passage(fonts, culture, plain.Run.Face, spans.Map(static span => span.Run).Strict(), new ParagraphStyle {
            Alignment = text.Alignment, MaxLines = text.MaxLines, MaxHeight = text.MaxHeight, Truncation = (float)text.Truncation,
        }), new Inking(plain.Ink, spans.Map(static span => span.Ink).Strict(), style.TextPaint.Outline,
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
        (TextRun Run, GlyphInk Ink) resolved, SKColorF inputColor, SKColorF convertedColor, SKColorF targetColor)
        => (resolved.Run with { Text = held.Span.Text, Language = held.Span.Language, Group = held.Span.Interaction.Map(_ => held.Head) },
            held.Clause.Match(
                Some: role => role switch {
                    ImeClauseRole.Input => resolved.Ink with { Underline = UnderlineStyle.ImeInput, UnderlineColor = Some(inputColor) },
                    ImeClauseRole.Converted => resolved.Ink with { Underline = UnderlineStyle.ImeConverted, UnderlineColor = Some(convertedColor) },
                    ImeClauseRole.TargetConverted => resolved.Ink with { Underline = UnderlineStyle.ImeTargetConverted, UnderlineColor = Some(targetColor) },
                },
                None: () => resolved.Ink));

    private static (TextRun Run, GlyphInk Ink) Resolved(RoleStyle style) {
        TextFace face = style.Type.Face.Combine(style.Face);
        float size = face.Size.IfNone(style.Type.Size);
        TextPaint paint = style.TextPaint;
        return (new TextRun("", face with {
            Size = size,
            LetterSpacing = face.LetterSpacing.IfNone(0f) + style.Type.Tracking * size,
            Palette = face.Palette || Some(new FontPalette {
                Dark = style.Phase.Has(StyleState.Dark),
                Colors = toHashMap(toSeq(paint.Palette.AsIterable()).Choose(entry => style.Color(entry.Value).Map(color => (entry.Key, (SKColor)color)))),
            }),
        }), new GlyphInk(Colored(style), face.Underline.IfNone(UnderlineStyle.None), face.StrikeThrough.IfNone(StrikeThroughStyle.None),
            paint.Background.Bind(style.Color),
            paint.Halo.Bind(halo => style.Color(halo.Color).Map(color => (color, halo.Width, halo.Blur)))));
    }

    private static SKColorF Colored(RoleStyle style) => style.Color(style.Text).IfNone(SKColors.Transparent);
}
