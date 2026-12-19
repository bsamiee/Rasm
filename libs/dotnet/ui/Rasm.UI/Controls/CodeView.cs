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
        => Listed(context, toSeq(Spanned(0..Lines.Count)
            .Except(Clamped.Filter(fold => Shut.Contains(Grips.Keyed(fold.Start.Value))).Bind(static fold => Spanned((fold.Start.Value + 1)..fold.End))))
            .Map(static line => Some(line)), None);

    internal View Listed(Context context, Seq<Option<int>> shown, Option<Seq<Key>> follows) {
        HashMap<int, Seq<LineMark>> marks = toHashMap(Marks.GroupBy(static mark => mark.Line).Select(static group => (group.Key, toSeq(group))));
        Seq<(Key Key, Option<int> Line, Seq<LineMark> Marks)> rows = shown
            .Map((line, index) => (Key: Grips.Keyed(line.IfNone(Lines.Count + index)), Line: line, Marks: line.Bind(at => marks.Find(at)).IfNone([])))
            .Strict();
        HashMap<Key, (Key Key, Option<int> Line, Seq<LineMark> Marks)> keyed = toHashMap(rows.Map(static row => (row.Key, row)));
        Seq<Key> keys = rows.Map(static row => row.Key).Strict();
        HashSet<int> starts = toHashSet(Clamped.Map(static fold => fold.Start.Value));
        bool glyphs = Marks.Exists(static mark => mark.Glyph.IsSome);
        float lineHeight = float.Max(14f, context.Theme.Control * 0.75f);
        int charsPerLine = int.Max(24, (int)(float.Max(200f, context.Width) / float.Max(6f, lineHeight * 0.45f)));
        Option<Key> anchor = Chosen.Bind(static chosen => chosen.Value).Bind(static value => value.Lead);
        List list = new Part.Choose(keys, Chosen).Listed(PhysicalAxis.Vertical, key =>
            keyed.Find(key).Map(row => (View)Lined(context, row, starts, glyphs)).IfNone(static () => new Layers()));
        View vertical = new Scroll(PhysicalAxis.Vertical, list with {
            VariableExtent = Wrap,
            Estimate = Wrap
                ? Some<Func<Key, float>>(key => keyed.Find(key).Bind(static row => row.Line)
                    .Map(at => float.Max(1, (Lines[at].Length + charsPerLine - 1) / charsPerLine) * lineHeight)
                    .IfNone(lineHeight))
                : None,
            Anchor = anchor,
            Behavior = list.Behavior with { Lift = Lift.Text(key => keyed.Find(key).Bind(static row => row.Line).Map(at => Lines[at])) },
        }) {
            Follows = follows,
        }.Grown();
        return Wrap ? vertical : new Scroll(PhysicalAxis.Horizontal, vertical).Grown();
    }

    private Flex Lined(Context context, (Key Key, Option<int> Line, Seq<LineMark> Marks) row, HashSet<int> starts, bool glyphs)
        => new(PhysicalAxis.Horizontal,
            new Flex(PhysicalAxis.Horizontal,
                (Numbered ? Seq(Numbers(Lines.Count, context.Format.Culture)(row.Line.Map(static at => at + 1))) : [])
                + (glyphs
                    ? Seq(row.Marks.Find(static mark => mark.Glyph.IsSome).Map(static mark => (View)new Layers { Style = new(mark.Glyph) { States = mark.States } })
                        .IfNone(static () => new Layers { Style = new(StyleRole.Status) { Opacity = Fraction.MinValue } }))
                    : [])
                + (Folds.IsEmpty
                    ? []
                    : Seq(row.Line.Filter(starts.Contains).Map(_ => DisclosureState.Of(!Shut.Contains(row.Key)).Drawn(
                        Closed.Filter(static closed => closed.Settable).Map(closed => closed.Write(EditPhase.Commit, Shut.SymmetricExcept([row.Key]))), row.Key))
                        .IfNone(DisclosureState.Spacer)))) {
                Style = new(StyleRole.Gutter) { States = Selection.Of(Chosen).Holds(row.Key) ? [StyleState.Chosen] : [] },
                BoxSizing = new BoxSizing(Sizing.Content, Sizing.Fill) { Sticks = Wrap ? None : Some(PhysicalAxis.Horizontal) },
            },
            new Text(row.Line.Map(at => Lines[at])
                .Map(text => Find.Marked(text, Tokens(text),
                    row.Marks.Choose(mark => mark.Range.Map(range => (Bounded(range, text.Length), mark.Role, mark.States))), context.Format.Culture))
                .IfNone([])) {
                Role = TypeRole.Code,
                MaxLines = Wrap ? None : Some(1),
            }.Stretched(PhysicalAxis.Horizontal)) {
            Style = new(StyleRole.Line) { States = toHashSet(row.Marks.Filter(static mark => mark.Range.IsNone).Bind(static mark => toSeq(mark.States))) },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Help = Accessible.Joined(row.Marks.Choose(static mark => mark.Help)) },
        };

    // --- [LINES]

    internal static System.Range Bounded(System.Range range, int length) {
        int start = int.Clamp(range.Start.GetOffset(length), 0, length);
        return start..int.Clamp(range.End.GetOffset(length), start, length);
    }

    internal static Seq<int> Spanned(System.Range lines) => lines.End.Value > lines.Start.Value ? toSeq(Range(lines.Start.Value, lines.End.Value - lines.Start.Value)) : [];

    internal static Func<Option<int>, View> Numbers(int count, CultureInfo culture)
        => number => new Layers(
            new Text(count.ToString(culture)) { Style = Look.None with { Opacity = Fraction.MinValue } },
            new Flex(PhysicalAxis.Horizontal, number.Map(at => (View)new Text(at.ToString(culture))).ToSeq()) { Align = UnitPoint.Trailing }.Grown());
}

public sealed record Diff(CodeView Original, CodeView Modified, Seq<(System.Range Original, System.Range Modified)> Hunks) : View.Component {
    public override View Drawn(Context context) => Paired(context, Aligned(Edges(Original.Lines.Count, Modified.Lines.Count)));

    private View Paired(Context context, Seq<(Option<int> Left, Option<int> Right)> rows)
        => new Flex(PhysicalAxis.Horizontal,
            Changed(Original, static hunk => hunk.Original, StyleState.Refused).Listed(context, rows.Map(static row => row.Left), Key.Map(static key => Seq(key))),
            Divider(PhysicalAxis.Horizontal),
            Changed(Modified, static hunk => hunk.Modified, StyleState.Good).Listed(context, rows.Map(static row => row.Right), Key.Map(static key => Seq(key)))) {
            Gap = Gap.Row,
        }.Grown();

    private Seq<(System.Range Original, System.Range Modified)> Edges(int originals, int modifieds)
        => toSeq(Hunks
                .Map(hunk => (Original: CodeView.Bounded(hunk.Original, originals), Modified: CodeView.Bounded(hunk.Modified, modifieds)))
                .OrderBy(static hunk => hunk.Original.Start.Value)
                .ThenBy(static hunk => hunk.Modified.Start.Value))
            .Scan((Original: 0..0, Modified: 0..0), static (before, hunk) => (After(before.Original, hunk.Original), After(before.Modified, hunk.Modified)))
            .Add((originals..originals, modifieds..modifieds)).Strict();

    private static Seq<(Option<int> Left, Option<int> Right)> Aligned(Seq<(System.Range Original, System.Range Modified)> edges)
        => edges.Zip(edges.Tail, static (before, after) => Matched(before.Original.End..after.Original.Start,
            before.Modified.End..after.Modified.Start) + Matched(after.Original, after.Modified)).Flatten().Strict();

    private static System.Range After(System.Range before, System.Range hunk) => int.Max(before.End.Value, hunk.Start.Value)..int.Max(before.End.Value, hunk.End.Value);

    private static Seq<(Option<int> Left, Option<int> Right)> Matched(System.Range left, System.Range right)
        => toSeq(CodeView.Spanned(left).Map(static line => Some(line))
            .ZipLongest(CodeView.Spanned(right).Map(static line => Some(line)), static (from, to) => (Left: from, Right: to)));

    private CodeView Changed(CodeView side, Func<(System.Range Original, System.Range Modified), System.Range> lines, StyleState change)
        => side with {
            Marks = side.Marks + Hunks.Bind(hunk => CodeView.Spanned(CodeView.Bounded(lines(hunk), side.Lines.Count)))
            .Map(line => new LineMark(line) { States = [change] }),
        };
}

public sealed record DocumentView(string Markdown) : View.Component {

    // --- [STATE]

    private static readonly MarkdownPipeline s_pipeline = new MarkdownPipelineBuilder().UseAdvancedExtensions().Build();

    public Option<Func<Uri, IO<Unit>>> Followed { get; init; }
    public Func<Option<string>, string, Seq<Span>> Tokens { get; init; } = static (_, line) => [line];
    public Option<Bound<TextSelection>> Selection { get; init; }
    public Option<Key> Anchor { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        MarkdownDocument document = MarkdownParser.Parse(Markdown, s_pipeline);
        CultureInfo culture = context.Format.Culture;
        Seq<(Key Key, Block Block)> blocks = toSeq(document.AsEnumerable())
            .Filter(static block => block is not (LinkReferenceDefinition or Abbreviation or LinkReferenceDefinitionGroup))
            .Fold((Seen: HashSet<Key>(), Items: Seq<(Key Key, Block Block)>()), static (acc, block) => {
                Key raw = BlockKey(block, acc.Items.Count);
                Key unique = acc.Seen.Contains(raw) ? new Key.Ordinal((uint)acc.Items.Count).Under(raw) : raw;
                return (acc.Seen.TryAdd(unique), acc.Items.Add((unique, block)));
            }).Items.Strict();
        if (blocks.IsEmpty) return new Layers();
        HashMap<Key, Block> byKey = toHashMap(blocks);
        Seq<Key> keys = blocks.Map(static item => item.Key).Strict();
        float lineHeight = float.Max(18f, context.Theme.Control * 0.85f);
        int charsPerLine = int.Max(28, (int)(float.Max(240f, context.Width) / float.Max(7f, lineHeight * 0.42f)));
        return new Scroll(PhysicalAxis.Vertical, new List(PhysicalAxis.Vertical, keys, key =>
            byKey.Find(key).Bind(block => RenderBlock(block, culture)).IfNone(static () => new Layers()) with { Key = key }) {
            VariableExtent = true,
            Estimate = Some<Func<Key, float>>(key => byKey.Find(key).Map(block => EstimateBlock(block, lineHeight, charsPerLine)).IfNone(lineHeight)),
            Anchor = Anchor,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        }) {
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
        };
    }

    private static Key BlockKey(Block block, int index)
        => block switch {
            HeadingBlock heading when heading.GetAttributes().Id is { Length: > 0 } id => new Key.Named(id),
            Footnote footnote when footnote.Label is { Length: > 0 } label => new Key.Named(label),
            _ => new Key.Ordinal((uint)index),
        };

    private static float EstimateBlock(Block block, float lineHeight, int charsPerLine)
        => block switch {
            HeadingBlock heading => lineHeight * (heading.Level <= 1 ? 2.2f : 1.6f),
            CodeBlock code => float.Max(1, code.Lines.Count) * lineHeight * 1.05f + lineHeight,
            Table table => float.Max(1, table.Count) * lineHeight * 1.4f,
            ListBlock list => float.Max(1, list.Count) * lineHeight * 1.3f,
            ThematicBreakBlock => lineHeight * 0.6f,
            LeafBlock leaf => float.Max(1, (leaf.Span.Length + charsPerLine - 1) / charsPerLine) * lineHeight,
            ContainerBlock container => float.Max(1, container.Count) * lineHeight * 1.5f,
            _ => lineHeight,
        };

    private View Stacked(ContainerBlock container, CultureInfo culture)
        => new Flex(PhysicalAxis.Vertical, toSeq(container.AsEnumerable()).Choose(block => RenderBlock(block, culture))).Stretched(PhysicalAxis.Horizontal);

    private Option<View> RenderBlock(Block block, CultureInfo culture)
        => block switch {
            HeadingBlock heading => Some<View>(SelectableText(Inlines(heading.Inline, culture), new Key.Ordinal((uint)heading.Line)) with {
                Key = Optional(heading.GetAttributes().Id).Map(static id => (Key)new Key.Named(id)),
                Role = heading.Level > 1 ? TypeRole.Heading : TypeRole.Title,
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Heading,
                    Collection = new AccessCollection { Level = heading.Level },
                },
            }),
            ParagraphBlock paragraph => Some(SelectableText(Inlines(paragraph.Inline, culture), new Key.Ordinal((uint)paragraph.Line)).Stretched(PhysicalAxis.Horizontal)),
            CodeBlock code => Some(Fenced(code)),
            HtmlBlock html => Some(SelectableText([html.Lines.ToString()], new Key.Ordinal((uint)html.Line)) with { Role = TypeRole.Code }.Stretched(PhysicalAxis.Horizontal)),
            ThematicBreakBlock => Some(Divider(PhysicalAxis.Vertical)),
            LinkReferenceDefinition or Abbreviation => None,
            LeafBlock leaf => Some(SelectableText(Inlines(leaf.Inline, culture), new Key.Ordinal((uint)leaf.Line)).Stretched(PhysicalAxis.Horizontal)),
            AlertBlock alert => Some(Quoted(alert, alert.Kind.ToString() switch {
                "TIP" => Some(StyleState.Good),
                "IMPORTANT" => Some(StyleState.Highlighted),
                "WARNING" => Some(StyleState.Warning),
                "CAUTION" => Some(StyleState.Refused),
                _ => Option<StyleState>.None,
            }, culture)),
            QuoteBlock quote => Some(Quoted(quote, None, culture)),
            ListBlock list => Some(Listed(list, culture)),
            Table table => Some<View>(Tabled(table, culture)),
            LinkReferenceDefinitionGroup => None,
            FootnoteGroup footnotes => Some(new Flex(PhysicalAxis.Vertical, Divider(PhysicalAxis.Vertical), Stacked(footnotes, culture)).Stretched(PhysicalAxis.Horizontal)),
            Footnote footnote => Some(new Flex(PhysicalAxis.Horizontal,
                new Text(string.Create(culture, $"{footnote.Order}.")) { Role = TypeRole.Note },
                Stacked(footnote, culture)) {
                Key = Optional(footnote.Label).Map(static label => (Key)new Key.Named(label)),
            }.Stretched(PhysicalAxis.Horizontal)),
            ContainerBlock nested => Some(Stacked(nested, culture)),
            _ => None,
        };

    private Text SelectableText(Seq<Span> spans, Key key) {
        string content = string.Concat(spans.Map(static span => span.Text));
        bool hasInlinePart = spans.Exists(static span => span.Part.IsSome);
        Option<Part> part = !hasInlinePart && content.Length > 0
            ? Some<Part>(new Part.Select(Selection.IfNone(() => new Bound<TextSelection>(key, "", Some(new TextSelection(content, 0, 0)), static _ => unitIO))))
            : None;
        return new Text(spans) { Behavior = Behavior.None with { Part = part } };
    }

    private View Fenced(CodeBlock code) {
        Seq<Span> spans = toSeq(code.Lines.Lines.Take(code.Lines.Count))
            .Map(line => Tokens(code is FencedCodeBlock { Info: { Length: > 0 } info } ? Some(info) : None, line.Slice.ToString()))
            .Intersperse([new Span("\n")])
            .Flatten().Strict();
        return new Flex(PhysicalAxis.Vertical, SelectableText(spans, new Key.Ordinal((uint)code.Line)) with {
            Role = TypeRole.Code,
        }) {
            Style = new(StyleRole.Section),
        }.Stretched(PhysicalAxis.Horizontal);
    }

    private View Quoted(QuoteBlock quote, Option<StyleState> state, CultureInfo culture)
        => new Flex(PhysicalAxis.Horizontal,
            state.Map(static held => Divider(PhysicalAxis.Horizontal).WithState(held)).IfNone(static () => Divider(PhysicalAxis.Horizontal)),
            Stacked(quote, culture)).Stretched(PhysicalAxis.Horizontal);

    private View Listed(ListBlock list, CultureInfo culture)
        => new Flex(PhysicalAxis.Vertical, toSeq(list.OfType<ListItemBlock>()).Map(item => new Flex(PhysicalAxis.Horizontal,
            new Text(list.IsOrdered ? string.Create(culture, $"{item.Order}{list.OrderedDelimiter}") : "\u2022"),
            Stacked(item, culture)) {
            Spoken = Accessible.Derived with { Role = AccessRole.ListItem },
        }.Stretched(PhysicalAxis.Horizontal))) {
            Spoken = Accessible.Derived with { Role = AccessRole.List },
        }.Stretched(PhysicalAxis.Horizontal);

    private Grid Tabled(Table table, CultureInfo culture) {
        Seq<TableRow> rows = toSeq(table.OfType<TableRow>()).Strict();
        int rowCount = rows.Count;
        int colCount = table.ColumnDefinitions.Count;
        return new(new Tracks(toSeq(table.ColumnDefinitions).Map(static column => column.Width switch {
            > 0f and var width => new Sizing.Share(Fraction.Clamped(width / 100f)),
            _ => Sizing.Content,
        })), rows.Map((row, rowIndex) => toSeq(row.OfType<TableCell>()).Map((cell, colIndex) => (View)new Flex(PhysicalAxis.Vertical, Stacked(cell, culture)) {
            Style = new(row.IsHeader ? StyleRole.Header : StyleRole.Cell),
            BoxSizing = BoxSizing.Content with { Span = new CellSpan(int.Max(1, cell.ColumnSpan), int.Max(1, cell.RowSpan)) },
            Align = new UnitPoint(Optional(table.ColumnDefinitions.ElementAtOrDefault(cell.ColumnIndex)).Map(static column => column.Alignment switch {
                TableColumnAlign.Center => Fraction.Half,
                TableColumnAlign.Right => Fraction.MaxValue,
                TableColumnAlign.Left or null => Fraction.MinValue,
            }).IfNone(Fraction.MinValue), Fraction.MinValue),
            Spoken = Accessible.Derived with {
                Role = AccessRole.GridCell,
                Grid = new AccessGrid {
                    RowIndex = rowIndex,
                    ColumnIndex = cell.ColumnIndex >= 0 ? cell.ColumnIndex : colIndex,
                    RowSpan = int.Max(1, cell.RowSpan),
                    ColumnSpan = int.Max(1, cell.ColumnSpan),
                    IsHeader = row.IsHeader,
                },
            },
        }))) {
            Spoken = Accessible.Derived with {
                Role = AccessRole.Grid,
                Grid = new AccessGrid { RowCount = rowCount, ColumnCount = colCount },
            },
        };
    }

    // --- [INLINES]

    private Seq<Span> Inlines(ContainerInline? container, CultureInfo culture) => Optional(container).Map(held => Inlined(held, static text => new(text), culture)).IfNone([]);

    private Seq<Span> Inlined(ContainerInline container, Func<string, Span> styled, CultureInfo culture)
        => toSeq(container.AsEnumerable()).Bind(inline => inline switch {
            LiteralInline literal => Seq(styled(literal.Content.ToString())),
            CodeInline code => Seq(styled(code.Content) with { Role = StyleRole.Code }),
            MathInline math => Seq(styled(math.Content.ToString()) with { Role = StyleRole.Code }),
            TaskList task => Seq(styled(task.Checked ? "\u2611 " : "\u2610 ")),
            FootnoteLink footnote => Seq(styled(footnote.IsBackLink ? "\u21a9" : string.Create(culture, $"[{footnote.Footnote.Order}]")) with {
                Role = StyleRole.Link,
                States = footnote.IsBackLink ? [] : [StyleState.Highlighted],
            }),
            AbbreviationInline abbreviation => Optional(abbreviation.Abbreviation).Bind(static held => Optional(held.Label)).Map(label => Seq(styled(label))).IfNone([]),
            EmphasisInline { DelimiterChar: '=' } emphasis => Inlined(emphasis, text => styled(text) with { Role = StyleRole.Mark }, culture),
            EmphasisInline { DelimiterChar: '*' or '_', DelimiterCount: > 1 } emphasis => Inlined(emphasis, text => styled(text) with { Role = StyleRole.Strong }, culture),
            EmphasisInline emphasis => Inlined(emphasis, text => styled(text) with { Role = StyleRole.Emphasis }, culture),
            LinkInline link => Inlined(link, text => Linked(styled(text), link.Url), culture),
            AutolinkInline { IsEmail: true } email => Seq(Linked(styled(email.Url), $"{Uri.UriSchemeMailto}:{email.Url}")),
            AutolinkInline automatic => Seq(Linked(styled(automatic.Url), automatic.Url)),
            LineBreakInline line => Seq(styled(line.IsHard ? "\n" : " ")),
            HtmlEntityInline entity => Seq(styled(entity.Transcoded.ToString())),
            HtmlInline html => Seq(styled(html.Tag)),
            ContainerInline nested => Inlined(nested, styled, culture),
            _ => Seq<Span>(),
        });

    private Span Linked(Span style, string? url)
        => Uri.TryCreate(url, UriKind.RelativeOrAbsolute, out Uri? uri)
            ? style with { Role = StyleRole.Link, Part = Followed.Map(followed => (Part)new Part.Press(_ => followed(uri))) }
            : style;
}
