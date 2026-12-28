using System.Globalization;
using System.Runtime.CompilerServices;
using AngleSharp.Dom;
using AngleSharp.Html;
using AngleSharp.Html.Parser;
using AngleSharp.Html.Parser.Tokens;
using AngleSharp.Text;
using BitFaster.Caching.Lru;
using Markdig;
using Markdig.Extensions.Abbreviations;
using Markdig.Extensions.Alerts;
using Markdig.Extensions.CustomContainers;
using Markdig.Extensions.DefinitionLists;
using Markdig.Extensions.Figures;
using Markdig.Extensions.Footers;
using Markdig.Extensions.Footnotes;
using Markdig.Extensions.Mathematics;
using Markdig.Extensions.Tables;
using Markdig.Extensions.TaskLists;
using Markdig.Parsers;
using Markdig.Renderers.Html;
using Markdig.Syntax;
using Markdig.Syntax.Inlines;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Typography;
using SuperLinq;

namespace Rasm.Skia.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DocumentView(string Markdown) : View.Component {
    private sealed record Leaf(int Part, InlineBuffer Inline);

    private sealed record Parsed(Seq<Key> Keys, HashMap<Key, Block> Blocks, FrozenDictionary<string, Key> Fragments, HashMap<Key, Key> Sections,
        FrozenDictionary<Block, Leaf> Leaves, Seq<Key> Parts, TextFlow Flow);

    [Flags]
    private enum Format {
        Plain = 0,
        Strong = 1 << 0,
        Emphasis = 1 << 1,
        Strike = 1 << 2,
        Underline = 1 << 3,
        Mark = 1 << 4,
        Code = 1 << 5,
        Super = 1 << 6,
        Sub = 1 << 7,
        Keycap = 1 << 8,
        Link = 1 << 9,
        Hidden = 1 << 10,
    }

    private sealed record InlineBuffer {
        internal Seq<(string Text, Format Format, Option<string> Address, HashSet<StyleState> States)> Runs { get; init; }
        internal Seq<string> Notes { get; init; }
        internal Seq<(string Tag, Format Format, Option<string> Address)> Tags { get; init; }
        internal bool Breaks { get; init; }

        internal string Content => string.Concat(Runs.AsEnumerable().Select(static run => run.Text));

        internal InlineBuffer Emit(string text, Format format, Option<string> address, HashSet<StyleState> states = default) {
            Format styled = Tags.Fold(format, static (held, tag) => held | tag.Format);
            return text.Length is 0 || styled.HasFlag(Format.Hidden) ? this : this with {
                Runs = Runs.Add(((Breaks && !Runs.IsEmpty ? "\n" : "") + text, styled, address || Tags.Rev().Choose(static tag => tag.Address).Head, states)),
                Breaks = false,
            };
        }
    }

    private static readonly MarkdownPipeline s_pipeline = new MarkdownPipelineBuilder().UseAdvancedExtensions().Build();
    private static readonly ConditionalWeakTable<string, ConditionalWeakTable<MarkdownPipeline, Parsed>> s_references = [];
    private static readonly FastConcurrentLru<(string Text, MarkdownPipeline Pipeline), Parsed> s_documents = new(capacity: 64);
    private static readonly FastConcurrentLru<Format, StyleRole> s_composedRoles = new(capacity: 128);
    private static readonly StyleRole s_prose = new();
    private static readonly ImageRules s_picture = ImageRules.Default with { Fit = ImageFit.ScaleDown };
    private static readonly Seq<(Format Format, StyleRole Role)> s_formatRoles = [
        (Format.Emphasis, StyleRole.Emphasis), (Format.Strong, StyleRole.Strong), (Format.Code, StyleRole.Code),
        (Format.Keycap, StyleRole.Keycap), (Format.Mark, StyleRole.Mark), (Format.Link, StyleRole.Link),
    ];
    private static readonly FrozenDictionary<string, Format> s_htmlFormats = Seq(
        (TagNames.A, Format.Link), (TagNames.B, Format.Strong), (TagNames.Strong, Format.Strong),
        (TagNames.I, Format.Emphasis), (TagNames.Em, Format.Emphasis), (TagNames.Cite, Format.Emphasis),
        (TagNames.Code, Format.Code), (TagNames.Tt, Format.Code), (TagNames.Samp, Format.Code), (TagNames.Var, Format.Code),
        (TagNames.Kbd, Format.Keycap), (TagNames.Del, Format.Strike), (TagNames.S, Format.Strike), (TagNames.Strike, Format.Strike),
        (TagNames.Ins, Format.Underline), (TagNames.U, Format.Underline), (TagNames.Mark, Format.Mark), (TagNames.Sup, Format.Super), (TagNames.Sub, Format.Sub),
        (TagNames.Span, Format.Plain), (TagNames.Small, Format.Plain), (TagNames.Font, Format.Plain), (TagNames.Pre, Format.Code),
        (TagNames.Script, Format.Hidden), (TagNames.Style, Format.Hidden), (TagNames.Title, Format.Hidden))
        .ToFrozenDictionary(static item => item.Item1, static item => item.Item2, StringComparer.Ordinal);

    public Option<MarkdownPipeline> Pipeline { get; init; }
    public Option<Func<Uri, IO<Unit>>> Followed { get; init; }
    public Option<Func<Key, IO<Unit>>> Navigated { get; init; }
    public Option<Func<Uri, Option<ImageSource>>> Pictured { get; init; }
    public Func<Option<string>, string, Seq<Span>> Tokens { get; init; } = static (_, line) => [line];
    public Option<Bound<TextSelection>> Selection { get; init; }
    public Option<Key> Anchor { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public TextDirection Direction { get; init; } = TextDirection.Auto;
    public int TabSize { get; init; } = 4;

    public TextFlow Flow => Prepared.Flow;

    public Option<Key> KeyAt(int offset) {
        Parsed parsed = Prepared;
        return parsed.Flow.PartAt(offset).Bind(part => parsed.Parts.At(part));
    }

    private Parsed Prepared => s_references.GetOrAdd(Markdown, static _ => []).GetOrAdd(Pipeline.IfNone(s_pipeline),
        static (pipeline, text) => s_documents.GetOrAdd((text, pipeline), static key => Parse(key.Text, key.Pipeline)), Markdown);

    public override View Build(BuildContext context) {
        Parsed parsed = Prepared;
        CultureInfo culture = context.Format.Culture;
        StyleSheet styles = context.Sheet;
        LineGeometry prose = LineGeometry.Measure(context, TypeRole.Body);
        LineGeometry code = LineGeometry.Measure(context, TypeRole.Code);
        StyleSheet codeFace = SourceText.Faced(StyleRole.Code, new TextFace { Direction = TextDirection.LeftToRight, Tab = TabSize });
        Option<Key> section = Anchor.Map(target => parsed.Sections.Find(target).IfNone(target)).Filter(parsed.Blocks.ContainsKey);
        return parsed.Keys.IsEmpty ? Empty : new Scroll(PhysicalAxis.Vertical, new List(PhysicalAxis.Vertical, parsed.Keys, Listed) {
            Estimate = Some<Func<Key, float>>(key => parsed.Blocks.Find(key).Map(Estimated).IfNone(prose.LineHeight)),
            Anchor = section,
            Rows = StyleRole.Flex,
            Style = ElementStyle.Styled(s_prose, ViewStyle.Unpainted with {
                Face = new TextFace { Direction = Direction is TextDirection.Auto ? None : Some(Direction) },
                Lengths = [(LengthProperty.Inset, Gap.Inset), (LengthProperty.Gap, Gap.Inner)],
            }),
            Behavior = Behavior.None with { Interaction = section.Map<Interaction>(target => new Interaction.Choose(parsed.Keys) { Anchor = target }) },
        }).Grown();

        View Listed(Key key) {
            View row = parsed.Blocks.Find(key).Map(Render).IfNone(Empty);
            return Anchor.Filter(target => target != key && section == Some(key)).Match(Some: target => new Layers(row) {
                Key = key,
                Behavior = Behavior.None with { Interaction = new Interaction.Choose([target]) { Anchor = target } },
            }.Stretched(PhysicalAxis.Horizontal), None: () => row with { Key = key });
        }

        float Estimated(Block block) => block switch {
            HeadingBlock heading => float.Max(Flowed(heading), context.Theme.Typed(heading.Level > 1 ? TypeRole.Heading : TypeRole.Title).Size),
            CodeBlock held => code.Height(0) * int.Max(1, held.Lines.Count) + context.Theme.Points(Gap.Inner) * 2f,
            ThematicBreakBlock => context.Theme.Stem,
            Table table => int.Max(1, table.Count) * context.Theme.Control,
            ContainerBlock group => float.Max(prose.LineHeight, group.Sum(Estimated)),
            _ => Flowed(block),
        };

        float Flowed(Block block) => prose.Height(parsed.Leaves.TryGetValue(block, out Leaf? leaf) ? parsed.Flow.Parts[leaf.Part].Length : 0);

        View Render(Block block) {
            Key key = SourceKey(block);
            return Picture(block).IfNone(() => block switch {
                HeadingBlock heading => Heading(heading, key),
                MathBlock math => CodeText(math, Lines(math).Map(static line => new Span(line)).Intersperse(new Span("\n")), key),
                CodeBlock held => Code(held, key),
                HtmlBlock { Type: HtmlBlockType.Comment } => Empty,
                HtmlBlock html => parsed.Leaves[html].Inline.Runs.IsEmpty
                    ? HtmlTokens.Read(html.Lines.ToString()).Exists(static token => token is HtmlTagToken && string.Equals(token.Name, TagNames.Hr, StringComparison.Ordinal))
                        ? Divider(PhysicalAxis.Vertical) : Empty
                    : Rich(html, key),
                ThematicBreakBlock => Divider(PhysicalAxis.Vertical),
                LinkReferenceDefinition or Abbreviation or LinkReferenceDefinitionGroup => Empty,
                DefinitionTerm term => Rich(term, key, Format.Strong),
                FigureCaption caption => Rich(caption, key, type: TypeRole.Note, role: StyleRole.Caption),
                LeafBlock leaf => Rich(leaf, key),
                AlertBlock alert => Quoted(alert, alert.Kind.AsSpan() switch {
                    "TIP" => StyleState.Good,
                    "IMPORTANT" => StyleState.Highlighted,
                    "WARNING" => StyleState.Warning,
                    "CAUTION" => StyleState.Refused,
                    _ => None,
                }),
                QuoteBlock quote => Quoted(quote, None),
                FooterBlock footer => Stacked(footer) with { Style = StyleRole.Quiet },
                Figure or CustomContainer => Stacked((ContainerBlock)block) with { Style = StyleRole.Section },
                DefinitionList definitions => new Flex(PhysicalAxis.Vertical, Children(definitions)) { Spoken = Accessible.Derived with { Role = AccessRole.List } },
                DefinitionItem definition => Stacked(definition) with { Spoken = Accessible.Derived with { Role = AccessRole.ListItem } },
                ListBlock list => new Flex(PhysicalAxis.Vertical, toSeq(list.OfType<ListItemBlock>()).Map(item => ListRow(list, item))) {
                    Spoken = Accessible.Derived with { Role = AccessRole.List },
                },
                Table table => TableRows(table),
                FootnoteGroup footnotes => new Flex(PhysicalAxis.Vertical, Divider(PhysicalAxis.Vertical), Stacked(footnotes)),
                Footnote footnote => new Flex(PhysicalAxis.Horizontal, new Text(string.Create(culture, $"{footnote.Order}.")) { Role = TypeRole.Note }, Stacked(footnote)),
                ContainerBlock group => Stacked(group),
                _ => Empty,
            }).Stretched(PhysicalAxis.Horizontal) with { Key = key };
        }

        Option<View> Picture(Block block)
            => from read in Pictured
               from image in block is ParagraphBlock { Inline: { FirstChild: LinkInline { IsImage: true } only } inline } && ReferenceEquals(inline.LastChild, only) ? Some(only) : None
               from address in Addressed(image)
               from uri in Uri.TryCreate(address, UriKind.RelativeOrAbsolute, out Uri? parsedUri) ? Some(parsedUri) : None
               from source in read(uri)
               select (View)new Flex(PhysicalAxis.Horizontal, new Image(source) {
                   Rules = s_picture,
                   Spoken = Accessible.Derived with { Label = Optional(parsed.Leaves[block].Inline.Content).Filter(static text => text.Length > 0) },
                   Behavior = Behavior.None with { Help = Optional(image.Title).Filter(static title => title.Length > 0).Map<View>(static title => new Text(title)) },
               });

        Text Heading(HeadingBlock heading, Key key) {
            Text text = Rich(heading, key, type: heading.Level > 1 ? TypeRole.Heading : TypeRole.Title);
            return text with { Spoken = text.Spoken with { Role = AccessRole.Heading, Collection = new AccessSet { Level = heading.Level } } };
        }

        Seq<View> Children(ContainerBlock container) => toSeq(container.AsEnumerable()).Map(Render);

        Flex Stacked(ContainerBlock container) => new(PhysicalAxis.Vertical, Children(container));

        Flex Quoted(QuoteBlock quote, Option<StyleState> tone)
            => new(PhysicalAxis.Horizontal, tone.Map(static state => Divider(PhysicalAxis.Horizontal).WithState(state))
                .IfNone(static () => Divider(PhysicalAxis.Horizontal)), Stacked(quote));

        View ListRow(ListBlock list, ListItemBlock item) {
            Option<bool> task = item.FirstOrDefault() is LeafBlock { Inline.FirstChild: TaskList check } ? Some(check.Checked) : None;
            return new Flex(PhysicalAxis.Horizontal, task.IsSome ? [Stacked(item)]
                : [new Text(list.IsOrdered ? string.Create(culture, $"{item.Order}{list.OrderedDelimiter}") : "\u2022"), Stacked(item)]) {
                Key = SourceKey(item),
                Style = ElementStyle.None with { States = task.Exists(static done => done) ? [StyleState.Chosen] : [] },
                Spoken = Accessible.Derived with { Role = task.IsSome ? AccessRole.CheckBox : AccessRole.ListItem },
            }.Stretched(PhysicalAxis.Horizontal);
        }

        Flex Code(CodeBlock block, Key key) {
            Option<string> language = block is FencedCodeBlock { Info: { Length: > 0 } info } ? Some(info) : None;
            return new(PhysicalAxis.Vertical, CodeText(block, Lines(block).Map(line => Tokens(language, line)).Intersperse([new Span("\n")]).Flatten().Strict(), key)) {
                Style = StyleRole.Section,
                Spoken = Accessible.Derived with { Help = language },
            };
        }

        Text CodeText(Block block, Seq<Span> spans, Key key) {
            Text text = Flowing(block, spans, key);
            return text with { Role = TypeRole.Code, Style = new(StyleRole.Code) { Rules = text.Style.Rules.Combine(codeFace) } };
        }

        Text Flowing(Block block, Seq<Span> spans, Key key) {
            int part = parsed.Leaves[block].Part;
            (Seq<Span> runs, StyleSheet painted) = SourceText.Marked(parsed.Flow.Parts[part], spans, Find, styles, culture);
            Text text = new(runs) { Key = key, Style = ElementStyle.None with { Rules = painted } };
            return Selection.Map(bound => parsed.Flow.Selectable(text, part, bound)).IfNone(text);
        }

        Text Rich(Block block, Key key, Format format = Format.Plain, Option<TypeRole> type = default, Option<StyleRole> role = default) {
            return parsed.Leaves.TryGetValue(block, out Leaf? leaf) ? Styled(leaf) : new Text();

            Text Styled(Leaf held) {
                Seq<(Span Span, Format Format)> inline = held.Inline.Runs.Map(run => (new Span(run.Text) {
                    Interaction = run.Address.Bind(address => Linked(parsed, address)),
                    States = run.States,
                    Role = (run.Format | format) is not Format.Plain and var styled ? Some(StyledRole(styled)) : None,
                }, run.Format | format)).Strict();
                StyleSheet sheet = new(toHashMap(inline.Map(static run => run.Format).Distinct()
                    .Filter(static flags => flags is not Format.Plain && !s_formatRoles.Exists(item => item.Format == flags))
                    .Map(flags => (StyledRole(flags), Monoid.combine(s_formatRoles.Filter(item => flags.HasFlag(item.Format))
                        .Map(item => styles.Resolve(item.Role))).Combine(ViewStyle.Empty with {
                            Face = new TextFace {
                                StrikeThrough = flags.HasFlag(Format.Strike) ? Some(true) : None,
                                Underline = flags.HasFlag(Format.Underline) ? Some(UnderlineStyle.Solid) : None,
                                Variant = flags.HasFlag(Format.Super) ? Some(FontVariant.Superscript) : flags.HasFlag(Format.Sub) ? Some(FontVariant.Subscript) : None,
                            },
                        })))));
                Text text = Flowing(block, inline.Map(static run => run.Span), key);
                Option<string> help = Accessible.Joined(held.Inline.Notes);
                return text with {
                    Role = type,
                    Style = new(role) { Rules = sheet.Combine(text.Style.Rules) },
                    Behavior = text.Behavior with { Help = help.Map<View>(static note => new Text(note)) },
                    Spoken = text.Spoken with { Help = help },
                };
            }
        }

        View TableRows(Table table) {
            Seq<TableRow> rows = toSeq(table.OfType<TableRow>()).Strict();
            Seq<Seq<View>> cellsByRow = rows.Map((row, index) => toSeq(row.OfType<TableCell>()).Map<View>((cell, ordinal) => Cell(row, cell, index, ordinal))).Strict();
            int columns = rows.Map(static row => toSeq(row.OfType<TableCell>()).Map(static (cell, index) =>
                (cell.ColumnIndex >= 0 ? cell.ColumnIndex : index) + int.Max(1, cell.ColumnSpan)).Max(0)).Max(0);
            bool spansRows = cellsByRow.Exists(static row => row.Exists(static cell => cell.BoxSizing.Span.Exists(static span => span.Rows > 1)));
            Tracks tracks = new(toSeq(Range(0, columns)).Map(index => table.ColumnDefinitions.ElementAtOrDefault(index) is { Width: > 0f and var width }
                ? new Sizing.Share(Fraction.Clamped(width / 100f)) : Sizing.Content)) {
                Shared = spansRows ? None : Some<Key>(SourceKey(table)),
            };
            Accessible spoken = Accessible.Derived with { Role = AccessRole.Grid, Grid = new AccessGrid { RowCount = rows.Count, ColumnCount = columns } };
            return spansRows ? new Grid(tracks, cellsByRow) { Spoken = spoken }
                : new Flex(PhysicalAxis.Vertical, rows.Zip(cellsByRow).Map((pair, index) => (View)new Grid(tracks, [pair.Second]) {
                    Key = SourceKey(pair.First),
                    Style = new(pair.First.IsHeader ? StyleRole.Header : StyleRole.ListRow),
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                    Spoken = Accessible.Derived with { Role = AccessRole.Row, Grid = new AccessGrid { RowIndex = index } },
                })) { Spoken = spoken };

            Flex Cell(TableRow row, TableCell cell, int at, int ordinal) {
                int column = cell.ColumnIndex >= 0 ? cell.ColumnIndex : ordinal;
                TrackSpan span = new(int.Max(1, cell.ColumnSpan), int.Max(1, cell.RowSpan));
                return Stacked(cell) with {
                    Key = SourceKey(cell),
                    Style = new(row.IsHeader ? StyleRole.Header : StyleRole.Cell),
                    BoxSizing = BoxSizing.Content with { Span = span },
                    Align = new UnitPoint(table.ColumnDefinitions.ElementAtOrDefault(column)?.Alignment switch {
                        TableColumnAlign.Center => Fraction.Half,
                        TableColumnAlign.Right => Fraction.MaxValue,
                        TableColumnAlign.Left or null => Fraction.MinValue,
                    }, Fraction.MinValue),
                    Spoken = Accessible.Derived with {
                        Role = AccessRole.GridCell,
                        Grid = new AccessGrid { RowIndex = at, ColumnIndex = column, RowSpan = span.Rows, ColumnSpan = span.Columns, IsHeader = row.IsHeader },
                    },
                };
            }
        }
    }

    // --- [BLOCKS]

    private static Parsed Parse(string markdown, MarkdownPipeline pipeline) {
        Seq<(Key Key, Block Block)> rows = toSeq(MarkdownParser.Parse(markdown, pipeline)
            .Where(static block => block is not (LinkReferenceDefinition or Abbreviation or LinkReferenceDefinitionGroup or HtmlBlock { Type: HtmlBlockType.Comment }))
            .Select(static block => (Key: FragmentId(block).Map<Key>(static id => new Key.Named(id)).IfNone(() => SourceKey(block)),
                Block: block))
            .IndexBy(static row => row.Key))
            .Map(static row => (row.index is 0 ? row.item.Key : new Key.Ordinal((uint)row.index).Under(row.item.Key), row.item.Block))
            .Strict();
        Seq<(Block Block, Key Target, Key Section)> blocks = rows.Bind(static row => toSeq(SuperEnumerable.TraverseDepthFirst(
                row.Block, static block => block is ContainerBlock children ? children : []))
            .Map(block => (block, ReferenceEquals(block, row.Block) ? row.Key : SourceKey(block), row.Key))).Strict();
        Seq<(Block Block, Key Target, InlineBuffer Inline)> leaves = blocks.Choose(static row => Read(row.Block).Map(inline => (row.Block, row.Target, inline))).Strict();
        return new(rows.Map(static row => row.Key), toHashMap(rows),
            blocks.Bind(static row => Fragments(row.Block).Map(fragment => (Fragment: fragment, row.Target))).AsEnumerable()
                .DistinctBy(static row => row.Fragment, StringComparer.OrdinalIgnoreCase)
                .ToFrozenDictionary(static row => row.Fragment, static row => row.Target, StringComparer.OrdinalIgnoreCase),
            toHashMap(blocks.AsEnumerable().DistinctBy(static row => row.Target).Select(static row => (row.Target, row.Section))),
            leaves.Map(static (row, part) => (row.Block, Leaf: new Leaf(part, row.Inline))).ToFrozenDictionary(static row => row.Block, static row => row.Leaf),
            leaves.Map(static row => row.Target).Strict(),
            TextFlow.Of(leaves.Map(static row => row.Inline.Content).Strict()));

        static Option<InlineBuffer> Read(Block block)
            => block switch {
                CodeBlock code => new InlineBuffer().Emit(string.Join('\n', Lines(code).AsEnumerable()), Format.Plain, None),
                HtmlBlock { Type: HtmlBlockType.Comment } => None,
                HtmlBlock html => Markup(new(), html.Lines.ToString(), Format.Plain, None, block: true),
                LeafBlock { Inline: { } inline } => Collect(inline, new(), Format.Plain, None),
                _ => None,
            };

        static Seq<string> Fragments(Block block)
            => FragmentId(block).ToSeq() + block switch {
                Footnote footnote => FootnoteFragments(footnote.Order, back: false) + Optional(footnote.Label).ToSeq(),
                HtmlBlock html => Ids(html.Lines.ToString()),
                LeafBlock { Inline: { } inline } => toSeq(inline.Descendants()).Bind(static inline => inline switch {
                    FootnoteLink { IsBackLink: false } link => FootnoteFragments(link.Index, back: true),
                    HtmlInline html => Ids(html.Tag),
                    _ => [],
                }),
                _ => [],
            };

        static Seq<string> Ids(string raw)
            => HtmlTokens.Read(raw).Choose(static token => token is HtmlTagToken { Type: HtmlTokenType.StartTag } tag
                ? Optional(tag.GetAttribute(AttributeNames.Id)).Filter(static id => id.Length > 0) : None);
    }

    private static Seq<string> Lines(CodeBlock block)
        => block.Lines.Lines is { } lines ? toSeq(lines.Take(block.Lines.Count)).Map(static line => line.Slice.ToString()).Strict() : [];

    private static Seq<string> FootnoteFragments(int index, bool back)
        => back ? [string.Create(CultureInfo.InvariantCulture, $"fnref:{index}"), string.Create(CultureInfo.InvariantCulture, $"fnref-{index}")]
            : [string.Create(CultureInfo.InvariantCulture, $"fn:{index}"), string.Create(CultureInfo.InvariantCulture, $"fn-{index}")];

    private static Option<string> FragmentId(Block block) => Optional(block.TryGetAttributes()?.Id).Filter(static id => id.Length > 0);

    private static Key.Named SourceKey(Block block)
        => new(string.Create(CultureInfo.InvariantCulture, $"{block.Span.Start}:{block.Span.End}"));

    // --- [INLINES]

    private static StyleRole StyledRole(Format format)
        => s_formatRoles.Find(item => item.Format == format).Map(static item => item.Role).IfNone(() =>
            s_composedRoles.GetOrAdd(format, static combined => combined.HasFlag(Format.Link) ? new(StyleRole.Link) : new()));

    private static InlineBuffer Collect(ContainerInline container, InlineBuffer seed, Format format, Option<string> address)
        => toSeq(container.AsEnumerable()).Fold(seed, (buffer, inline) => inline switch {
            LiteralInline literal => buffer.Emit(literal.Content.ToString(), format, address),
            CodeInline code => buffer.Emit(code.Content, format | Format.Code, address),
            MathInline math => buffer.Emit(math.Content.ToString(), format | Format.Code, address),
            TaskList task => buffer.Emit(task.Checked ? "☑ " : "☐ ", format, address),
            FootnoteLink footnote => buffer.Emit(footnote.IsBackLink ? "↩" : string.Create(CultureInfo.InvariantCulture, $"[{footnote.Footnote.Order}]"),
                format | Format.Link | (footnote.IsBackLink ? Format.Plain : Format.Super),
                "#" + FootnoteFragments(footnote.IsBackLink ? footnote.Index : footnote.Footnote.Order, footnote.IsBackLink)[1],
                footnote.IsBackLink ? [] : [StyleState.Highlighted]),
            AbbreviationInline { Abbreviation: { Label: { } label } abbreviation } => buffer.Emit(label, format | Format.Underline, address) with {
                Notes = buffer.Notes.Add($"{label}: {abbreviation.Text}"),
            },
            EmphasisInline emphasis => Collect(emphasis, buffer, format | ((emphasis.DelimiterChar, emphasis.DelimiterCount) switch {
                ('=', _) => Format.Mark,
                ('~', > 1) => Format.Strike,
                ('~', 1) => Format.Sub,
                ('^', _) => Format.Super,
                ('+', _) => Format.Underline,
                ('*' or '_', > 1) => Format.Strong,
                _ => Format.Emphasis,
            }), address),
            LinkInline link => Link(link, string.IsNullOrWhiteSpace(link.Title) ? buffer : buffer with { Notes = buffer.Notes.Add(link.Title) }, format, address),
            AutolinkInline auto => buffer.Emit(auto.Url, format | Format.Link, auto.IsEmail ? $"{Uri.UriSchemeMailto}:{auto.Url}" : auto.Url),
            LineBreakInline line => buffer.Emit(line.IsHard ? "\n" : " ", format, address),
            HtmlEntityInline entity => buffer.Emit(entity.Transcoded.ToString(), format, address),
            HtmlInline html => Markup(buffer, html.Tag, format, address, block: false),
            ContainerInline nested => Collect(nested, buffer, format, address),
            _ => buffer,
        });

    private static InlineBuffer Link(LinkInline link, InlineBuffer buffer, Format format, Option<string> address) {
        (Format styled, Option<string> target) = link.IsImage ? (format, address) : (format | Format.Link, Addressed(link) || address);
        return link.FirstChild is not null ? Collect(link, buffer, styled, target)
            : Optional(link.Title ?? link.Label ?? link.Url).Map(label => buffer.Emit(label, styled, target)).IfNone(buffer);
    }

    private static Option<string> Addressed(LinkInline link)
        => Optional(link.GetDynamicUrl?.Invoke() ?? link.Url).Filter(static address => !string.IsNullOrWhiteSpace(address));

    private Option<Interaction> Linked(Parsed parsed, string address)
        => (from navigate in Navigated
            from fragment in address is ['#', _, ..] ? Some(Uri.UnescapeDataString(address[1..])) : None
            from target in parsed.Fragments.TryGetValue(fragment, out Key? key) ? Some(key) : None
            select (Interaction)new Interaction.Press(_ => navigate(target)))
            || (from follow in Followed
                from uri in Uri.TryCreate(address, UriKind.RelativeOrAbsolute, out Uri? destination) ? Some(destination) : None
                select (Interaction)new Interaction.Press(_ => follow(uri)));

    private static InlineBuffer Markup(InlineBuffer seed, string raw, Format format, Option<string> address, bool block)
        => HtmlTokens.Read(raw).Fold(seed, (buffer, token) => token switch {
            { Type: HtmlTokenType.Character } => buffer.Emit(Spaced(buffer, token.Data), format, address),
            HtmlTagToken tag when s_htmlFormats.TryGetValue(tag.Name, out Format styled) => tag.Type switch {
                HtmlTokenType.EndTag => buffer.Tags.Map(static (held, index) => (held.Tag, Index: index)).Rev()
                    .Find(held => string.Equals(held.Tag, tag.Name, StringComparison.Ordinal))
                    .Map(held => buffer with { Tags = buffer.Tags.Take(held.Index).Strict() }).IfNone(buffer),
                HtmlTokenType.StartTag when !tag.IsSelfClosing => buffer with {
                    Tags = buffer.Tags.Add((tag.Name, styled, styled is Format.Link ? Optional(tag.GetAttribute(AttributeNames.Href)).Filter(static href => href.Length > 0) : None)),
                },
                _ => buffer,
            },
            HtmlTagToken tag when string.Equals(tag.Name, TagNames.Img, StringComparison.Ordinal) => Optional(tag.GetAttribute(AttributeNames.Alt)).Map(alt => buffer.Emit(alt, format, address)).IfNone(buffer),
            HtmlTagToken tag when string.Equals(tag.Name, TagNames.Td, StringComparison.Ordinal) || string.Equals(tag.Name, TagNames.Th, StringComparison.Ordinal)
                => tag.Type is HtmlTokenType.EndTag ? buffer.Emit("\t", format, address) : buffer,
            HtmlTagToken tag when block || string.Equals(tag.Name, TagNames.Br, StringComparison.Ordinal) => buffer with { Breaks = true },
            HtmlTagToken => buffer.Emit(raw, format | Format.Code, address),
            _ => buffer,
        });

    private static string Spaced(InlineBuffer buffer, string text)
        => buffer.Tags.Exists(static tag => tag.Format is Format.Code) ? text
            : text.Collapse() switch { var held => buffer.Breaks || buffer.Runs.Last.ForAll(static run => char.IsWhiteSpace(run.Text[^1])) ? held.TrimStart() : held };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class HtmlTokens {
    internal static Seq<HtmlToken> Read(string markup) {
        using TextSource source = new(markup);
        using HtmlTokenizer tokenizer = new(source, HtmlEntityProvider.ResolverExtended);
        return toSeq(LanguageExt.List.unfold(HtmlParseMode.PCData, mode => {
            tokenizer.State = mode;
            HtmlToken token = tokenizer.Get();
            return token.Type is HtmlTokenType.EndOfFile ? Option<(HtmlToken, HtmlParseMode)>.None
                : Some((token, token switch {
                    HtmlTagToken { Type: HtmlTokenType.StartTag, IsSelfClosing: false, Name: var name } => name switch {
                        _ when string.Equals(name, TagNames.Script, StringComparison.Ordinal) => HtmlParseMode.Script,
                        _ when string.Equals(name, TagNames.Style, StringComparison.Ordinal) => HtmlParseMode.Rawtext,
                        _ when string.Equals(name, TagNames.Title, StringComparison.Ordinal) => HtmlParseMode.RCData,
                        _ => mode,
                    },
                    HtmlTagToken { Type: HtmlTokenType.EndTag } => HtmlParseMode.PCData,
                    _ => mode,
                }));
        })).Strict();
    }
}
