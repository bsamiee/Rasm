using System.Globalization;
using Markdig;
using Markdig.Extensions.Tables;
using Markdig.Parsers;
using Markdig.Syntax;
using Markdig.Syntax.Inlines;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using Rasm.UI.Typography;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DocumentView(string Markdown) : View.Component {

    // --- [STATE]

    private const string Bullet = "•";

    private static readonly MarkdownPipeline s_pipeline = new MarkdownPipelineBuilder().UseAdvancedExtensions().Build();

    public Option<Func<Uri, IO<Unit>>> Followed { get; init; }
    public Func<Option<string>, string, Seq<Span>> Tokens { get; init; } = static (_, line) => [line];

    // --- [DRAWING]

    public override View Drawn(Context context) => Stacked(MarkdownParser.Parse(Markdown, s_pipeline), context.Format.Culture);

    private View Stacked(ContainerBlock container, CultureInfo culture)
        => new View.Stack(PhysicalAxis.Vertical, toSeq(container.AsEnumerable()).Choose(block => block switch {
            HeadingBlock heading => Some<View>(new View.Text(Inlines(heading.Inline)) { Role = heading.Level > 1 ? TypeRole.Heading : TypeRole.Title, Spoken = Accessible.Derived with { Role = AccessRole.Heading } }),
            ParagraphBlock paragraph => Some<View>(new View.Text(Inlines(paragraph.Inline)).Stretched(PhysicalAxis.Horizontal)),
            CodeBlock code => Some(Fenced(code)),
            HtmlBlock html => Some<View>(new View.Text(html.Lines.ToString()) { Role = TypeRole.Code }.Stretched(PhysicalAxis.Horizontal)),
            ThematicBreakBlock => Some(View.Divider(PhysicalAxis.Vertical)),
            LeafBlock leaf => Some<View>(new View.Text(Inlines(leaf.Inline)).Stretched(PhysicalAxis.Horizontal)),
            QuoteBlock quote => Some<View>(new View.Stack(PhysicalAxis.Horizontal, View.Divider(PhysicalAxis.Horizontal), Stacked(quote, culture)).Stretched(PhysicalAxis.Horizontal)),
            ListBlock list => Some(Listed(list, culture)),
            Table table => Some(Tabled(table, culture)),
            ContainerBlock nested => Some(Stacked(nested, culture)),
            _ => None,
        })).Stretched(PhysicalAxis.Horizontal);

    private View Fenced(CodeBlock code)
        => new View.Stack(PhysicalAxis.Vertical, new View.Text(Fenced(code is FencedCodeBlock { Info: { Length: > 0 } info } ? Some(info) : None, toSeq(code.Lines.Lines.Take(code.Lines.Count)).Map(static line => line.Slice.ToString()))) {
            Role = TypeRole.Code,
        }) {
            Style = new(StyleRole.Section),
        }.Stretched(PhysicalAxis.Horizontal);

    private Seq<Span> Fenced(Option<string> language, Seq<string> lines) => lines.Map(line => Tokens(language, line)).Intersperse([new Span("\n")]).Flatten();

    private View Listed(ListBlock list, CultureInfo culture)
        => new View.Stack(PhysicalAxis.Vertical, toSeq(list.OfType<ListItemBlock>()).Map((item, index) => (View)new View.Stack(PhysicalAxis.Horizontal,
            new View.Text(list.IsOrdered ? string.Create(culture, $"{Optional(list.OrderedStart).Bind(parseInt).IfNone(1) + index}{list.OrderedDelimiter}") : Bullet),
            Stacked(item, culture)) {
            Spoken = Accessible.Derived with { Role = AccessRole.ListItem },
        }.Stretched(PhysicalAxis.Horizontal))) {
            Spoken = Accessible.Derived with { Role = AccessRole.List },
        }.Stretched(PhysicalAxis.Horizontal);

    private View Tabled(Table table, CultureInfo culture)
        => new View.Grid(new Tracks(toSeq(table.ColumnDefinitions).Map(static _ => Sizing.Content)), toSeq(table.OfType<TableRow>()).Map(row => toSeq(row.OfType<TableCell>()).Map(cell => (View)new View.Stack(PhysicalAxis.Vertical, Stacked(cell, culture)) {
            Style = new(row.IsHeader ? StyleRole.Header : StyleRole.Cell),
            Align = new UnitPoint(Optional(table.ColumnDefinitions.ElementAtOrDefault(cell.ColumnIndex)).Bind(static column => Optional(column.Alignment)).Map(static align => align switch {
                TableColumnAlign.Center => Fraction.Half,
                TableColumnAlign.Right => Fraction.MaxValue,
                _ => Fraction.MinValue,
            }).IfNone(Fraction.MinValue), Fraction.MinValue),
            Spoken = Accessible.Derived with { Role = AccessRole.GridCell },
        }))) {
            Spoken = Accessible.Derived with { Role = AccessRole.Grid },
        };

    // --- [INLINES]

    private Seq<Span> Inlines(ContainerInline? container) => Optional(container).Map(held => Inlined(held, new Span(string.Empty))).IfNone([]);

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
        => Uri.TryCreate(url, UriKind.RelativeOrAbsolute, out Uri? uri)
            ? style with { Role = StyleRole.Link, Part = Followed.Map(followed => (Part)new Part.Press(_ => followed(uri))) }
            : style;
}
