using System.ComponentModel;
using System.Globalization;
using AngleSharp.Dom;
using AngleSharp.Html.Dom;
using AngleSharp.Html.Parser;
using AngleSharp.Text;
using Markdig;
using Markdig.Extensions.CustomContainers;
using Markdig.Renderers.Html;
using Markdig.Syntax;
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
using Rasm.Unicode;
using SuperLinq;

namespace Rasm.Skia.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Shows Markdown, or a web page where Pipeline is none. It can be searched, folded, selected and copied, and lays out only the blocks in sight")]
public sealed record DocumentView(string Source) : View.Component {
    private static readonly MarkdownPipeline s_markdown = new MarkdownPipelineBuilder().UseAdvancedExtensions().Build();
    private static readonly StyleRole s_prose = new();
    private static readonly ImageRules s_picture = ImageRules.Default with { Fit = ImageFit.ScaleDown };
    private static readonly HashMap<string, StyleRole> s_surfaces = [(TagNames.Pre, StyleRole.Section), (TagNames.Figure, StyleRole.Section), (TagNames.Aside, StyleRole.Section),
        (TagNames.Details, StyleRole.Section), (TagNames.Footer, StyleRole.Quiet)];
    private static readonly HashMap<string, AccessibilityRole> s_spoken = [(TagNames.Dl, AccessibilityRole.List), (TagNames.Dd, AccessibilityRole.ListItem)];
    private static readonly HashMap<string, StyleState> s_alerts = [("markdown-alert-tip", StyleState.Good), ("markdown-alert-important", StyleState.Highlighted),
        ("markdown-alert-warning", StyleState.Warning), ("markdown-alert-caution", StyleState.Refused)];

    [Description("Turns Markdown into the page. Without one the source is a web page already")]
    public Option<MarkdownPipeline> Pipeline { get; init; } = s_markdown;
    [Description("Styles a block of code, given its language and its text")]
    public Func<Option<string>, string, Seq<Span>> Tokens { get; init; } = static (_, code) => [code];
    public Option<Func<Uri, Option<ImageSource>>> Pictured { get; init; }
    public Seq<LineMark> Marks { get; init; }
    [Description("Whether a heading folds what stands under it")]
    public bool Foldable { get; init; }
    [Description("Headings that are closed. Without it the session keeps them")]
    public Option<Bound<HashSet<Key>>> Closed { get; init; }

    // --- [FINDING]

    public Search Find { get; init; } = Search.Everything;
    [Description("Words typed into a field above the page, found together with Find. Without it the session keeps them")]
    public Option<Bound<string>> Query { get; init; }
    [Description("Whether the field stands there without a Query of the caller's")]
    public bool Searchable { get; init; } = true;

    // --- [GOING]

    [Description("Text a person selects and copies, out of PlainText. Without it the session keeps the place")]
    public Option<Bound<TextSelection>> Selection { get; init; }
    [Description("Opens the address of a link")]
    public Option<Func<Uri, IO<Unit>>> Followed { get; init; }
    [Description("Goes to a place in the page a link points to. Without it the page scrolls there and selects it")]
    public Option<Func<Key, IO<Unit>>> Navigated { get; init; }
    [Description("Place to scroll to: the id of an element by name, or a part by KeyAt")]
    public Option<Key> Anchor { get; init; }
    public TextDirection Direction { get; init; } = TextDirection.Auto;
    public int TabSize { get; init; } = 4;

    [Description("What the page says, as a selection of a person holds it")]
    public string PlainText() => new Page(Source, Pipeline).Text.Content;

    public Key KeyAt(int offset) => PartKey(new Page(Source, Pipeline).Text.PartAt(offset));

    private static Key.Ordinal PartKey(int part) => new((uint)part);

    [Description("Every place the words stand, folded parts included, as ranges a selection of PlainText takes")]
    public Seq<System.Range> Matches(Search find, CultureInfo culture) => new Page(Source, Pipeline).Text.Matches(find, culture);

    public override View Build(BuildContext context) {
        Page page = context.Remembered((Source, Pipeline), static given => new Page(given.Source, given.Pipeline));
        Reader reader = new(context, Key.IfNone(static () => new Key.Named(nameof(DocumentView))), Find, Query, Searchable);
        Option<Bound<TextSelection>> selection = reader.Selecting(Selection, page.Text.Content);
        HashMap<int, Seq<LineMark>> marked = context.Remembered(Marks, LineMark.ByLine);
        Seq<(Bound<TextSelection> Into, System.Range At)> hits = reader.Found(page.Text, selection);
        Option<int> seen = Anchor.Bind(page.PartOf) || selection.Bind(static bound => bound.Value).Filter(held => held.HasSelection
            && (held.Range == page.Text.Whole(page.Text.PartAt(held.Range.Start)).Range || hits.Exists(hit => (hit.At.Start.Value, hit.At.End.Value) == held.Range)))
            .Map(held => page.Text.PartAt(held.Range.Start));
        Folding folding = reader.Folded(Foldable ? page.Folds : [], row => page.Keys[row], Closed, seen.Map(page.RowOf),
            row => page.PartIn(row).Map(part => page.Text.Reached(selection, part)).IfNone(unitIO));
        Interaction.Choose rows = context.Remembered((page, folding.Closed),
            static given => new Interaction.Choose(Folding.Shown(given.page.Keys.Count, given.Closed).Map(row => given.page.Keys[row]).Strict()));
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
        }).Grown(), hits);

        View Row(Key key) {
            int row = page.RowOf(key);
            Option<int> target = seen.Filter(part => page.RowOf(part) == row);
            string heading = string.Concat(folding.Folds.Find(row).Bind(_ => page.PartIn(row)).Map(part => reader.Say("Section", ("heading", page.Text[part]))).ToSeq());
            View drawn = new Layers(Drawn(page.Rows[row])) {
                Behavior = Behavior.None with { Interaction = target.Map<Interaction>(static part => new Interaction.Choose([PartKey(part)]) { Anchor = PartKey(part) }) },
            }.Stretched(PhysicalAxis.Horizontal);
            return (folding.Folds.IsEmpty ? drawn : new Flex(PhysicalAxis.Horizontal, [
                .. Reader.Chevron(folding, row, _ => heading), drawn, .. folding.Closed.Find(row).Map(_ => Reader.Badge("\u2026", folding.Toggle(row), heading)).ToSeq(),
            ]).Stretched(PhysicalAxis.Horizontal)) with { Key = key };
        }

        // --- [BLOCKS]

        View Drawn(Seq<INode> nodes) => nodes is [IElement element] && Page.IsBlock(element) ? Block(element) : Written(nodes);

        View Block(IElement element) => element switch {
            IHtmlHrElement => Divider(PhysicalAxis.Vertical),
            IHtmlTableElement table => Tabled(table),
            IHtmlOrderedListElement list => Listed(list, index => $"{reader.Culture.Figure(list.Start + (list.IsReversed ? -index : index))}."),
            IHtmlUnorderedListElement list => Listed(list, static _ => "\u2022"),
            _ when element is IHtmlQuoteElement || Page.IsAlert(element) => Quoted(element),
            _ => Stacked(element),
        };

        Seq<View> Children(INode parent) => Page.Grouped(parent).Map(Drawn).Strict();

        View Stacked(IElement element) {
            Seq<View> children = Children(element);
            Option<StyleRole> surface = Page.IsNote(element) ? Some(StyleRole.Section) : s_surfaces.Find(element.LocalName);
            Option<AccessibilityRole> spoken = s_spoken.Find(element.LocalName);
            return surface.IsNone && spoken.IsNone && children is [var only] ? only
                : new Flex(PhysicalAxis.Vertical, children) { Style = new(surface), Accessibility = new() { Role = spoken } };
        }

        View Quoted(IElement element)
            => new Flex(PhysicalAxis.Horizontal, toSeq(element.ClassList).Choose(s_alerts.Find).Fold(Divider(PhysicalAxis.Horizontal), static (edge, tone) => edge.WithState(tone)),
                new Flex(PhysicalAxis.Vertical, Children(element)).Stretched(PhysicalAxis.Horizontal));

        View Listed(IElement list, Func<int, string> marker)
            => new Flex(PhysicalAxis.Vertical, Page.Grouped(list).Map((nodes, index) => nodes is [IHtmlListItemElement item] ? Listing(item, marker(index)) : Drawn(nodes))) {
                Accessibility = new() { Role = AccessibilityRole.List },
            };

        View Listing(IHtmlListItemElement item, string marker) {
            Option<IHtmlInputElement> check = Page.Grouped(item).Head.Bind(static nodes => nodes.Bind(static node => toSeq(node.GetDescendantsAndSelf()))
                .Choose(static node => node is IHtmlInputElement box && Page.IsCheckBox(box) ? Some(box) : None).Head);
            return new Flex(PhysicalAxis.Horizontal, [
                .. check.IsSome ? Seq<View>() : [new Text(marker)], new Flex(PhysicalAxis.Vertical, Children(item)).Stretched(PhysicalAxis.Horizontal),
            ]) {
                Style = ElementStyle.None with { States = check.Exists(static box => box.IsDefaultChecked) ? [StyleState.Chosen] : [] },
                Accessibility = new() { Role = check.IsSome ? AccessibilityRole.CheckBox : AccessibilityRole.ListItem },
            }.Stretched(PhysicalAxis.Horizontal);
        }

        View Tabled(IHtmlTableElement table) {
            Seq<IHtmlTableRowElement> lines = toSeq(table.Rows).Strict();
            int columns = lines.Map(static line => toSeq(line.Cells).Sum(static cell => cell.ColumnSpan)).Max(0);
            Seq<Sizing> widths = toSeq(table.GetDescendants().OfType<IHtmlTableColumnElement>()).Map(static column => Page.Styled(column, AttributeNames.Width)
                .Bind(static width => width is [.. var share, '%'] && float.TryParse(share, CultureInfo.InvariantCulture, out float percent) ? Some(percent) : None)
                .Map<Sizing>(static percent => new Sizing.Share(Fraction.Clamped(percent / 100f))).IfNone(Sizing.Content)).Strict();
            View grid = new Grid(new Tracks(toSeq(Range(0, columns)).Map(index => widths.At(index).IfNone(Sizing.Content)).Strict()),
                lines.Map(line => toSeq(line.Cells).Map<View>(Cell).Strict()).Strict()) {
                Accessibility = new() { Role = AccessibilityRole.Grid, Grid = new AccessibilityGrid { RowCount = lines.Count, ColumnCount = columns } },
            };
            return Optional(table.Caption).Map<View>(caption => new Flex(PhysicalAxis.Vertical, Stacked(caption), grid)).IfNone(grid);
        }

        View Cell(IHtmlTableCellElement cell) {
            bool heads = cell is IHtmlTableHeaderCellElement;
            return new Flex(PhysicalAxis.Vertical, Children(cell)) {
                Style = heads ? StyleRole.Header : StyleRole.Cell,
                BoxSizing = BoxSizing.Content with { Span = new TrackSpan(int.Max(1, cell.ColumnSpan), int.Max(1, cell.RowSpan)) },
                Align = new UnitPoint((Optional(cell.GetAttribute(AttributeNames.Align)) || Page.Styled(cell, "text-align")).Map(static side => side switch {
                    "center" => Fraction.Half,
                    "right" or "end" => Fraction.MaxValue,
                    _ => Fraction.MinValue,
                }).IfNone(Fraction.MinValue), Fraction.MinValue),
                Accessibility = new() { Role = AccessibilityRole.GridCell, Grid = new AccessibilityGrid { IsHeader = heads } },
            };
        }

        // --- [TEXT]

        View Written(Seq<INode> nodes) {
            int part = page.PartOf(nodes[0]);
            Page.Leaf leaf = page.Leaves[part];
            return leaf.Picture.Bind(Shown).IfNone(() => leaf.Content.Length is 0 ? Empty : Worded(leaf, part));
        }

        Option<View> Shown(IHtmlImageElement image)
            => from read in Pictured
               from address in Page.Stated(image, AttributeNames.Src)
               from uri in Uri.TryCreate(address, UriKind.RelativeOrAbsolute, out Uri? parsed) ? Some(parsed) : None
               from source in read(uri)
               select (View)new Flex(PhysicalAxis.Horizontal, new Image(source) {
                   Rules = s_picture,
                   Accessibility = new() { Label = Page.Stated(image, AttributeNames.Alt) },
                   Behavior = Behavior.None with { Help = Page.Stated(image, AttributeNames.Title).Map<View>(static title => new Text(title)) },
               });

        View Worded(Page.Leaf leaf, int part) {
            Seq<LineMark> marks = marked.Find(part).IfNone([]);
            Option<string> help = AccessibilityProperties.Joined(leaf.Notes + marks.Choose(static mark => mark.Help));
            HashSet<StyleState> states = toHashSet(marks.Filter(static mark => mark.Range.IsNone).Bind(static mark => toSeq(mark.States)));
            HashMap<string, Interaction> links = toHashMap(leaf.Runs.Choose(static run => run.Address).Distinct().Choose(address => Linked(address).Map(run => (address, run))));
            View text = page.Text.Selectable(new Text(reader.Written(leaf.Content, leaf.Code ? Tokens(leaf.Language, leaf.Content)
                    : leaf.Runs.Map(run => new Span(run.Text) { Role = run.Role, Interaction = run.Address.Bind(links.Find) }).Strict(), marks)) {
                Key = PartKey(part),
                Role = leaf.Level.Map(static level => level > 1 ? TypeRole.Heading : TypeRole.Title) || (leaf.Code ? Some(TypeRole.Code) : leaf.Captions ? Some(TypeRole.Note) : None),
                Style = new(leaf.Code ? Some(StyleRole.Code) : leaf.Captions ? Some(StyleRole.Caption) : None),
                Behavior = Behavior.None with { Help = help.Map<View>(static note => new Text(note)) },
                Accessibility = new() { Role = leaf.Level.Map(static _ => AccessibilityRole.Heading), Level = leaf.Level, Help = help },
            }, part, selection).Stretched(PhysicalAxis.Horizontal);
            return states.IsEmpty ? text : new Layers(text) { Style = new(StyleRole.Line) { States = states } }.Stretched(PhysicalAxis.Horizontal);
        }

        Option<Interaction> Linked(string address)
            => (from fragment in address is ['#', _, ..] ? Some(Uri.UnescapeDataString(address[1..])) : None
                from part in page.PartOf(new Key.Named(fragment))
                from run in Navigated.Map(navigate => navigate(new Key.Named(fragment))) || selection.Map(bound => bound.Write(EditPhase.Commit, page.Text.Whole(part)))
                select (Interaction)new Interaction.Press(_ => run))
                || (from follow in Followed
                    from uri in Uri.TryCreate(address, UriKind.RelativeOrAbsolute, out Uri? destination) ? Some(destination) : None
                    select (Interaction)new Interaction.Press(_ => follow(uri)));
    }

    // --- [PAGE]

    private sealed class Page {
        internal sealed record Leaf(int Row, Seq<(string Text, Option<StyleRole> Role, Option<string> Address)> Runs, bool Code, bool Captions,
            Option<string> Language, Option<int> Level, Seq<string> Notes, Option<IHtmlImageElement> Picture) {
            internal string Content => string.Concat(Runs.Map(static run => run.Text));
        }

        private const string LanguagePrefix = "language-";

        private static readonly StyleRole s_struck = new();
        private static readonly StyleRole s_underlined = new();
        private static readonly StyleRole s_raised = new();
        private static readonly StyleRole s_lowered = new();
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

        private readonly FrozenDictionary<INode, int> _parts;
        private readonly FrozenDictionary<string, int> _named;
        private readonly FrozenDictionary<Key, int> _rows;

        internal static StyleSheet Faces { get; } = new(toHashMap(Seq((Role: s_struck, Style: new TextStyle { StrikeThrough = true }),
            (Role: s_underlined, Style: new TextStyle { Underline = UnderlineStyle.Solid }), (Role: s_raised, Style: new TextStyle { Variant = FontVariant.Superscript }),
            (Role: s_lowered, Style: new TextStyle { Variant = FontVariant.Subscript })).Map(static row => (row.Role, ViewStyle.Empty with { TextStyle = row.Style }))));

        internal Seq<Seq<INode>> Rows { get; }
        internal Seq<Key> Keys { get; }
        internal Seq<Leaf> Leaves { get; }
        internal SourceText Text { get; }
        [Description("Rows under each heading, up to the next one of its level")]
        internal HashMap<int, int> Folds { get; }

        internal Page(string source, Option<MarkdownPipeline> pipeline) {
            IHtmlDocument document = new HtmlParser().ParseDocument(pipeline.Map(steps => Converted(source, steps)).IfNone(source));
            Rows = Optional(document.Body).Map(static body => Rowed(body)).IfNone([]);
            Seq<(int Row, Seq<INode> Nodes)> written = Rows.Map(static (row, index) => toSeq(SuperEnumerable.TraverseDepthFirst(row,
                    static nodes => nodes is [IElement element] && IsBlock(element) ? Grouped(element) : []))
                .Filter(static nodes => nodes is not [IElement element] || !IsBlock(element)).Map(nodes => (Row: index, Nodes: nodes))).Flatten().Strict();
            Leaves = written.Map(static leaf => Read(leaf.Row, leaf.Nodes)).Strict();
            Text = SourceText.Of(Leaves.Map(static leaf => leaf.Content));
            _parts = written.Map(static (leaf, part) => leaf.Nodes.Map(node => (Node: node, Part: part))).Flatten()
                .ToFrozenDictionary(static row => row.Node, static row => row.Part);
            _named = toSeq(document.All).Choose(element => from name in Stated(element, AttributeNames.Id) || Stated(element, AttributeNames.Name)
                                                           from part in PartsOf(toSeq(element.GetDescendantsAndSelf().Concat(element.GetAncestors()))).Head
                                                           select (Name: name, Part: part))
                .DistinctBy(static row => row.Name, StringComparer.OrdinalIgnoreCase)
                .ToFrozenDictionary(static row => row.Name, static row => row.Part, StringComparer.OrdinalIgnoreCase);
            Keys = Rows.Map((row, index) => row is [IElement { Id: { Length: > 0 } id }] && PartOf(new Key.Named(id)).Exists(part => RowOf(part) == index)
                ? new Key.Named(id) : (Key)new Key.Position((uint)index)).Strict();
            _rows = Keys.Map(static (key, index) => (Key: key, Index: index)).ToFrozenDictionary(static row => row.Key, static row => row.Index);
            Seq<(int Row, int Level)> headings = Rows.Map(static (row, index) => (Row: index, Level: row is [IHtmlHeadingElement heading] ? LevelOf(heading) : 0))
                .Filter(static row => row.Level > 0).Strict();
            Folds = toHashMap(headings.Map((heading, index) => (heading.Row, End: headings.Skip(index + 1).Find(next => next.Level <= heading.Level)
                .Map(static next => next.Row).IfNone(Rows.Count))).Filter(static fold => fold.End - fold.Row > 1));
        }

        // --- [PLACES]

        internal int PartOf(INode node) => _parts[node];

        private Seq<int> PartsOf(Seq<INode> nodes) => nodes.Choose(node => _parts.TryGetValue(node, out int part) ? Some(part) : None);

        internal Option<int> PartOf(Key key) => key switch {
            Key.Named { Name: var name } => _named.TryGetValue(name, out int part) ? Some(part) : None,
            Key.Ordinal { Index: var index } when index < Leaves.Count => Some((int)index),
            Key.Ordinal { } or Key.Position { } or Key.Slot { } or Key.Path { } => None,
        };

        internal Option<int> PartIn(int row) => Leaves.Map(static (leaf, part) => (leaf.Row, Part: part)).Find(leaf => leaf.Row == row).Map(static leaf => leaf.Part);

        internal int RowOf(int part) => Leaves[part].Row;

        internal int RowOf(Key key) => _rows[key];

        internal float Estimated(int row, Func<string, float> prose, Func<string, float> code, float line)
            => Rows[row] is [IHtmlTableElement table] ? table.Rows.Length * line
                : float.Max(prose(""), Rows[row].Bind(node => PartsOf(toSeq(node.GetDescendantsAndSelf()))).Distinct().Sum(part => (Leaves[part].Code ? code : prose)(Text[part])));

        // --- [BLOCKS]

        [Description("Drawn as a box: a container that Markdown names, which arrives with the role of a note")]
        internal static bool IsNote(IElement element) => string.Equals(element.GetAttribute(AttributeNames.Role), "note", StringComparison.Ordinal);

        internal static bool IsAlert(IElement element) => element.ClassList.Contains("markdown-alert");

        internal static bool IsCheckBox(IHtmlInputElement box) => string.Equals(box.Type, "checkbox", StringComparison.OrdinalIgnoreCase);

        internal static Option<string> Stated(IElement element, string attribute) => Optional(element.GetAttribute(attribute)?.Trim()).Filter(static text => text.Length > 0);

        internal static bool IsBlock(INode node) => node is IElement element && !s_unread.Contains(element.LocalName) && (s_blocks.Contains(element.LocalName) || element.Children.Any(IsBlock));

        [Description("Children of an element as they stand below each other: every block, and the text between two blocks as one")]
        internal static Seq<Seq<INode>> Grouped(INode parent)
            => toSeq(parent.ChildNodes.Where(static node => node is IText || (node is IElement element && !s_unread.Contains(element.LocalName)))
                .Segment(static (node, before, _) => IsBlock(node) || IsBlock(before)).Select(static nodes => toSeq(nodes).Strict()))
                .Filter(static nodes => nodes.Exists(static node => node is IElement || !string.IsNullOrWhiteSpace(node.TextContent))).Strict();

        [Description("The value a style attribute gives a property")]
        internal static Option<string> Styled(IElement element, string property)
            => Optional(element.GetAttribute(AttributeNames.Style)).ToSeq().Bind(static style => toSeq(style.Split(';'))).Choose(rule => rule.Split(':') is [var name, var value]
                && string.Equals(name.Trim(), property, StringComparison.OrdinalIgnoreCase) ? Some(value.Trim()) : None).Head;

        private static string Converted(string markdown, MarkdownPipeline pipeline) {
            MarkdownDocument parsed = Markdown.Parse(markdown, pipeline);
            toSeq(parsed.Descendants<CustomContainer>()).Iter(static box => box.GetAttributes().AddPropertyIfNotExist(AttributeNames.Role, "note"));
            return parsed.ToHtml(pipeline);
        }

        [Description("Blocks a page scrolls by. A container without a look of its own gives way to what it holds")]
        private static Seq<Seq<INode>> Rowed(INode parent)
            => Grouped(parent).Bind(static nodes => nodes is [IElement element] && s_wrappers.Contains(element.LocalName) && !IsNote(element) && !IsMath(element)
                && !IsAlert(element) ? Rowed(element) : [nodes]).Strict();

        private static int LevelOf(IHtmlHeadingElement heading) => heading.LocalName[^1] - '0';

        private static bool IsMath(IElement element) => element.ClassList.Contains("math");

        // --- [INLINES]

        private static Leaf Read(int row, Seq<INode> nodes) {
            Seq<IElement> above = toSeq(nodes[0].GetAncestors().OfType<IElement>()).Strict();
            Seq<IElement> within = nodes.Bind(static node => toSeq(node.GetDescendantsAndSelf().OfType<IElement>())).Strict();
            bool math = above.Exists(IsMath);
            bool code = math || above.Exists(static element => element is IHtmlPreElement);
            string raw = string.Concat(nodes.Map(static node => node.TextContent));
            Option<StyleRole> role = above.Choose(RoleOf).Fold(Option<StyleRole>.None, static (inner, outer) => inner.Map(held => held.Over(outer)).IfNone(outer));
            Seq<IHtmlImageElement> images = within.Choose(static element => element is IHtmlImageElement image ? Some(image) : None).Strict();
            return new(row, code ? [(math ? Unquoted(raw) : raw.TrimEnd('\r', '\n'), None, None)] : Collapsed(nodes.Bind(node => Runs(node, role, above.Choose(AddressOf).Head))),
                Code: code,
                Captions: above.Exists(static element => element is IHtmlTableCaptionElement || element.LocalName.Is(TagNames.Figcaption)),
                Language: (within + above).Bind(static element => toSeq(element.ClassList)).Find(static name => name.StartsWith(LanguagePrefix, StringComparison.Ordinal))
                    .Map(static name => name[LanguagePrefix.Length..]),
                Level: above.Choose(static element => element is IHtmlHeadingElement heading ? Some(LevelOf(heading)) : None).Head,
                Notes: within.Choose(static element => Stated(element, AttributeNames.Title).Map(title => element.LocalName.Is(TagNames.Abbr) ? $"{element.TextContent}: {title}" : title))
                    .Distinct().Strict(),
                Picture: images is [var only] && string.IsNullOrWhiteSpace(raw) ? Some(only) : None);
        }

        private static Seq<(string Text, Option<StyleRole> Role, Option<string> Address)> Runs(INode node, Option<StyleRole> role, Option<string> address)
            => node switch {
                IText text => [(text.Data.Collapse(), role, address)],
                IElement element when s_unread.Contains(element.LocalName) => [],
                IElement element when IsMath(element) => [(Unquoted(element.TextContent), role.Map(StyleRole.Code.Over).IfNone(StyleRole.Code), address)],
                IHtmlBreakRowElement => [("\n", role, address)],
                IHtmlImageElement image => [($"{image.AlternativeText ?? image.Title}", role, address)],
                IHtmlInputElement box => [(IsCheckBox(box) ? box.IsDefaultChecked ? "\u2611 " : "\u2610 " : "", role, address)],
                IElement element when element is IHtmlInlineFrameElement or IHtmlMediaElement => Stated(element, AttributeNames.Src).Map(source =>
                    (Text: Stated(element, AttributeNames.Title).IfNone(source), Role: Some(StyleRole.Link), Address: Some(source))).ToSeq(),
                IElement element => toSeq(element.ChildNodes).Bind(child =>
                    Runs(child, RoleOf(element).Map(inner => role.Map(inner.Over).IfNone(inner)) || role, AddressOf(element) || address)),
                _ => [],
            };

        private static Option<string> AddressOf(IElement element) => element is IHtmlAnchorElement ? Stated(element, AttributeNames.Href) : None;

        private static Option<StyleRole> RoleOf(IElement element) => AddressOf(element).Map(static _ => StyleRole.Link) || s_roles.Find(element.LocalName);

        [Description("Math without the marks Markdig sets around it for a script to find")]
        private static string Unquoted(string math) => math.Trim() is ['\\', '(' or '[', .. var held, '\\', ')' or ']'] ? held.Trim() : math.Trim();

        [Description("Spaces that meet across elements count once, and none opens or ends the text")]
        private static Seq<(string Text, Option<StyleRole> Role, Option<string> Address)> Collapsed(Seq<(string Text, Option<StyleRole> Role, Option<string> Address)> runs) {
            Seq<(string Text, Option<StyleRole> Role, Option<string> Address)> joined = runs.Fold(runs.Take(0), static (held, run) =>
                (held.Last.ForAll(static last => char.IsWhiteSpace(last.Text[^1])) ? run.Text.TrimStart(' ') : run.Text) switch {
                    "" => held,
                    var text => held.Add((text, run.Role, run.Address)),
                });
            return joined.Last.Map(last => last.Text.TrimEnd() is { Length: > 0 } text ? joined.Init.Add((text, last.Role, last.Address)) : joined.Init).IfNone(joined).Strict();
        }
    }
}
