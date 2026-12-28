using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ToolPanel<TState>(Interface<TState> Declared, Snapshot<TState> State, Bound<Key> Open) : View.Component where TState : notnull {
    internal Option<SessionView> Session { get; init; }
    public Option<Bound<string>> Query { get; init; }
    public Option<Bound<SessionLayout>> Layout { get; init; }
    public Seq<View> Footer { get; init; }
    public Seq<Row<TState>> FooterActions { get; init; }
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    public override View Drawn(Context context) {
        Option<SessionLayout> layout = Layout.Bind(static bound => bound.Value);
        return layout.Exists(static held => held.Panel == PanelState.Closed)
            ? new Layers()
            : DrawTools(Declared.Shown(State).Strict());

        View DrawTools(Seq<Tool<TState>> tools)
            => (Open.Value.Bind(key => tools.Find(tool => tool.Key == key)) || tools.Head).Match(
                Some: tool => Paneled(tool, tools, layout.IfNone(() => new SessionLayout(tool.Key)), context),
                None: static () => new Layers { Style = StyleRole.Panel });
    }

    private View Paneled(Tool<TState> tool, Seq<Tool<TState>> tools, SessionLayout layout, Context context) {
        Side declaredSide = Declared.SwitcherSide;
        Side side = declaredSide.Axis == PhysicalAxis.Horizontal && context.Width > 0f && context.Width < context.Theme.Control * 10f
            ? Side.Top
            : declaredSide;
        PhysicalAxis axis = side.Axis;
        Option<View> tabs = tools.Count > 1 ? Some(Switcher(tools, tool.Key, axis.Cross)) : None;
        Option<string> text = Query.Bind(static query => query.Value);
        Search filter = text.Map(Search.Of).IfNone(Search.Everything);
        Form<TState> form = new(State, tool.Groups) {
            Layout = layout,
            Relaid = change => Layout.Map(bound => bound.Edited(new Edit<SessionLayout>(EditPhase.Commit, held => change(held)))).IfNone(unitIO),
            Filter = filter,
            Results = Declared.SearchArrangement.Filter(_ => !filter.Terms.IsEmpty),
            Pictures = Pictures,
        };
        Option<TextField> field = Query.Map(query => new TextField(query) {
            Key = new Key.Named(nameof(Search)).Under(tool.Key),
            Kind = ControlKind.Search,
            Clears = true,
            PreserveOnBlur = true,
            Spoken = Accessible.Derived with { Shortcut = Declared.Search },
            Submitted = Declared.SearchArrangement.Filter(static arrangement => arrangement is Arrangement.Gallery).Map<Func<string, IO<Unit>>>(gallery => submitted =>
                Search.Of(submitted) switch {
                    { Terms.IsEmpty: true } => unitIO,
                    var find => new Result(form with { Filter = find, Results = gallery }, context.Format.Culture).First().IfNone(unitIO),
                }),
        });
        Seq<View> footerItems = FooterActions.IsEmpty ? Footer : Footer.Add(new Toolbar<TState>(FooterActions, State) { Axis = PhysicalAxis.Horizontal, Labels = LabelPresentation.Synchronized });
        Option<View> custom = from arrange in Declared.Panel
                              from session in Session
                              select arrange(session, tool, tabs, field, form);
        return custom.Match(
            Some: arranged => PanelPage.FooterBar(footerItems, StyleRole.Toolbar) switch {
                [] => arranged,
                var bar => new Flex(PhysicalAxis.Vertical, arranged.Grown().Cons(bar)).Grown(),
            },
            None: Standard);

        View Standard() {
            bool top = side == Side.Top;
            Option<View> rail = top
                ? field.Map(entry => tabs.Map(pages => SearchAlongside(pages, entry)).IfNone(entry)) || tabs
                : tabs;
            View title = new Heading(tool.Name) {
                Help = tool.Help,
                Actions = tool.Actions.IsEmpty ? [] : [Toolbar<TState>.Horizontal(tool.Actions, State)],
                Style = StyleRole.Header,
            };
            View body = new PanelPage(Some(title), [form]) {
                Key = tool.Key,
                StickyHeading = true,
                HeaderExtras = field.Filter(_ => !top).Map<View>(static search => search).ToSeq(),
                Footer = footerItems,
            }.Grown();
            return new Flex(axis, side.Map(near: true, far: false, top: true, bottom: false) ? rail.ToSeq().Add(body) : body.Cons(rail.ToSeq())) {
                Style = StyleRole.Panel,
                Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = tool.Name, Help = tool.Help },
            }.Grown();
        }

        View SearchAlongside(View pages, View search) {
            Sizing compact = new Sizing.Fixed(new StyleLength(context.Theme.Control));
            return new Layers(
                new Flex(PhysicalAxis.Horizontal, pages.Stretched(PhysicalAxis.Horizontal), Empty with { BoxSizing = new BoxSizing(compact, Sizing.Content) }),
                new Adaptive(held => search with {
                    BoxSizing = search.BoxSizing with {
                        Width = text.Exists(static value => value.Length > 0) || held.Phase.Has(StyleState.FocusWithin)
                            ? StyleLength.Validated(held.Width).ToOption().Filter(static width => width.Points > 0f)
                                .Map(static Sizing (width) => new Sizing.Fixed(width)).IfNone(Sizing.Fill)
                            : compact,
                    },
                }) { Style = StyleRole.Flex }) { Align = UnitPoint.Trailing }.Stretched(PhysicalAxis.Horizontal);
        }
    }

    private sealed record Result(Form<TState> Form, CultureInfo Culture) : FieldReader<TState, Option<IO<Unit>>> {
        internal Option<IO<Unit>> First()
            => First(Form.PinnedFields(Form.Groups.Filter(Form.Shown)).Map(static Row<TState> (field) => field))
                || First(Form.Groups.Map(static Row<TState> (group) => group));

        private Option<IO<Unit>> First(Seq<Row<TState>> rows)
            => rows.Filter(Form.Shown).Choose(row => {
                Search find = Form.Narrowed(row, Culture);
                Result reader = this with { Form = Form with { Filter = find } };
                return row switch {
                    Group<TState> group => reader.First(group.Rows),
                    Field<TState> field => field.Read(reader) || field.Folded.Filter(Form.Shown).Bind(more => reader.First(more.Rows)),
                    Command<TState> command => command.Read(new OfferedResult(Form.State, find, Culture)),
                    Display<TState> => Option<IO<Unit>>.None,
                };
            }).Head;

        public override Option<IO<Unit>> Read<T>(Field<TState, T> field) => None;

        public override Option<IO<Unit>> Read<T>(Items<TState, T> items)
            => from activate in items.Activated
               from target in Form.State.Targets.Head
               from values in items.Member.In(Form.State).Value
               from match in values.Find(item => items.Holds(target, item) && Form.Filter.Matches(items.Face(target, item).In(Culture), Culture))
               select activate(target, match);
    }

    private sealed record OfferedResult(Snapshot<TState> State, Search Filter, CultureInfo Culture) : CommandReader<TState, Option<IO<Unit>>> {
        public override Option<IO<Unit>> Read(Update<TState> change) => None;

        public override Option<IO<Unit>> Read(Operation<TState> effect) => None;

        public override Option<IO<Unit>> Read<T>(Offer<TState, T> offer)
            => Form<TState>.Choices(offer, State, Filter, Culture).ToOption().Bind(static choices => choices.Head.Map(static choice => choice.Action.Run));
    }

    private View Switcher(Seq<Tool<TState>> tools, Key active, PhysicalAxis axis) {
        HashMap<Key, Item<Key>> faces = toHashMap(tools.Map(static tool => (tool.Key, new Item<Key>(tool.Name) { Note = tool.Help }.Styled(icon: tool.Icon))));
        return Declared.Switcher is Arrangement.List
            ? new Menu<TState>(tools.Map<Row<TState>>(tool => new Operation<TState>(_ => Open.Settable ? Open.Write(EditPhase.Commit, tool.Key) : Fault.Of(EditingReason.ReadOnly, Open.Key)) {
                Key = tool.Key, Name = tool.Name, Help = tool.Help, Appearance = new RowAppearance { Icon = Some(tool.Icon) },
            }), State)
            : new Tabs(tools.Map(static tool => tool.Key), key => faces[key], Open with { Value = active }) { Axis = axis, Style = StyleRole.Switcher };
    }
}
