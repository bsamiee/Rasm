using System.Globalization;
using System.Runtime.CompilerServices;
using AngleSharp.Dom;
using AngleSharp.Html;
using AngleSharp.Html.Dom;
using AngleSharp.Html.Parser;
using AngleSharp.Text;
using Markdig;
using Markdig.Extensions.CustomContainers;
using Markdig.Renderers.Html;
using Markdig.Syntax;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Traversals;
using Rasm.Typography;
using Rasm.Unicode;
using SuperLinq;

namespace Rasm.Skia.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DocumentView(string Source) : TextView(Source, TextDirection.Auto) {
    private sealed record Content(Func<int, View> Written, Func<Option<int>, View> Marker, bool Mirrors) {
        internal Seq<View> Drawn(Seq<Func<Content, View>> blocks) => blocks.Map(block => block(this)).Strict();
    }

    private sealed class Page {
        internal sealed record Leaf(int Row, Seq<(string Text, Option<StyleRole> Role, Option<string> Address)> Runs, bool Code, bool Captions,
            Option<StyleRole> Direction, Option<string> Language, Option<int> Level, Seq<string> Notes, Option<(Uri Address, Option<string> Label, Option<string> Title)> Picture) {
            internal string Content { get; } = string.Concat(Runs.Map(static run => run.Text));
        }

        private const string LanguagePrefix = "language-";

        private static readonly StyleRole s_struck = new();
        private static readonly StyleRole s_underlined = new();
        private static readonly StyleRole s_raised = new();
        private static readonly StyleRole s_lowered = new();
        private static readonly HashMap<TextDirection, StyleRole> s_directions = toHashMap(Enum.GetValues<TextDirection>().Select(static direction => (direction, new StyleRole())));

        private static readonly HashMap<string, StyleRole> s_roles = [
            (TagNames.B, StyleRole.Strong), (TagNames.Strong, StyleRole.Strong), (TagNames.Dt, StyleRole.Strong), (TagNames.Summary, StyleRole.Strong), (TagNames.Legend, StyleRole.Strong),
            (TagNames.I, StyleRole.Emphasis), (TagNames.Em, StyleRole.Emphasis), (TagNames.Cite, StyleRole.Emphasis), (TagNames.Dfn, StyleRole.Emphasis),
            (TagNames.Code, StyleRole.Code), (TagNames.Tt, StyleRole.Code), (TagNames.Samp, StyleRole.Code), (TagNames.Var, StyleRole.Code), (TagNames.Kbd, StyleRole.Keycap),
            (TagNames.Mark, StyleRole.Mark), (TagNames.Del, s_struck), (TagNames.S, s_struck), (TagNames.Strike, s_struck), (TagNames.Ins, s_underlined), (TagNames.U, s_underlined),
            (TagNames.Abbr, s_underlined), (TagNames.Sup, s_raised), (TagNames.Sub, s_lowered)];

        private static readonly HashSet<string> s_wrappers = [TagNames.Article, TagNames.Body, TagNames.Center, TagNames.Div, TagNames.Form, TagNames.Header, TagNames.Main,
            TagNames.Nav, TagNames.Section];

        private static readonly HashSet<string> s_blocks = [.. s_wrappers, .. s_surfaces.Keys, .. s_spoken.Keys, TagNames.Address, TagNames.BlockQuote, TagNames.Caption,
            TagNames.Dialog, TagNames.Dir, TagNames.Dt, TagNames.Fieldset, TagNames.Figcaption, TagNames.H1, TagNames.H2, TagNames.H3, TagNames.H4, TagNames.H5, TagNames.H6,
            TagNames.Hgroup, TagNames.Hr, TagNames.Legend, TagNames.Li, TagNames.Menu, TagNames.Ol, TagNames.P, TagNames.Summary, TagNames.Table, TagNames.Tbody, TagNames.Td,
            TagNames.Tfoot, TagNames.Th, TagNames.Thead, TagNames.Tr, TagNames.Ul];

        private static readonly HashSet<string> s_unread = [TagNames.Script, TagNames.Style, TagNames.Title, TagNames.Head, TagNames.Template, TagNames.NoScript, TagNames.Svg, TagNames.Col,
            TagNames.Colgroup, TagNames.Datalist, TagNames.Select, TagNames.Textarea, TagNames.Canvas, TagNames.Object, TagNames.Link, TagNames.Meta];

        internal static StyleSheet Faces { get; } = new(toHashMap(Seq((Role: s_struck, Style: new TextStyle { StrikeThrough = true }),
            (Role: s_underlined, Style: new TextStyle { Underline = UnderlineStyle.Solid }), (Role: s_raised, Style: new TextStyle { Variant = FontVariant.Superscript }),
            (Role: s_lowered, Style: new TextStyle { Variant = FontVariant.Subscript })).Map(static row => (row.Role, ViewStyle.Empty with { TextStyle = row.Style }))
            + toSeq(s_directions.AsIterable()).Map(static row => (Role: row.Value, ViewStyle.Empty with { TextStyle = new TextStyle { Direction = row.Key } }))));

        private readonly ILookup<int, int> _byRow;
        private readonly FrozenDictionary<string, int> _named;

        internal Seq<(Func<Content, View> Draw, Option<int> Lines)> Rows { get; }
        internal Seq<Key> Keys { get; }
        internal Seq<Leaf> Leaves { get; }
        internal SourceText Text { get; }
        internal HashMap<int, int> Folds { get; }

        internal Page(string source, Option<MarkdownPipeline> pipeline) {
            using IHtmlDocument document = new HtmlParser().ParseDocument(pipeline.Map(steps => Converted(source, steps)).IfNone(source));
            Func<INode, Seq<Seq<INode>>> grouped = memoUnsafe<INode, Seq<Seq<INode>>>(static parent =>
                toSeq(parent.ChildNodes.Where(static node => node is IText || (node is IElement element && !s_unread.Contains(element.LocalName)))
                    .Segment(static (node, before, _) => IsBlock(node) || IsBlock(before)).Select(static nodes => toSeq(nodes).Strict()))
                    .Filter(static nodes => nodes.Exists(static node => node is IElement || !string.IsNullOrWhiteSpace(node.TextContent))).Strict());
            Seq<Seq<INode>> rows = Optional(document.Body).Map(Rowed).IfNone([]);
            Seq<(int Row, Seq<INode> Nodes)> written = rows.Map((row, index) => toSeq(SuperEnumerable.TraverseDepthFirst(row,
                    nodes => nodes is [IElement element] && IsBlock(element) ? grouped(element) : []))
                .Filter(static nodes => nodes is not [IElement element] || !IsBlock(element)).Map(nodes => (Row: index, Nodes: nodes))).Flatten().Strict();
            Leaves = written.Map(static leaf => Read(leaf.Row, leaf.Nodes)).Strict();
            _byRow = Leaves.Index().ToLookup(static entry => entry.Item.Row, static entry => entry.Index);
            Text = SourceText.Of(Leaves.Map(static leaf => leaf.Content));
            System.Collections.Generic.Dictionary<INode, int> parts = written.Index().SelectMany(static leaf => leaf.Item.Nodes.Select(node => (Node: node, Part: leaf.Index)))
                .ToDictionary(static row => row.Node, static row => row.Part);
            _named = toSeq(document.All).Choose(element => from name in Stated(element, AttributeNames.Id) || Stated(element, AttributeNames.Name)
                                                           from part in toSeq(element.GetDescendantsAndSelf().Concat(element.GetAncestors()))
                                                               .Choose(node => parts.TryGetValue(node, out int index) ? Some(index) : None).Head
                                                           select (Name: name, Part: part))
                .DistinctBy(static row => row.Name, StringComparer.OrdinalIgnoreCase)
                .ToFrozenDictionary(static row => row.Name, static row => row.Part, StringComparer.OrdinalIgnoreCase);
            Keys = rows.Map((row, index) => row is [IElement { Id: { Length: > 0 } id }] && PartOf(new Key.Named(id)).Exists(part => RowOf(part) == index)
                ? new Key.Named(id) : (Key)new Key.Position((uint)index)).Strict();
            Rows = rows.Map(row => (Draw: Block(row), Lines: row is [IHtmlTableElement table] ? Some(table.Rows.Length) : None)).Strict();
            Seq<(int Row, int Level)> headings = rows.Choose(static (index, row) => row is [IHtmlHeadingElement heading] ? Some((index, LevelOf(heading))) : None).Strict();
            Folds = toHashMap(headings.Map((heading, index) => (heading.Row, End: headings.Skip(index + 1).Find(next => next.Level <= heading.Level)
                .Map(static next => next.Row).IfNone(Rows.Count))).Filter(static fold => fold.End - fold.Row > 1));

            Seq<Seq<INode>> Rowed(INode parent)
                => grouped(parent).Bind(nodes => nodes is [IElement element] && s_wrappers.Contains(element.LocalName) && !IsNote(element) && !IsMath(element)
                    && !IsAlert(element) ? Rowed(element) : [nodes]).Strict();

            Seq<Func<Content, View>> Children(INode parent) => grouped(parent).Map(Block).Strict();

            Func<Content, View> Block(Seq<INode> nodes) => nodes is [IElement element] && IsBlock(element) ? element switch {
                IHtmlHrElement => static _ => Divider(PhysicalAxis.Vertical),
                IHtmlTableElement table => Tabled(table),
                IHtmlOrderedListElement or IHtmlUnorderedListElement => Listed(element),
                _ when element is IHtmlQuoteElement || IsAlert(element) => Quoted(element),
                _ => Stacked(element),
            } : Written(parts[nodes[0]]);

            static Func<Content, View> Written(int part) => content => content.Written(part);

            Func<Content, View> Stacked(IElement element)
                => Stack(Children(element), IsNote(element) ? Some(StyleRole.Section) : s_surfaces.Find(element.LocalName), s_spoken.Find(element.LocalName));

            static Func<Content, View> Stack(Seq<Func<Content, View>> children, Option<StyleRole> surface, Option<AccessibilityRole> spoken)
                => surface.IsNone && spoken.IsNone && children is [var only] ? only
                    : content => new Flex(PhysicalAxis.Vertical, content.Drawn(children)) { Style = new(surface), Accessibility = new() { Role = spoken } };

            Func<Content, View> Quoted(IElement element) {
                View edge = toSeq(element.ClassList).Choose(s_alerts.Find).Fold(Divider(PhysicalAxis.Horizontal), static (held, tone) => held.WithState(tone));
                Seq<Func<Content, View>> children = Children(element);
                return content => new Flex(PhysicalAxis.Horizontal, edge, new Flex(PhysicalAxis.Vertical, content.Drawn(children)).Stretched(PhysicalAxis.Horizontal));
            }

            Func<Content, View> Listed(IElement list) {
                Seq<Seq<INode>> items = grouped(list);
                int step = list is IHtmlOrderedListElement { IsReversed: true } ? -1 : 1;
                Option<int> start = list is IHtmlOrderedListElement ordered ? Some(ordered.IsReversed && !ordered.HasAttribute(AttributeNames.Start)
                    ? items.Count(static nodes => nodes is [IHtmlListItemElement]) : ordered.Start) : None;
                Seq<Func<Content, View>> entries = items.Offsets(start,
                    (number, nodes) => nodes is [IHtmlListItemElement item] ? Ordinal(item, number).Map(at => at + step) : number,
                    (nodes, number) => nodes is [IHtmlListItemElement item] ? Listing(item, Ordinal(item, number)) : Block(nodes)).Strict();
                return Stack(entries, None, AccessibilityRole.List);

                static Option<int> Ordinal(IHtmlListItemElement item, Option<int> number)
                    => number.Map(at => item.Value ?? at);
            }

            Func<Content, View> Listing(IHtmlListItemElement item, Option<int> number) {
                Option<bool> check = grouped(item).Head.Bind(static nodes => nodes.Bind(static node => toSeq(node.GetDescendantsAndSelf()))
                    .Choose(static node => node is IHtmlInputElement box && IsCheckBox(box) ? Some(box.IsDefaultChecked) : None).Head);
                Seq<Func<Content, View>> children = Children(item);
                return content => new Flex(PhysicalAxis.Horizontal, [
                    .. check.IsSome ? Seq<View>() : [content.Marker(number)], new Flex(PhysicalAxis.Vertical, content.Drawn(children)).Stretched(PhysicalAxis.Horizontal),
                ]) {
                    Style = ElementStyle.None with { States = check.IfNone(noneValue: false) ? [StyleState.Chosen] : [] },
                    Accessibility = new() { Role = check.IsSome ? AccessibilityRole.CheckBox : AccessibilityRole.ListItem },
                }.Stretched(PhysicalAxis.Horizontal);
            }

            Func<Content, View> Tabled(IHtmlTableElement table) {
                Seq<IHtmlTableRowElement> lines = toSeq(table.Rows).Strict();
                int columns = lines.Map(static line => toSeq(line.Cells).Sum(static cell => cell.ColumnSpan)).Max(0);
                Seq<Sizing> widths = toSeq(table.Children.OfType<IHtmlTableColumnElement>().SelectMany(static parent =>
                    parent.Children.OfType<IHtmlTableColumnElement>().DefaultIfEmpty(parent).SelectMany(column => Enumerable.Repeat(
                        (Width(column) || Width(parent)).IfNone(Sizing.Content), int.Max(1, column.Span)))).Take(columns));
                Tracks tracks = new(toSeq(Range(0, columns)).Map(index => widths.At(index).IfNone(Sizing.Content)).Strict());
                Seq<Seq<Func<Content, View>>> cells = lines.Map(line => toSeq(line.Cells).Map(Cell).Strict()).Strict();
                Option<Func<Content, View>> caption = Optional(table.Caption).Map(Stacked);
                return GridOf(tracks, cells, caption);

                static Option<Sizing> Width(IElement element)
                    => (Styled(element, AttributeNames.Width) || Stated(element, AttributeNames.Width))
                        .Bind<Sizing>(static width => width switch {
                            [.. var share, '%'] when float.TryParse(share, CultureInfo.InvariantCulture, out float percent) && float.IsFinite(percent) && percent >= 0f
                                => new Sizing.Share(Fraction.Clamped(percent / 100f)),
                            _ when float.TryParse(width.EndsWith("px", StringComparison.OrdinalIgnoreCase) ? width.AsSpan(..^2) : width.AsSpan(),
                                NumberStyles.Float, CultureInfo.InvariantCulture, out float pixels) && float.IsFinite(pixels) && pixels >= 0f => new Sizing.Fixed(new StyleLength(pixels)),
                            _ => None,
                        });
            }

            static Func<Content, View> GridOf(Tracks tracks, Seq<Seq<Func<Content, View>>> cells, Option<Func<Content, View>> caption) => content => {
                View grid = new Grid(tracks, cells.Map(content.Drawn).Strict()) {
                    Accessibility = new() { Role = AccessibilityRole.Grid, Grid = new AccessibilityGrid { RowCount = cells.Count, ColumnCount = tracks.Sizes.Count } },
                };
                return caption.Map<View>(draw => new Flex(PhysicalAxis.Vertical, draw(content), grid)).IfNone(grid);
            };

            Func<Content, View> Cell(IHtmlTableCellElement cell) {
                bool heads = cell is IHtmlTableHeaderCellElement;
                Seq<Func<Content, View>> children = Children(cell);
                TrackSpan span = new(int.Max(1, cell.ColumnSpan), int.Max(1, cell.RowSpan));
                Option<string> side = Styled(cell, "text-align") || Stated(cell, AttributeNames.Align);
                Option<bool> reversed = toSeq(cell.GetAncestors().OfType<IElement>().Prepend(cell)).Choose(Direction).Head.Map(direction => direction switch {
                    TextDirection.LeftToRight => false,
                    TextDirection.RightToLeft => true,
                    TextDirection.Auto => Meziantou.Framework.UnicodeBidi.GetParagraphLevel(cell.TextContent) is 1,
                });
                bool center = side.Exists(static value => value.Isi("center"));
                bool end = side.Exists(static value => value.Isi("end"));
                Option<bool> right = side.Exists(static value => value.Isi("right")) ? Some(value: true)
                    : side.Exists(static value => value.Isi("left")) ? Some(value: false) : reversed.Map(rtl => rtl != end);
                return content => new Flex(PhysicalAxis.Vertical, content.Drawn(children)) {
                    Style = heads ? StyleRole.Header : StyleRole.Cell,
                    BoxSizing = BoxSizing.Content with { Span = span },
                    Align = center ? UnitPoint.Top : right.Map(value => value != content.Mirrors).IfNone(end) ? UnitPoint.TopTrailing : UnitPoint.Start,
                    Accessibility = new() { Role = AccessibilityRole.GridCell, Grid = new AccessibilityGrid { IsHeader = heads } },
                };
            }
        }

        private static Option<string> Stated(IElement element, string attribute) => Optional(element.GetAttribute(attribute)?.Trim()).Filter(static text => text.Length > 0);
        private static Option<TextDirection> Direction(IElement element) => (element as IHtmlElement)?.Direction?.Trim() switch {
            { } value when value.Isi("ltr") => TextDirection.LeftToRight,
            { } value when value.Isi("rtl") => TextDirection.RightToLeft,
            { } value when value.Isi("auto") => TextDirection.Auto,
            _ => None,
        };
        private static bool IsCheckBox(IHtmlInputElement box) => box.Type.Isi(InputTypeNames.Checkbox);

        private static int LevelOf(IHtmlHeadingElement heading) => heading.LocalName[^1] - '0';
        private static bool IsMath(IElement element) => element.ClassList.Contains("math");

        // --- [PLACES]

        internal Option<int> PartOf(Key key) => key switch {
            Key.Named { Name: var name } => _named.TryGetValue(name, out int part) ? Some(part) : None,
            Key.Ordinal { Index: var index } when index < Leaves.Count => Some((int)index),
            Key.Ordinal { } or Key.Position { } or Key.Slot { } or Key.Path { } => None,
        };

        internal Option<int> PartIn(int row) => toSeq(_byRow[row]).Head;
        internal int RowOf(int part) => Leaves[part].Row;
        internal int RowOf(Key key) => key is Key.Named named ? RowOf(_named[named.Name]) : (int)((Key.Position)key).Index;

        internal float Estimated(int row, Func<string, float> prose, Func<string, float> code, float line)
            => Rows[row].Lines.Map(count => count * line).IfNone(() => float.Max(prose(""), _byRow[row].Sum(part => (Leaves[part].Code ? code : prose)(Leaves[part].Content))));

        // --- [BLOCKS]

        private static bool IsNote(IElement element) => string.Equals(element.GetAttribute(AttributeNames.Role), "note", StringComparison.Ordinal);
        private static bool IsAlert(IElement element) => element.ClassList.Contains("markdown-alert");
        private static bool IsBlock(INode node) => node is IElement element && !s_unread.Contains(element.LocalName) && (s_blocks.Contains(element.LocalName) || element.Children.Any(IsBlock));

        private static Option<string> Styled(IElement element, string property)
            => Optional(element.GetAttribute(AttributeNames.Style)).ToSeq().Bind(static style => toSeq(style.Split(';'))).Choose(rule => rule.Split(':', 2) is [var name, var value]
                && string.Equals(name.Trim(), property, StringComparison.OrdinalIgnoreCase) ? Some(value.Trim()) : None).Last;

        private static string Converted(string markdown, MarkdownPipeline pipeline) {
            MarkdownDocument parsed = Markdown.Parse(markdown, pipeline);
            toSeq(parsed.Descendants<CustomContainer>()).Iter(static box => box.GetAttributes().AddPropertyIfNotExist(AttributeNames.Role, "note"));
            return parsed.ToHtml(pipeline);
        }

        // --- [INLINES]

        private static Leaf Read(int row, Seq<INode> nodes) {
            Seq<IElement> above = toSeq(nodes[0].GetAncestors().OfType<IElement>()).Strict();
            Seq<IElement> within = nodes.Bind(static node => toSeq(node.GetDescendantsAndSelf().OfType<IElement>())).Strict();
            bool math = above.Exists(IsMath);
            bool code = math || above.Exists(static element => element is IHtmlPreElement);
            return new(row, code ? [(math ? Unquoted(Raw()) : Raw().TrimEnd('\r', '\n'), None, None)]
                : Collapsed(Runs(nodes, above.Rev().Fold((Option<StyleRole>.None, Option<string>.None), Inherited))),
                Code: code,
                Captions: above.Exists(static element => element is IHtmlTableCaptionElement || element.LocalName.Is(TagNames.Figcaption)),
                Direction: above.Choose(Direction).Head.Bind(s_directions.Find),
                Language: (within + above).Bind(static element => toSeq(element.ClassList)).Find(static name => name.StartsWith(LanguagePrefix, StringComparison.Ordinal))
                    .Map(static name => name[LanguagePrefix.Length..]),
                Level: above.Choose(static element => element is IHtmlHeadingElement heading ? Some(LevelOf(heading)) : None).Head,
                Notes: within.Choose(static element => Stated(element, AttributeNames.Title).Map(title => element.LocalName.Is(TagNames.Abbr) ? $"{element.TextContent}: {title}" : title))
                    .Distinct().Strict(),
                Picture: toSeq(within.OfType<IHtmlImageElement>().Take(2)) is [var only] && string.IsNullOrWhiteSpace(Raw())
                    ? Stated(only, AttributeNames.Src).Bind(static address => Uri.TryCreate(address, UriKind.RelativeOrAbsolute, out Uri? uri) ? Some(uri) : None)
                        .Map(uri => (uri, Stated(only, AttributeNames.Alt), Stated(only, AttributeNames.Title))) : None);

            string Raw() => string.Concat(nodes.Map(static node => node.TextContent));
        }

        private static Seq<(string Text, Option<StyleRole> Role, Option<string> Address)> Runs(Seq<INode> nodes, (Option<StyleRole> Role, Option<string> Address) inherited) {
            (Option<StyleRole> role, Option<string> address) = inherited;
            return nodes.Bind(node => node switch {
                IText text => [(text.Data.Collapse(), role, address)],
                IElement element when s_unread.Contains(element.LocalName) => [],
                IElement element when IsMath(element) => [(Unquoted(element.TextContent), role.Map(StyleRole.Code.Over).IfNone(StyleRole.Code), address)],
                IHtmlBreakRowElement => [("\n", role, address)],
                IHtmlImageElement image => [($"{image.AlternativeText ?? image.Title}", role, address)],
                IHtmlInputElement box => [(IsCheckBox(box) ? box.IsDefaultChecked ? "\u2611 " : "\u2610 " : "", role, address)],
                IElement element when element is IHtmlInlineFrameElement or IHtmlMediaElement => Stated(element, AttributeNames.Src).Map(source =>
                    (Text: Stated(element, AttributeNames.Title).IfNone(source), Role: Some(StyleRole.Link), Address: Some(source))).ToSeq(),
                IElement element => Runs(toSeq(element.ChildNodes), Inherited(inherited, element)),
                _ => [],
            });
        }

        private static (Option<StyleRole> Role, Option<string> Address) Inherited((Option<StyleRole> Role, Option<string> Address) parent, IElement element) {
            Option<string> address = element is IHtmlAnchorElement ? Stated(element, AttributeNames.Href) : None;
            Option<StyleRole> role = address.Map(static _ => StyleRole.Link) || s_roles.Find(element.LocalName);
            return ((role.ToSeq() + Direction(element).Bind(s_directions.Find).ToSeq()).Fold(parent.Role, static (held, inner) => held.Map(inner.Over).IfNone(inner)), address || parent.Address);
        }

        private static string Unquoted(string math) => math.Trim() is ['\\', '(' or '[', .. var held, '\\', ')' or ']'] ? held.Trim() : math.Trim();

        private static Seq<(string Text, Option<StyleRole> Role, Option<string> Address)> Collapsed(Seq<(string Text, Option<StyleRole> Role, Option<string> Address)> runs) {
            Seq<(string Text, Option<StyleRole> Role, Option<string> Address)> joined = runs.Fold(runs.Take(0), static (held, run) =>
                (held.Last.ForAll(static last => char.IsWhiteSpace(last.Text[^1])) ? run.Text.TrimStart(' ') : run.Text) switch {
                    "" => held,
                    var text => held.Add((text, run.Role, run.Address)),
                });
            return joined.Last.Map(last => last.Text.TrimEnd() is { Length: > 0 } text ? joined.Init.Add((text, last.Role, last.Address)) : joined.Init).IfNone(joined).Strict();
        }
    }

    private static readonly MarkdownPipeline s_markdown = new MarkdownPipelineBuilder().UseAdvancedExtensions().Build();
    private static readonly StyleRole s_prose = new();
    private static readonly ConditionalWeakTable<DocumentView, Lazy<Page>> s_pages = [];

    private static readonly HashMap<string, StyleRole> s_surfaces = [(TagNames.Pre, StyleRole.Section), (TagNames.Figure, StyleRole.Section), (TagNames.Aside, StyleRole.Section),
        (TagNames.Details, StyleRole.Section), (TagNames.Footer, StyleRole.Quiet)];

    private static readonly HashMap<string, AccessibilityRole> s_spoken = [(TagNames.Dl, AccessibilityRole.List), (TagNames.Dd, AccessibilityRole.ListItem)];

    private static readonly HashMap<string, StyleState> s_alerts = [("markdown-alert-tip", StyleState.Good), ("markdown-alert-important", StyleState.Highlighted),
        ("markdown-alert-warning", StyleState.Warning), ("markdown-alert-caution", StyleState.Refused)];

    public Option<MarkdownPipeline> Pipeline { get; init; } = s_markdown;
    public Func<Option<string>, string, Seq<Span>> Tokens { get; init; } = static (_, code) => [code];
    public Option<Func<Uri, Option<ImageSource>>> Pictured { get; init; }
    public ImageRules Pictures { get; init; } = ImageRules.Default with { Fit = ImageFit.ScaleDown };
    public Func<Option<int>, CultureInfo, View> Marker { get; init; } = static (number, culture) => new Text(number.Map(at => $"{culture.Figure(at)}.").IfNone("\u2022"));
    public bool Foldable { get; init; }
    public Option<Func<Uri, IO<Unit>>> Followed { get; init; }
    public Option<Func<Key, IO<Unit>>> Navigated { get; init; }

    private Page Parsed => s_pages.GetValue(this, static view => new(() => new Page(view.Source, view.Pipeline))).Value;
    internal override SourceText Parts => Parsed.Text;

    public override View Build(BuildContext context) {
        Page page = context.Remembered((Source, Pipeline), _ => Parsed);
        Reader reader = new(context, Key.IfNone(static () => new Key.Named(nameof(DocumentView))), this);
        Option<Bound<TextSelection>> selection = reader.Selecting(Selection, page.Text.Content);
        ILookup<int, LineMark> marked = context.Remembered(Marks, LineMark.ByLine).Lines;
        Content content = new(Written, number => Marker(number, reader.Culture), context.RightToLeft);
        Option<int> seen = Anchor.Bind(page.PartOf) || page.Text.Caret(selection);
        Folding folding = reader.Folded(Foldable ? page.Folds : [], row => page.Keys[row], Closed, seen.Map(page.RowOf),
            row => page.PartIn(row).Bind(part => page.Text.Reached(selection, part)));
        Interaction.Choose rows = context.Remembered((page, folding.Closed), static given => Folding.Shown(given.page.Keys.Count, given.Closed, row => given.page.Keys[row]));
        Func<Key, float> estimate = context.Remembered((page, Prose: context.Heights(TypeRole.Body), Code: context.Heights(TypeRole.Code), context.Theme.Control),
            static given => new Func<Key, float>(key => given.page.Estimated(given.page.RowOf(key), given.Prose, given.Code, given.Control)));
        return page.Keys.IsEmpty ? Empty : reader.Searched(new Scroll(PhysicalAxis.Vertical, new List(PhysicalAxis.Vertical, rows.Keys, Row) {
            Estimate = estimate,
            Rows = StyleRole.Flex,
            Style = new(s_prose) {
                Rules = context.Remembered((Direction, TabSize), static given => Page.Faces.With(s_prose, ViewStyle.Unpainted with {
                    TextStyle = new TextStyle { Direction = given.Direction is TextDirection.Auto ? None : Some(given.Direction) },
                    Lengths = [(LengthProperty.Inset, Gap.Inset), (LengthProperty.Gap, Gap.Inner)],
                }).With(StyleRole.Code, ViewStyle.Empty with { TextStyle = new TextStyle { Direction = TextDirection.LeftToRight, Tab = given.TabSize } }))
            },
            Behavior = Behavior.None with { Interaction = rows with { Anchor = seen.Map(part => page.Keys[page.RowOf(part)]) } },
        }).Grown(), page.Text, selection);

        View Row(Key key) {
            int row = page.RowOf(key);
            Option<int> target = seen.Filter(part => page.RowOf(part) == row);
            Option<string> heading = folding.Folds.Find(row).Bind(_ => page.PartIn(row)).Map(part => reader.Say("Section", ("heading", page.Leaves[part].Content)));
            View block = page.Rows[row].Draw(content);
            View drawn = (block is Text ? block : new Layers(block) {
                Behavior = Behavior.None with { Interaction = target.Map(LineKey).Map<Interaction>(static key => new Interaction.Choose([key]) { Anchor = key }) },
            }).Stretched(PhysicalAxis.Horizontal);
            return (folding.Folds.IsEmpty ? drawn : new Flex(PhysicalAxis.Horizontal, [
                .. Reader.Chevron(folding, row, _ => heading), drawn, .. folding.Closed.Find(row).Map(_ => Reader.Badge("\u2026", folding.Toggle(row), heading)).ToSeq(),
            ]).Stretched(PhysicalAxis.Horizontal)) with { Key = key };
        }

        View Written(int part) {
            Page.Leaf leaf = page.Leaves[part];
            return (from picture in leaf.Picture
                    from read in Pictured
                    from source in read(picture.Address)
                    select (View)new Flex(PhysicalAxis.Horizontal, new Image(source) {
                        Rules = Pictures,
                        Accessibility = new() { Label = picture.Label },
                        Behavior = Behavior.None with { Help = picture.Title.Map<View>(static title => new Text(title)) },
                    }) { Key = LineKey(part) }).IfNone(() => leaf.Content.Length is 0 ? Empty : Worded(leaf, part));
        }

        View Worded(Page.Leaf leaf, int part) {
            HashMap<string, Interaction> links = toHashMap(leaf.Runs.Choose(static run => run.Address).Distinct().Choose(address => Linked(address).Map(run => (address, run))));
            Seq<Span> runs = leaf.Code ? Tokens(leaf.Language, leaf.Content) : leaf.Runs.Map(run => new Span(run.Text) { Role = run.Role, Interaction = run.Address.Bind(links.Find) }).Strict();
            (Seq<Span> spans, HashSet<StyleState> states, Option<string> help) = reader.Written(leaf.Content, runs, toSeq(marked[part]) + MarksAt(part), leaf.Notes);
            Option<StyleRole> role = leaf.Code ? Some(StyleRole.Code) : leaf.Captions ? Some(StyleRole.Caption) : None;
            View text = page.Text.Selectable(new Text(spans) {
                Key = LineKey(part),
                Role = leaf.Level.Map(static level => level > 1 ? TypeRole.Heading : TypeRole.Title) || (leaf.Code ? Some(TypeRole.Code) : leaf.Captions ? Some(TypeRole.Note) : None),
                Style = new(leaf.Direction.Map(direction => role.Map(direction.Over).IfNone(direction)) || role),
                Behavior = Behavior.None with { Help = help.Map<View>(static note => new Text(note)) },
                Accessibility = new() { Role = leaf.Level.Map(static _ => AccessibilityRole.Heading), Level = leaf.Level, Help = help },
            }, part, selection).Stretched(PhysicalAxis.Horizontal);
            return states.IsEmpty ? text : new Layers(text) { Style = new(StyleRole.Line) { States = states } }.Stretched(PhysicalAxis.Horizontal);
        }

        Option<Interaction> Linked(string address)
            => (from fragment in address is ['#', _, ..] ? Some(Uri.UnescapeDataString(address[1..])) : None
                from part in page.PartOf(new Key.Named(fragment))
                from run in Navigated.Map(navigate => navigate(new Key.Named(fragment))) || page.Text.Reached(selection, part, whole: true)
                select (Interaction)new Interaction.Press(_ => run))
                || (from follow in Followed
                    from uri in Uri.TryCreate(address, UriKind.RelativeOrAbsolute, out Uri? destination) ? Some(destination) : None
                    select (Interaction)new Interaction.Press(_ => follow(uri)));
    }
}
