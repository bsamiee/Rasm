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
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SuperLinq;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LineMark(int Line) {
    public Option<System.Range> Range { get; init; }
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    public Option<StyleRole> Glyph { get; init; }
    public Option<string> Help { get; init; }
}

public sealed record CodeView(Seq<string> Lines) : View.Component {

    // --- [STATE]

    public Func<string, Seq<Span>> Tokens { get; init; } = static line => [line];
    public Seq<LineMark> Marks { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Seq<System.Range> Folds { get; init; }
    public Option<Bound<HashSet<Key>>> Closed { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public bool Wrap { get; init; }
    public bool Numbered { get; init; } = true;

    private Seq<System.Range> Clamped => Folds.Map(fold => Bounded(fold, Lines.Count));

    private HashSet<Key> Shut => Closed.Bind(static closed => closed.Value).IfNone([]);

    // --- [DRAWING]

    public override View Drawn(Context context)
        => Listed(context, toSeq(Enumerable.Except(Spanned(0..Lines.Count), Clamped.Filter(fold => Shut.Contains(Grips.Keyed(fold.Start.Value))).Bind(static fold => Spanned((fold.Start.Value + 1)..fold.End))))
            .Map(static line => Some(line)), None);

    internal View Listed(Context context, Seq<Option<int>> shown, Option<Seq<Key>> follows) {
        HashMap<int, Seq<LineMark>> marks = toHashMap(Marks.GroupBy(static mark => mark.Line).Select(static group => (group.Key, toSeq(group))));
        Seq<(Key Key, Option<int> Line, Seq<LineMark> Marks)> rows = shown
            .Map((line, index) => (Key: Grips.Keyed(line.IfNone(Lines.Count + index)), Line: line, Marks: line.Bind(at => marks.Find(at)).IfNone([])))
            .Strict();
        HashMap<Key, (Key Key, Option<int> Line, Seq<LineMark> Marks)> keyed = toHashMap(rows.Map(static row => (row.Key, row)));
        Seq<Key> keys = rows.Map(static row => row.Key);
        View.List list = new Part.Choose(keys, Chosen).Listed(PhysicalAxis.Vertical, key => Lined(context, keyed[key]));
        View vertical = new View.Scroll(PhysicalAxis.Vertical, list with {
            Behavior = list.Behavior with { Lift = Lift.Text(key => keyed.Find(key).Bind(static row => row.Line).Map(at => Lines[at])) },
        }) {
            Rules = new ScrollRules { Follows = follows },
        }.Grown;
        return Wrap ? vertical : new View.Scroll(PhysicalAxis.Horizontal, vertical).Grown;
    }

    private View Lined(Context context, (Key Key, Option<int> Line, Seq<LineMark> Marks) row)
        => new View.Stack(PhysicalAxis.Horizontal,
            new View.Stack(PhysicalAxis.Horizontal,
                (Numbered ? Seq(Numbers(Lines.Count, context.Format.Culture)(row.Line.Map(static at => at + 1))) : [])
                + (Marks.Exists(static mark => mark.Glyph.IsSome)
                    ? Seq(row.Marks.Find(static mark => mark.Glyph.IsSome).Map(static mark => (View)new View.Layers { Style = new(mark.Glyph) { States = mark.States } })
                        .IfNone(static () => new View.Layers { Style = new(StyleRole.Status) { Opacity = Fraction.MinValue } }))
                    : [])
                + (Folds.IsEmpty
                    ? []
                    : Seq(Outline.Chevron(
                        row.Line.Filter(line => Clamped.Exists(fold => fold.Start.Value == line)).Map(_ => !Shut.Contains(row.Key)),
                        row.Line.Bind(_ => Closed.Filter(static closed => closed.Settable)).Map(closed => closed.Write(EditPhase.Commit, Shut.SymmetricExcept([row.Key]))))))) {
                Style = new(StyleRole.Gutter) { States = Chosen.Bind(static chosen => chosen.Value).Exists(chosen => chosen.Holds(row.Key)) ? [StyleState.Chosen] : [] },
                Sizing = new BoxSizing(Sizing.Content, Sizing.Fill) { Sticks = Wrap ? None : Some(PhysicalAxis.Horizontal) },
            },
            new View.Text(row.Line.Map(at => Lines[at])
                .Map(text => Find.Marked(text, Tokens(text), row.Marks.Choose(mark => mark.Range.Map(range => (Bounded(range, text.Length), mark.Role, mark.States))), context.Format.Culture))
                .IfNone([])) {
                Role = TypeRole.Code,
                Layout = new TextLayout { MaxLines = Wrap ? None : Some(1) },
            }.Stretched(PhysicalAxis.Horizontal)) {
            Style = new(StyleRole.Line) { States = toHashSet(row.Marks.Filter(static mark => mark.Range.IsNone).Bind(static mark => toSeq(mark.States))) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Help = Accessible.Joined(row.Marks.Choose(static mark => mark.Help)) },
        };

    // --- [LINES]

    internal static System.Range Bounded(System.Range range, int length) {
        int start = int.Clamp(range.Start.GetOffset(length), 0, length);
        return start..int.Clamp(range.End.GetOffset(length), start, length);
    }

    internal static Seq<int> Spanned(System.Range lines) => lines.End.Value > lines.Start.Value ? toSeq(Range(lines.Start.Value, lines.End.Value - lines.Start.Value)) : [];

    internal static Func<Option<int>, View> Numbers(int count, CultureInfo culture)
        => number => new View.Layers(
            new View.Text(count.ToString(culture)) { Style = Style.None with { Opacity = Fraction.MinValue } },
            new View.Stack(PhysicalAxis.Horizontal, number.Map(at => (View)new View.Text(at.ToString(culture))).ToSeq()) { Align = new UnitPoint(Fraction.MaxValue, Fraction.Half) }.Grown);
}

public sealed record Diff(CodeView Original, CodeView Modified, Seq<(System.Range Original, System.Range Modified)> Hunks) : View.Component {
    public override View Drawn(Context context) => Paired(context, Aligned(Edges(Original.Lines.Count, Modified.Lines.Count)));

    private View Paired(Context context, Seq<(Option<int> Left, Option<int> Right)> rows)
        => new View.Stack(PhysicalAxis.Horizontal,
            Changed(Original, static hunk => hunk.Original, StyleState.Refused).Listed(context, rows.Map(static row => row.Left), Key.Map(static key => Seq(key))),
            View.Divider(PhysicalAxis.Horizontal),
            Changed(Modified, static hunk => hunk.Modified, StyleState.Good).Listed(context, rows.Map(static row => row.Right), Key.Map(static key => Seq(key)))) {
            Gap = Gap.Row,
        }.Grown;

    private Seq<(System.Range Original, System.Range Modified)> Edges(int originals, int modifieds)
        => toSeq(Hunks
                .Map(hunk => (Original: CodeView.Bounded(hunk.Original, originals), Modified: CodeView.Bounded(hunk.Modified, modifieds)))
                .OrderBy(static hunk => hunk.Original.Start.Value)
                .ThenBy(static hunk => hunk.Modified.Start.Value))
            .Scan((Original: 0..0, Modified: 0..0), static (before, hunk) => (After(before.Original, hunk.Original), After(before.Modified, hunk.Modified)))
            .Add((originals..originals, modifieds..modifieds)).Strict();

    private static Seq<(Option<int> Left, Option<int> Right)> Aligned(Seq<(System.Range Original, System.Range Modified)> edges)
        => toSeq(edges.AsEnumerable().Pairwise(static (before, after) => Matched(before.Original.End..after.Original.Start, before.Modified.End..after.Modified.Start) + Matched(after.Original, after.Modified))).Flatten().Strict();

    private static System.Range After(System.Range before, System.Range hunk) => int.Max(before.End.Value, hunk.Start.Value)..int.Max(before.End.Value, hunk.End.Value);

    private static Seq<(Option<int> Left, Option<int> Right)> Matched(System.Range left, System.Range right)
        => toSeq(CodeView.Spanned(left).Map(static line => Some(line)).ZipLongest(CodeView.Spanned(right).Map(static line => Some(line)), static (from, to) => (Left: from, Right: to)));

    private CodeView Changed(CodeView side, Func<(System.Range Original, System.Range Modified), System.Range> lines, StyleState change)
        => side with { Marks = side.Marks + Hunks.Bind(hunk => CodeView.Spanned(CodeView.Bounded(lines(hunk), side.Lines.Count))).Map(line => new LineMark(line) { States = [change] }) };
}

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
