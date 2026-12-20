using System.Globalization;
using HarfBuzzSharp;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.Skia.Typography;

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
            Variant = face.Variant.Filter(static variant => TextRuns.Variant(variant).IsSome),
            Variations = face.Variations,
        };
        return resolved with {
            Cell = (from primary in Some(shaping.Instance(shaping.Typeface(resolved), resolved))
                .Filter(static primary => primary.IsFixedPitch)
                    let font = shaping.HarfBuzzFont(primary)
                    from zero in font.TryGetGlyph('0', out uint glyph) ? Some(glyph) : None
                    select font.GetHorizontalGlyphAdvance(zero) * TextRuns.PerUnit(primary, resolved.FontSize)).Filter(static width => width > 0f),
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
        HashSet<StyleState> states = style.Phase.Marks.TryAdd(style.Phase.Tone);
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

    private static SKColorF Colored(RoleStyle style) => style.Color(style.Text).IfNone(SKColors.Transparent);

    private static string Cased(string text, TextCase textCase, CultureInfo culture)
        => textCase.Switch(text, written: static held => held, upper: culture.TextInfo.ToUpper, lower: culture.TextInfo.ToLower);
}
