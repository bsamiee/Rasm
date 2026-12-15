using System.Globalization;
using Markdig;
using Markdig.Extensions.Abbreviations;
using Markdig.Extensions.Alerts;
using Markdig.Extensions.Footnotes;
using Markdig.Extensions.Mathematics;
using Markdig.Extensions.Tables;
using Markdig.Extensions.TaskLists;
using Markdig.Parsers;
using Markdig.Renderers.Html;
using Markdig.Syntax;
using Markdig.Syntax.Inlines;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using Rasm.UI.Typography;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DocumentView(string Markdown) : View.Component {

    // --- [STATE]

    private static readonly MarkdownPipeline s_pipeline = new MarkdownPipelineBuilder().UseAdvancedExtensions().Build();

    public Option<Func<Uri, IO<Unit>>> Followed { get; init; }
    public Func<Option<string>, string, Seq<Span>> Tokens { get; init; } = static (_, line) => [line];

    // --- [DRAWING]

    public override View Drawn(Context context) => Stacked(MarkdownParser.Parse(Markdown, s_pipeline), context.Format.Culture);

    private View Stacked(ContainerBlock container, CultureInfo culture)
        => new View.Stack(PhysicalAxis.Vertical, toSeq(container.AsEnumerable()).Choose(block => block switch {
            HeadingBlock heading => Some<View>(new View.Text(Inlines(heading.Inline, culture)) {
                Key = Optional(heading.GetAttributes().Id).Map(static id => (Key)new Key.Named(id)),
                Role = heading.Level > 1 ? TypeRole.Heading : TypeRole.Title,
                Spoken = Accessible.Derived with { Role = AccessRole.Heading },
            }),
            ParagraphBlock paragraph => Some<View>(new View.Text(Inlines(paragraph.Inline, culture)).Stretched(PhysicalAxis.Horizontal)),
            CodeBlock code => Some(Fenced(code)),
            HtmlBlock html => Some<View>(new View.Text(html.Lines.ToString()) { Role = TypeRole.Code }.Stretched(PhysicalAxis.Horizontal)),
            ThematicBreakBlock => Some(View.Divider(PhysicalAxis.Vertical)),
            LinkReferenceDefinition or Abbreviation => None,
            LeafBlock leaf => Some<View>(new View.Text(Inlines(leaf.Inline, culture)).Stretched(PhysicalAxis.Horizontal)),
            AlertBlock alert => Some(Quoted(alert, alert.Kind.ToString() switch {
                "TIP" => Some(StyleState.Good),
                "IMPORTANT" => Some(StyleState.Highlighted),
                "WARNING" => Some(StyleState.Warning),
                "CAUTION" => Some(StyleState.Refused),
                _ => Option<StyleState>.None,
            }, culture)),
            QuoteBlock quote => Some(Quoted(quote, None, culture)),
            ListBlock list => Some(Listed(list, culture)),
            Table table => Some(Tabled(table, culture)),
            LinkReferenceDefinitionGroup => None,
            FootnoteGroup footnotes => Some<View>(new View.Stack(PhysicalAxis.Vertical, View.Divider(PhysicalAxis.Vertical), Stacked(footnotes, culture)).Stretched(PhysicalAxis.Horizontal)),
            Footnote footnote => Some<View>(new View.Stack(PhysicalAxis.Horizontal,
                new View.Text(string.Create(culture, $"{footnote.Order}.")) { Role = TypeRole.Note },
                Stacked(footnote, culture)) {
                Key = Optional(footnote.Label).Map(static label => (Key)new Key.Named(label)),
            }.Stretched(PhysicalAxis.Horizontal)),
            ContainerBlock nested => Some(Stacked(nested, culture)),
            _ => None,
        })).Stretched(PhysicalAxis.Horizontal);

    private View Fenced(CodeBlock code)
        => new View.Stack(PhysicalAxis.Vertical, new View.Text(toSeq(code.Lines.Lines.Take(code.Lines.Count))
            .Map(line => Tokens(code is FencedCodeBlock { Info: { Length: > 0 } info } ? Some(info) : None, line.Slice.ToString()))
            .Intersperse([new Span("\n")])
            .Flatten()) {
            Role = TypeRole.Code,
        }) {
            Style = new(StyleRole.Section),
        }.Stretched(PhysicalAxis.Horizontal);

    private View Quoted(QuoteBlock quote, Option<StyleState> state, CultureInfo culture)
        => new View.Stack(PhysicalAxis.Horizontal,
            state.Map(static held => View.Divider(PhysicalAxis.Horizontal).WithState(held)).IfNone(static () => View.Divider(PhysicalAxis.Horizontal)),
            Stacked(quote, culture)).Stretched(PhysicalAxis.Horizontal);

    private View Listed(ListBlock list, CultureInfo culture)
        => new View.Stack(PhysicalAxis.Vertical, toSeq(list.OfType<ListItemBlock>()).Map(item => (View)new View.Stack(PhysicalAxis.Horizontal,
            new View.Text(list.IsOrdered ? string.Create(culture, $"{item.Order}{list.OrderedDelimiter}") : "\u2022"),
            Stacked(item, culture)) {
            Spoken = Accessible.Derived with { Role = AccessRole.ListItem },
        }.Stretched(PhysicalAxis.Horizontal))) {
            Spoken = Accessible.Derived with { Role = AccessRole.List },
        }.Stretched(PhysicalAxis.Horizontal);

    private View Tabled(Table table, CultureInfo culture)
        => new View.Grid(new Tracks(toSeq(table.ColumnDefinitions).Map(static column => column.Width switch {
            > 0f and var width => (Sizing)new Sizing.Share(Fraction.Clamped(width / 100f)),
            _ => Sizing.Content,
        })), toSeq(table.OfType<TableRow>()).Map(row => toSeq(row.OfType<TableCell>()).Map(cell => (View)new View.Stack(PhysicalAxis.Vertical, Stacked(cell, culture)) {
            Style = new(row.IsHeader ? StyleRole.Header : StyleRole.Cell),
            Sizing = BoxSizing.Content with { Span = new CellSpan(int.Max(1, cell.ColumnSpan), int.Max(1, cell.RowSpan)) },
            Align = new UnitPoint(Optional(table.ColumnDefinitions.ElementAtOrDefault(cell.ColumnIndex)).Map(static column => column.Alignment switch {
                TableColumnAlign.Center => Fraction.Half,
                TableColumnAlign.Right => Fraction.MaxValue,
                _ => Fraction.MinValue,
            }).IfNone(Fraction.MinValue), Fraction.MinValue),
            Spoken = Accessible.Derived with { Role = AccessRole.GridCell },
        }))) {
            Spoken = Accessible.Derived with { Role = AccessRole.Grid },
        };

    // --- [INLINES]

    private Seq<Span> Inlines(ContainerInline? container, CultureInfo culture) => Optional(container).Map(held => Inlined(held, new Span(string.Empty), culture)).IfNone([]);

    private Seq<Span> Inlined(ContainerInline container, Span style, CultureInfo culture)
        => toSeq(container.AsEnumerable()).Bind(inline => inline switch {
            LiteralInline literal => Seq(style with { Text = literal.Content.ToString() }),
            CodeInline code => Seq(style with { Text = code.Content, Role = StyleRole.Code }),
            MathInline math => Seq(style with { Text = math.Content.ToString(), Role = StyleRole.Code }),
            TaskList task => Seq(style with { Text = task.Checked ? "\u2611 " : "\u2610 " }),
            FootnoteLink footnote => Seq(style with {
                Text = footnote.IsBackLink ? "\u21a9" : string.Create(culture, $"[{footnote.Footnote.Order}]"),
                Role = StyleRole.Link,
                States = footnote.IsBackLink ? [] : [StyleState.Highlighted],
            }),
            AbbreviationInline abbreviation => Optional(abbreviation.Abbreviation).Bind(static held => Optional(held.Label)).Map(label => Seq(style with { Text = label })).IfNone([]),
            EmphasisInline emphasis => Inlined(emphasis, style with {
                Role = (emphasis.DelimiterChar, emphasis.DelimiterCount) switch {
                    ('=', _) => StyleRole.Mark,
                    ('*' or '_', > 1) => StyleRole.Strong,
                    _ => StyleRole.Emphasis,
                },
            }, culture),
            LinkInline link => Inlined(link, Linked(style, link.Url), culture),
            AutolinkInline automatic => Seq(Linked(style with { Text = automatic.Url }, automatic.Url)),
            LineBreakInline line => Seq(style with { Text = line.IsHard ? "\n" : " " }),
            HtmlEntityInline entity => Seq(style with { Text = entity.Transcoded.ToString() }),
            HtmlInline html => Seq(style with { Text = html.Tag }),
            ContainerInline nested => Inlined(nested, style, culture),
            _ => Seq<Span>(),
        });

    private Span Linked(Span style, string? url)
        => Uri.TryCreate(url, UriKind.RelativeOrAbsolute, out Uri? uri)
            ? style with { Role = StyleRole.Link, Part = Followed.Map(followed => (Part)new Part.Press(_ => followed(uri))) }
            : style;
}
