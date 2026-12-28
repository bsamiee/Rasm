using System.ComponentModel;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Page<TState>(string Name, params Seq<Group<TState>> Groups) where TState : notnull {
    private readonly Option<Seq<Group<TState>>> _groups = Groups.IsEmpty ? None : Some(Groups);
    private readonly Option<Option<Icon>> _icon;
    public Seq<Group<TState>> Groups { get => _groups.IfNone(Group.Derived<TState>); init => _groups = Some(value); }

    public Key Key { get => field ?? new Key.Named(Name); init; }
    public Option<Icon> Icon { get => _icon.IfNone(() => Appearances.Embedded(typeof(TState).Assembly, Name)); init => _icon = Some(value); }
    public Option<string> Help { get; init; }
    public Option<Shortcut> Keys { get; init; }
    public Option<Key> Focus { get; init; }
    public Option<Func<Snapshot<TState>, SessionView, SolvedTheme, Seq<Group<TState>>>> Composed { get; init; }

    internal Group<TState> Entry(Seq<Row<TState>> rows, Func<TState, bool> shown)
        => new(rows) { Key = Key, Name = Name, Help = Help, Shown = shown, Appearance = new DrawnAppearance { Icon = Some(Icon), Keys = Keys } };

    private protected TPage Lifted<TOuter, TPage>(TPage page, StateScope<TOuter, TState> scope) where TOuter : notnull where TPage : Page<TOuter>
        => page with {
            Name = scope.Worded(Name),
            Groups = Groups.Map(group => group.Under(scope)),
            Key = scope.Qualify(Key),
            Icon = Icon,
            Help = Help.Map(scope.Worded),
            Keys = Keys,
            Focus = Focus.Map(scope.Qualify),
            Composed = Composed.Map<Func<Snapshot<TOuter>, SessionView, SolvedTheme, Seq<Group<TOuter>>>>(compose => (snapshot, session, theme) =>
                compose(scope.In(snapshot), session, theme).Map(group => group.Under(scope))),
        };
}

public sealed record Tool<TState>(string Name, params Seq<Group<TState>> Groups) : Page<TState>(Name, Groups) where TState : notnull {
    public Seq<Command<TState>> Actions { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;
    [Description("Heading for the state being edited, in place of the name of the tool")]
    public Option<Func<TState, Heading>> Heading { get; init; }
    public ToolSearch<TState> Search { get; init; } = new();
    [Description("Content in place of the form of the groups, which it receives with the search applied. It scrolls by itself")]
    public Option<Func<Form<TState>, View>> Drawn { get; init; }
    [Description("Room a panel over the view takes while the tool is open, in place of the width all tools share")]
    public Option<Sizing> Width { get; init; }

    public Key SearchField => new Key.Named(nameof(Search)).Under(Key);

    public Tool<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope) where TOuter : notnull
        => Lifted(new Tool<TOuter>(Name) {
            Actions = Actions.Map(action => action.Under(scope)),
            Shown = outer => scope.Read(outer).Exists(Shown),
            Heading = Heading.Map<Func<TOuter, Heading>>(heading => outer => scope.Read(outer).Map(heading).IfNone(() => new Heading(Name))),
            Search = Search.Under(scope),
            Width = Width,
            Drawn = Drawn.Map<Func<Form<TOuter>, View>>(draw => form => draw(form is Form<TState> own ? own : new Form<TState>(scope.In(form.State), Groups) {
                Filter = form.Filter, Results = form.Results,
            })),
        }, scope);
}

[Description("Search field over the rows of a tool")]
public sealed record ToolSearch<TState> where TState : notnull {
    [Description("Words in the empty field")]
    public Option<string> Prompt { get; init; }
    [Description("Puts the cursor in the field")]
    public Option<Shortcut> Keys { get; init; }
    [Description("Whether the field is offered, given the words typed since it was opened")]
    public Func<TState, Option<string>, bool> Shown { get; init; } = static (_, _) => true;
    [Description("Runs on Enter with the field and its words, in place of the first result")]
    public Option<Func<TState, Bound<string>, string, IO<Unit>>> Submitted { get; init; }
    public Option<Func<TState, IO<Unit>>> Closed { get; init; }

    internal ToolSearch<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope) where TOuter : notnull
        => new() {
            Prompt = Prompt.Map(scope.Worded),
            Keys = Keys,
            Shown = (outer, words) => scope.Read(outer).Exists(state => Shown(state, words)),
            Submitted = Submitted.Map<Func<TOuter, Bound<string>, string, IO<Unit>>>(submit => (outer, field, words) => scope.Read(outer).Map(state => submit(state, field, words)).IfNone(unitIO)),
            Closed = Closed.Map<Func<TOuter, IO<Unit>>>(close => outer => scope.Read(outer).Map(close).IfNone(unitIO)),
        };
}

internal sealed record ToolPanel<TState>(Interface<TState> Declared, Snapshot<TState> State, Bound<Key> Open) : View.Component where TState : notnull {
    public PanelArrangement Layout { get => field ?? Declared.Docked; init; }
    public Option<Bound<string>> Query { get; init; }

    public override View Build(BuildContext context) {
        Seq<Tool<TState>> tools = Declared.Shown(State).Strict();
        return Interface<TState>.Current(tools, Open.Value).Map<View>(tool => new Drawing(this, tool, tools, context).Panel()).IfNone(() => new Layers { Style = Declared.Style(State) });
    }

    private sealed record Drawing(ToolPanel<TState> Owner, Tool<TState> Tool, Seq<Tool<TState>> Tools, BuildContext Context) {
        private static readonly ToolbarStyle s_lone = new() { Labels = LabelPresentation.Labeled, Align = UnitPoint.Center };

        private PanelArrangement Layout => Owner.Layout;
        private Snapshot<TState> State => Owner.State;
        private Option<TState> Target => State.Targets.Head;
        private CultureInfo Culture => Context.Format.Culture;
        private Search Filter { get; } = Search.Everything.With(Owner.Query);

        internal View Panel() {
            Seq<(bool Divides, View View)> lines = Layout.Lines.Choose(parts => Line(parts).Map(view => (Divides: parts.ForAll(PanelPart.Divider.Equals), view))).Strict();
            View page = new Flex(PhysicalAxis.Vertical, lines.Zip(lines.Tail.Map(static next => !next.Divides).Add(value: false), static (line, continues) => (line.View, Kept: !line.Divides || continues))
                .Filter(static line => line.Kept).Map(static line => line.View)) { Gap = Layout.Gap }.Grown();
            bool narrow = Context.Width > 0f && Context.Width < Context.Theme.Control * 10f;
            Option<View> sided = from stated in Layout.SwitcherSide
                                 let side = narrow && stated.Axis == PhysicalAxis.Horizontal ? Side.Top : stated
                                 from tools in Switched(side.Axis.Cross)
                                 select Beside(side, tools);
            return sided.IfNone(page) with {
                Style = Owner.Declared.Style(State),
                Accessibility = new() { Role = AccessibilityRole.Group, Label = Some(Tool.Name).Filter(static name => name.Length > 0), Help = Tool.Help },
            };

            View Beside(Side side, View tools) {
                Seq<View> parts = side == Side.Leading || side == Side.Top ? [tools, page] : [page, tools];
                return new Flex(side.Axis, parts).Grown();
            }
        }

        // --- [LINES]

        private Option<View> Line(Seq<PanelPart> parts) {
            bool content = parts.Exists(PanelPart.Content.Equals);
            Seq<PanelPart> before = parts.TakeWhile(static part => part != PanelPart.Search).Strict();
            Seq<View> leading = Drawn(before);
            Seq<View> views = before.Count == parts.Count ? leading
                : Field(collapses: !leading.IsEmpty).Map(field => Seq(leading.IsEmpty ? field : Covering(field))).IfNone(leading) + Drawn(parts.Skip(before.Count + 1));
            return views.IsEmpty ? None : Some(content ? Row(views).Grown()
                : parts.Exists(PanelPart.Heading.Equals) ? Row(views) with { Style = StyleRole.Header }
                : Row(views));

            Seq<View> Drawn(Seq<PanelPart> stated) => stated.Choose(part => Stated(part, alone: parts.Count is 1)).Strict();

            View Row(Seq<View> held)
                => held is [var only] ? only.Stretched(PhysicalAxis.Horizontal)
                    : new Flex(PhysicalAxis.Horizontal, held) { Align = content ? UnitPoint.Start : UnitPoint.Center }.Stretched(PhysicalAxis.Horizontal);

            View Covering(View field)
                => new Layers(Row(leading.Add(Empty with { BoxSizing = new BoxSizing(new Sizing.Fixed(new StyleLength { Controls = 1f }), Sizing.Content) })), field) {
                    Align = UnitPoint.Trailing,
                }.Stretched(PhysicalAxis.Horizontal);
        }

        private Option<View> Stated(PanelPart part, bool alone)
            => part.Switch<(Drawing Drawing, bool Alone), Option<View>>(
                (Drawing: this, Alone: alone),
                switcher: static held => held.Drawing.Layout.SwitcherSide.IsSome ? None
                    : held.Drawing.Switched(PhysicalAxis.Horizontal).Map(static tools => tools.Stretched(PhysicalAxis.Horizontal)),
                search: static _ => None,
                heading: static held => Some(held.Drawing.Tool.Heading.Bind(heading => held.Drawing.Target.Map(heading))
                    .IfNone(() => new Heading(held.Drawing.Tool.Name) { Help = held.Drawing.Tool.Help }).Stretched(PhysicalAxis.Horizontal)),
                actions: static held => held.Drawing.Bar(held.Drawing.Tool.Actions.Map(static Row<TState> (action) => action), held.Alone),
                commands: static held => held.Drawing.Bar(held.Drawing.Owner.Declared.Commands, held.Alone),
                dock: static held => held.Drawing.Docking,
                content: static held => Some(held.Drawing.Content.Grown()),
                divider: static _ => Some(Divider(PhysicalAxis.Vertical)));

        // --- [PARTS]

        private Option<View> Switched(PhysicalAxis axis)
            => Tools.Count < 2 ? None : Some<View>(Layout.Switcher is Arrangement.List
                ? new Menu<TState>(Tools.Map<Row<TState>>(tool => (Row.Run<TState>(tool.Name, _ => Owner.Open.Settable
                    ? Owner.Open.Write(EditPhase.Commit, tool.Key) : Fault.Of(EditingReason.ReadOnly, Owner.Open.Key)) with { Key = tool.Key, Help = tool.Help }).Styled(icon: tool.Icon)), State)
                : new Tabs(Tools.Map(static tool => new Destination(tool.Key, new Item<Key>(tool.Name) { Note = tool.Help }.Styled(icon: tool.Icon))), Owner.Open with { Value = Tool.Key }) {
                    Axis = axis,
                    Labels = Layout.Switcher is Arrangement.Icons ? LabelPresentation.IconOnly : LabelPresentation.Adaptive,
                    Style = StyleRole.Switcher,
                });

        private Option<View> Field(bool collapses)
            => Owner.Query.Filter(query => Target.ForAll(state => Tool.Search.Shown(state, query.Value))).Map<View>(query => new TextField(query) {
                Key = Tool.SearchField,
                Kind = ControlKind.Search,
                Placeholder = Tool.Search.Prompt,
                Collapses = collapses,
                Closed = from state in Target from close in Tool.Search.Closed select close(state),
                Submitted = (from state in Target from submit in Tool.Search.Submitted select (Func<string, IO<Unit>>)(words => submit(state, query, words)))
                    || Owner.Declared.SearchArrangement.Filter(static results => results is Arrangement.Gallery).Map<Func<string, IO<Unit>>>(results => First(results)),
                Accessibility = new() { Shortcut = Tool.Search.Keys },
            });

        private Func<string, IO<Unit>> First(Arrangement results)
            => text => Search.Of(text) switch {
                { Terms.IsEmpty: true } => unitIO,
                var find => (Form with { Filter = find, Results = Some(results) }).First(Context).IfNone(unitIO),
            };

        private Option<View> Bar(Seq<Row<TState>> rows, bool alone)
            => Toolbar<TState>.Shown(rows, State).IsEmpty ? None : Some(new Toolbar<TState>(rows, State) { Axis = PhysicalAxis.Horizontal }
                .Styled((alone ? s_lone : ToolbarStyle.Empty).Combine(Context.Style<ToolbarStyle>())));

        private Option<View> Docking
            => Context.Layout.Map<View>(layout => {
                Bound<PanelState> panel = layout.Setting<PanelState>(new Key.Named(nameof(PanelPart.Dock)).Under(Tool.Key), nameof(SessionLayout.Panel),
                    static held => Some(held.Panel), static (held, state) => held with { Panel = state });
                bool docked = panel.Value == Some(PanelState.Docked);
                return Buttons.Pressable([new Layers { Style = new(StyleRole.Pin) { States = docked ? [StyleState.Chosen] : [] } }],
                    panel.Settable ? Some<Interaction>(new Interaction.Press(_ => panel.Write(EditPhase.Commit, docked ? Owner.Declared.Afloat : PanelState.Docked))) : None,
                    new AccessibilityProperties { Label = Readout.Words.Write(Culture, docked ? "Panel.Float" : "Panel.Dock") }) with { Key = panel.Key };
            });

        private Form<TState> Form
            => new(State, Tool.Groups) {
                Filter = Filter,
                Results = Owner.Declared.SearchArrangement.Filter(_ => !Filter.Terms.IsEmpty),
            };

        private View Content {
            get {
                Form<TState> form = Form;
                return Tool.Drawn.Map(draw => draw(form)).IfNone(() => {
                    Seq<Group<TState>> groups = Tool.Groups.Filter(form.Shown).Strict();
                    return new PanelPage(Filter.Terms.IsEmpty && PanelPage.Columns(Context, Layout.Column, groups.Count) > 1
                        ? groups.Map<View>(group => form with { Groups = [group], SharedColumns = Tool.Key }) : [form]) { ColumnWidth = Layout.Column };
                }) with { Key = Tool.Key };
            }
        }
    }
}

[Description("Stacks sections, or spreads them over as many columns as fit, balanced by height")]
internal sealed record PanelPage(Seq<View> Sections) : View.Component {
    [Description("Width of a column. Its least width decides how many stand side by side")]
    internal Option<Sizing> ColumnWidth { get; init; }

    public override View Build(BuildContext context)
        => (Columns(context, ColumnWidth, Sections.Count) switch {
            1 => (View)new Scroll(PhysicalAxis.Vertical, Stacked(Sections)),
            var columns => new Flex(PhysicalAxis.Horizontal, Balanced(context, Sections, columns).Map(View (column) => new Scroll(PhysicalAxis.Vertical, Stacked(column)) {
                BoxSizing = new BoxSizing(ColumnWidth.IfNone(Sizing.Fill), Sizing.Fill),
            })) { Gap = Gap.Group },
        }).Grown();

    private static View Stacked(Seq<View> views)
        => views is [var only] ? only : new Flex(PhysicalAxis.Vertical, views) { Align = UnitPoint.Start, Gap = Gap.Group }.Stretched(PhysicalAxis.Horizontal);

    // --- [COLUMNS]

    internal static int Columns(BuildContext context, Option<Sizing> width, int sections)
        => width.Map(stated => stated.Based(0f, context.Width, context.Theme)).Filter(static least => least > 0f).Map(least => {
            float gap = context.Theme.Points(Gap.Group);
            return int.Clamp(int.CreateSaturating((context.Width + gap) / (least + gap)), 1, int.Max(1, sections));
        }).IfNone(1);

    private static Seq<Seq<View>> Balanced(BuildContext context, Seq<View> sections, int columns) {
        float gap = context.Theme.Points(Gap.Group);
        SKSize room = new((context.Width - gap * (columns - 1)) / columns, float.PositiveInfinity);
        Seq<float> ends = sections.Map(section => context.Measure(section, room).Height + gap).Scan(0f, static (sum, height) => sum + height).Strict();
        Seq<(View View, float Start, float End)> placed = sections.Zip(ends.Zip(ends.Tail), static (view, span) => (view, span.First, span.Second)).Strict();
        return toSeq((from start in ends from end in ends where end > start select end - start).AsEnumerable().Order())
            .Map(Filled).Find(filled => filled.Count <= columns).IfNone([sections]);

        Seq<Seq<View>> Filled(float most)
            => placed.Fold((Columns: Seq<Seq<View>>(), Start: 0f), (held, section) => held.Columns.IsEmpty || section.End - held.Start > most
                ? (held.Columns.Add([section.View]), section.Start)
                : (held.Columns.Init.Add(held.Columns[^1].Add(section.View)), held.Start)).Columns;
    }
}
