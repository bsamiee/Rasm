using System.Globalization;
using Markdig;
using Markdig.Extensions.Tables;
using Markdig.Parsers;
using Markdig.Syntax;
using Markdig.Syntax.Inlines;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SuperLinq;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Decoration(int Line) {
    public Option<System.Range> Range { get; init; }
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    public Option<StyleRole> Glyph { get; init; }
    public Option<string> Help { get; init; }
}

public sealed record Folding(Seq<System.Range> Ranges, HashSet<Key> Closed, Func<Edit<HashSet<Key>>, IO<Unit>> Toggled);

public sealed record CodeView(Seq<string> Lines, Func<Seq<Key>, Part.Choice> Choice) {

    // --- [STATE]

    private static readonly View s_unmarked = new View.Box { Role = StyleRole.Status, Opacity = Fraction.MinValue };

    public Func<string, Seq<Span>> Tokens { get; init; } = static line => [line];
    public Seq<Decoration> Decorations { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Option<Folding> Folding { get; init; }
    public bool Wrap { get; init; }
    public bool Numbered { get; init; } = true;
    public HashSet<Key> Realized { get; init; }

    private Seq<System.Range> Folds => Folding.Map(folding => folding.Ranges.Map(range => Clamped(range, Lines.Count))).IfNone([]);

    // --- [DRAWING]

    public View Drawn(CultureInfo culture) {
        HashSet<int> hidden = Folding.Map(folding => toHashSet(Folds.Filter(fold => folding.Closed.Contains(Line(fold.Start.Value))).Bind(static fold => Spanned((fold.Start.Value + 1)..fold.End)))).IfNone([]);
        return Drawn(culture, toSeq(Range(0, Lines.Count)).Filter(line => !hidden.Contains(line)).Map(static line => Some(line)), None);
    }

    internal static System.Range Clamped(System.Range range, int length) {
        int start = int.Clamp(range.Start.GetOffset(length), 0, length);
        return start..int.Clamp(range.End.GetOffset(length), start, length);
    }

    internal static Seq<int> Spanned(System.Range lines) => lines.End.Value > lines.Start.Value ? toSeq(Range(lines.Start.Value, lines.End.Value - lines.Start.Value)) : [];

    internal static Func<Option<int>, View> Numbers(int count, CultureInfo culture) {
        View widest = new View.Text([count.ToString(culture)]) { Opacity = Fraction.MinValue };
        return number => new View.Overlay(widest, number.Map(at => (View)new View.Text([at.ToString(culture)]) { Align = new UnitPoint(Fraction.MaxValue, Fraction.Half) }).ToSeq());
    }

    // --- [ROWS]

    internal View Drawn(CultureInfo culture, Seq<Option<int>> shown, Option<Seq<Key>> follows) {
        Seq<Row<Option<int>>> rows = shown.Map((line, index) => new Row<Option<int>>(line, Line(line.IfNone(Lines.Count + index)), 0, None)).Strict();
        Part.Choice choice = Choice(rows.Map(static row => row.Key).Strict());
        ILookup<int, Decoration> marks = Decorations.ToLookup(static mark => mark.Line);
        HashSet<int> folds = toHashSet(Folds.Map(static fold => fold.Start.Value));
        bool glyphs = Decorations.Exists(static mark => mark.Glyph.IsSome);
        Func<Option<int>, View> number = Numbers(Lines.Count, culture);
        View body = Row.Drawn(rows, _ => choice, Lined, Realized, Wrap) with {
            Lift = Lift.Text(key => Optional(key as Key.Ordinal).Bind(line => Lines.At((int)line.Index))),
        };
        View vertical = new View.Scroll(PhysicalAxis.Vertical, body) { Follows = follows }.Grown;
        return Wrap ? vertical : new View.Scroll(PhysicalAxis.Horizontal, vertical).Grown;

        View Lined(Row<Option<int>> row) {
            Seq<Decoration> here = row.Item.ToSeq().Bind(line => toSeq(marks[line])).Strict();
            Seq<string> helps = here.Choose(static mark => mark.Help);
            Seq<View> gutter = (Numbered ? Seq(number(row.Item.Map(static at => at + 1))) : [])
                + (glyphs ? Seq(here.Find(static mark => mark.Glyph.IsSome).Map(static mark => (View)new View.Box { Role = mark.Glyph, States = mark.States }).IfNone(s_unmarked)) : [])
                + Folding.Map(folding => Disclosure.Chevron(
                    row.Item.Filter(folds.Contains).Map(_ => !folding.Closed.Contains(row.Key)),
                    row.Item.Map(_ => folding.Toggled(Edit.Of(EditPhase.Commit, folding.Closed.SymmetricExcept([row.Key])))))).ToSeq();
            return new View.Flex(PhysicalAxis.Horizontal, [
                new View.Flex(PhysicalAxis.Horizontal, gutter) {
                    Role = StyleRole.Gutter,
                    States = choice.Value.Holds(row.Key) ? [StyleState.Selected] : [],
                    Height = Sizing.Grow.Unit,
                    Sticks = Wrap ? None : Some(PhysicalAxis.Horizontal),
                },
                new View.Text(row.Item.Map(at => Spans(culture, Lines[at], here)).IfNone([])) { MaxLines = Wrap ? None : Some(1), Width = Sizing.Grow.Unit },
            ]) {
                Role = StyleRole.Line,
                Width = Sizing.Grow.Unit,
                States = toHashSet(here.Filter(static mark => mark.Range.IsNone).Bind(static mark => toSeq(mark.States))),
                Accessible = new Accessible { Help = helps.IsEmpty ? None : Some(string.Join('\n', helps)) },
            };
        }
    }

    private static Key.Ordinal Line(int index) => new((uint)index);

    private Seq<Span> Spans(CultureInfo culture, string text, Seq<Decoration> here) {
        Seq<(System.Range At, Option<StyleRole> Role, HashSet<StyleState> States)> over =
            (here.Choose(mark => mark.Range.Map(range => (At: Clamped(range, text.Length), mark.Role, mark.States)))
            + Find.Hits(text, culture).IfNone([]).Map(static hit => (At: hit, Role: Some(StyleRole.Mark), States: default(HashSet<StyleState>)))).Strict();
        Seq<Span> runs = Tokens(text).Filter(static run => run.Text.Length > 0);
        return over.IsEmpty ? runs : Overlaid(Span.Cut(runs, over.Bind(static mark => Seq(mark.At.Start.Value, mark.At.End.Value))).Strict());

        Seq<Span> Overlaid(Seq<Span> pieces)
            => pieces.Zip(pieces.Scan(0, static (at, piece) => at + piece.Text.Length)).Map(held =>
                over.Filter(mark => mark.At.Start.Value <= held.Second && mark.At.End.Value >= held.Second + held.First.Text.Length)
                    .Fold(held.First, static (piece, mark) => piece with { Role = mark.Role | piece.Role, States = piece.States.Union(mark.States) }));
    }
}

public sealed record Diff(Key Key, CodeView Original, CodeView Modified, Seq<(System.Range Original, System.Range Modified)> Hunks) {
    public View Drawn(CultureInfo culture) {
        (int originals, int modifieds) = (Original.Lines.Count, Modified.Lines.Count);
        (System.Range Original, System.Range Modified) origin = (0..0, 0..0);
        Seq<(System.Range Original, System.Range Modified)> edges = toSeq(Hunks
            .Map(hunk => (Original: CodeView.Clamped(hunk.Original, originals), Modified: CodeView.Clamped(hunk.Modified, modifieds)))
            .OrderBy(static hunk => hunk.Original.Start.Value)
            .ThenBy(static hunk => hunk.Modified.Start.Value))
            .Scan(origin, static (before, hunk) => (After(before.Original, hunk.Original), After(before.Modified, hunk.Modified)))
            .Add((originals..originals, modifieds..modifieds)).Strict();
        Seq<(Option<int> Left, Option<int> Right)> rows = edges.Zip(edges.Tail).Bind(static held =>
            Paired(held.First.Original.End..held.Second.Original.Start, held.First.Modified.End..held.Second.Modified.Start) + Paired(held.Second.Original, held.Second.Modified)).Strict();
        Option<Seq<Key>> linked = Some(Seq(Key));
        return new View.Flex(PhysicalAxis.Horizontal, [
            Changed(Original, static hunk => hunk.Original, StyleState.Faulted).Drawn(culture, rows.Map(static row => row.Left), linked),
            View.Divider(PhysicalAxis.Horizontal),
            Changed(Modified, static hunk => hunk.Modified, StyleState.Success).Drawn(culture, rows.Map(static row => row.Right), linked),
        ]) {
            Key = Key,
        }.Grown;

        static System.Range After(System.Range before, System.Range hunk) => int.Max(before.End.Value, hunk.Start.Value)..int.Max(before.End.Value, hunk.End.Value);

        static Seq<(Option<int> Left, Option<int> Right)> Paired(System.Range left, System.Range right)
            => toSeq(CodeView.Spanned(left).Map(static line => Some(line)).ZipLongest(CodeView.Spanned(right).Map(static line => Some(line)), static (from, to) => (Left: from, Right: to)));
    }

    private CodeView Changed(CodeView side, Func<(System.Range Original, System.Range Modified), System.Range> lines, StyleState change)
        => side with { Decorations = side.Decorations + Hunks.Bind(hunk => CodeView.Spanned(CodeView.Clamped(lines(hunk), side.Lines.Count))).Map(line => new Decoration(line) { States = [change] }) };
}

public sealed record Document(string Text) {

    // --- [STATE]

    public Option<Func<Uri, IO<Unit>>> Followed { get; init; }
    public Func<Option<string>, string, Seq<Span>> Tokens { get; init; } = static (_, line) => [line];

    // --- [DRAWING]

    private static readonly MarkdownPipeline s_pipeline = new MarkdownPipelineBuilder().UsePipeTables().Build();
    private static readonly Func<string, MarkdownDocument> s_parsed = memo<string, MarkdownDocument>(static text => MarkdownParser.Parse(text, s_pipeline));

    public View Drawn(CultureInfo culture) => Stacked(s_parsed(Text), culture);

    // --- [BLOCKS]

    private const string Bullet = "•";

    private View.Flex Stacked(ContainerBlock container, CultureInfo culture)
        => new(PhysicalAxis.Vertical, toSeq(container.AsEnumerable()).Choose(block => block switch {
            HeadingBlock heading => new View.Text(Inlines(heading.Inline)) { Role = heading.Level > 1 ? StyleRole.Headline : StyleRole.Title, Accessible = new Accessible { Role = AccessRole.Heading } },
            ParagraphBlock paragraph => new View.Text(Inlines(paragraph.Inline)) { Width = Sizing.Grow.Unit },
            CodeBlock code => Fenced(code),
            HtmlBlock html => new View.Text([html.Lines.ToString()]) { Role = StyleRole.Code, Width = Sizing.Grow.Unit },
            ThematicBreakBlock => View.Divider(PhysicalAxis.Vertical),
            LeafBlock leaf => new View.Text(Inlines(leaf.Inline)) { Width = Sizing.Grow.Unit },
            QuoteBlock quote => new View.Flex(PhysicalAxis.Horizontal, [View.Divider(PhysicalAxis.Horizontal), Stacked(quote, culture)]) { Role = StyleRole.Stack, Width = Sizing.Grow.Unit },
            ListBlock list => Listed(list, culture),
            Table table => Tabled(table, culture),
            ContainerBlock container => Stacked(container, culture),
            _ => Option<View>.None,
        })) { Role = StyleRole.Stack, Width = Sizing.Grow.Unit };

    private View.Flex Fenced(CodeBlock code) {
        Option<string> language = Optional(code as FencedCodeBlock).Bind(static fenced => Optional(fenced.Info)).Filter(static info => info.Length > 0);
        Seq<Span> spans = toSeq(code.Lines.Lines.Take(code.Lines.Count)).Map(line => Tokens(language, line.Slice.ToString())).Intersperse([new Span("\n")]).Flatten();
        return new View.Flex(PhysicalAxis.Vertical, [new View.Text(spans) { Role = StyleRole.Code }]) { Role = StyleRole.Section, Width = Sizing.Grow.Unit };
    }

    private View.Flex Listed(ListBlock list, CultureInfo culture) {
        int first = Optional(list.OrderedStart).Bind(parseInt).IfNone(1);
        return new View.Flex(PhysicalAxis.Vertical, toSeq(list.OfType<ListItemBlock>()).Map((item, index) => (View)new View.Flex(PhysicalAxis.Horizontal, [
            new View.Text([list.IsOrdered ? string.Create(culture, $"{first + index}{list.OrderedDelimiter}") : Bullet]),
            Stacked(item, culture),
        ]) { Role = StyleRole.Stack, Width = Sizing.Grow.Unit, Accessible = new Accessible { Role = AccessRole.ListItem } })) {
            Role = StyleRole.Stack,
            Width = Sizing.Grow.Unit,
            Accessible = new Accessible { Role = AccessRole.List },
        };
    }

    private View.Grid Tabled(Table table, CultureInfo culture) {
        Seq<TableColumnDefinition> columns = toSeq(table.ColumnDefinitions);
        return new View.Grid(new Tracks(columns.Map(static _ => (Sizing)Sizing.Fit.Content)), toSeq(table.OfType<TableRow>()).Map(row => toSeq(row.OfType<TableCell>()).Map(cell => (View)(Stacked(cell, culture) with {
            Role = row.IsHeader ? StyleRole.Header : StyleRole.Cell,
            Width = None,
            Align = new UnitPoint(columns.At(cell.ColumnIndex).Bind(static column => Optional(column.Alignment)).Map(static align => align switch {
                TableColumnAlign.Center => Fraction.Half,
                TableColumnAlign.Right => Fraction.MaxValue,
                _ => Fraction.MinValue,
            }).IfNone(Fraction.MinValue), Fraction.MinValue),
            Accessible = new Accessible { Role = AccessRole.GridCell },
        })))) {
            Accessible = new Accessible { Role = AccessRole.Grid },
        };
    }

    // --- [INLINES]

    private Seq<Span> Inlines(ContainerInline? container) => Optional(container).Map(held => Inlined(held, new Span(""))).IfNone([]);

    private Seq<Span> Inlined(ContainerInline container, Span style)
        => toSeq(container.AsEnumerable()).Bind(inline => inline switch {
            LiteralInline literal => Seq(style with { Text = literal.Content.ToString() }),
            CodeInline code => Seq(style with { Text = code.Content, Role = StyleRole.Code }),
            EmphasisInline emphasis => Inlined(emphasis, style with { Role = emphasis.DelimiterCount > 1 ? StyleRole.Strong : StyleRole.Emphasis }),
            LinkInline link => Inlined(link, Linked(style, link.Url)),
            AutolinkInline automatic => Seq(Linked(style with { Text = automatic.Url }, automatic.Url)),
            LineBreakInline line => Seq(style with { Text = line.IsHard ? "\n" : " " }),
            HtmlEntityInline entity => Seq(style with { Text = entity.Transcoded.ToString() }),
            HtmlInline html => Seq(style with { Text = html.Tag }),
            ContainerInline nested => Inlined(nested, style),
            _ => Seq<Span>(),
        });

    private Span Linked(Span style, string? url)
        => Uri.TryCreate(url, UriKind.RelativeOrAbsolute, out Uri? uri) ? style with { Role = StyleRole.Link, Part = Followed.Map(followed => (Part)new Part.Press(_ => followed(uri))) } : style;
}
