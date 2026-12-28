using System.Globalization;
using System.Numerics;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PanelPage(Option<View> Heading, Seq<View> Sections) : View.Component {
    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Vertical;
    public bool StickyHeading { get; init; }
    public Option<Sizing> HeadingWidth { get; init; }
    public Option<Sizing> ColumnWidth { get; init; }
    public Seq<View> HeaderExtras { get; init; }
    public Seq<View> Footer { get; init; }
    public Option<View> Hint { get; init; }
    public Option<StyleRole> FooterRole { get; init; } = StyleRole.Toolbar;
    public Gap Gap { get; init; } = Gap.Group;

    public override View Drawn(Context context) {
        bool horizontal = Axis == PhysicalAxis.Horizontal;
        Sizing width = ColumnWidth.IfNone(static () => new Sizing.Fixed(new Metric.Controls(12f)));
        Seq<View> heading = Heading.Map(head => (horizontal ? HeadingWidth : None)
            .Fold(head, static (view, sized) => view with { BoxSizing = view.BoxSizing with { Width = sized } })).ToSeq();
        Seq<View> sections = horizontal ? Sections.Map(section => section.BoxSizing.Width is Sizing.Fixed
            ? section : new Scroll(Axis.Cross, section.Stretched(Axis)) { BoxSizing = new BoxSizing(width, Sizing.Fill) }) : Sections;
        Seq<View> scrolling = StickyHeading ? sections : heading + sections;
        View content = scrolling is [var only] ? only : new Flex(Axis, scrolling) { Align = UnitPoint.Start, Gap = Gap }.Stretched(Axis.Cross);
        return new Flex(PhysicalAxis.Vertical, [
            .. StickyHeading ? heading : [],
            .. HeaderExtras,
            new Scroll(Axis, content).Grown(),
            .. FooterBar(Footer, FooterRole),
            .. Hint.ToSeq(),
        ]).Grown();
    }

    internal static Seq<View> FooterBar(Seq<View> items, Option<StyleRole> role)
        => items.IsEmpty ? [] : [Divider(PhysicalAxis.Vertical), new Flex(PhysicalAxis.Horizontal, items) {
            Key = new Key.Named(nameof(Footer)),
            Align = UnitPoint.Center,
            Style = role.Map(static held => new Look(held)).IfNone(Look.None),
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar },
        }.Stretched(PhysicalAxis.Horizontal)];
}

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
                None: static () => new Layers { Style = new(StyleRole.Panel) });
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
            Form = ControlForm.Search,
            Clears = true,
            PreserveOnBlur = true,
            Spoken = Accessible.Derived with { Shortcut = Declared.Search },
            Submitted = Declared.SearchArrangement.Filter(static arrangement => arrangement is Arrangement.Gallery).Map<Func<string, IO<Unit>>>(gallery => submitted =>
                Search.Of(submitted) switch {
                    { Terms.IsEmpty: true } => unitIO,
                    var find => new Result(form with { Filter = find, Results = gallery }, context.Format.Culture).First().IfNone(unitIO),
                }),
        });
        Seq<View> footerItems = FooterActions.IsEmpty ? Footer : Footer.Add(new Strip<TState>(FooterActions, State) { Axis = PhysicalAxis.Horizontal, Labels = LabelPresentation.Synchronized });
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
                Actions = tool.Actions.IsEmpty ? [] : [Strip<TState>.Horizontal(tool.Actions, State)],
                Style = new(StyleRole.Header),
            };
            View body = new PanelPage(Some(title), [form]) {
                Key = tool.Key,
                StickyHeading = true,
                HeaderExtras = field.Filter(_ => !top).Map<View>(static search => search).ToSeq(),
                Footer = footerItems,
            }.Grown();
            return new Flex(axis, side.Map(near: true, far: false, top: true, bottom: false) ? rail.ToSeq().Add(body) : body.Cons(rail.ToSeq())) {
                Style = new(StyleRole.Panel),
                Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = tool.Name, Help = tool.Help },
            }.Grown();
        }

        View SearchAlongside(View pages, View search) {
            Sizing compact = new Sizing.Fixed(new Metric.Points(context.Theme.Control));
            return new Layers(
                new Flex(PhysicalAxis.Horizontal, pages.Stretched(PhysicalAxis.Horizontal), Empty with { BoxSizing = new BoxSizing(compact, Sizing.Content) }),
                new Adaptive(held => search with {
                    BoxSizing = search.BoxSizing with {
                        Width = text.Exists(static value => value.Length > 0) || held.Phase.Has(StyleState.FocusWithin)
                            ? Metric.Points.Validated(held.Width).ToOption().Filter(static width => width.Value > 0f)
                                .Map(static Sizing (width) => new Sizing.Fixed(width)).IfNone(Sizing.Fill)
                            : compact,
                    },
                }) { Style = new(StyleRole.Flex) }) { Align = UnitPoint.Trailing }.Stretched(PhysicalAxis.Horizontal);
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
        HashMap<Key, Item<Key>> faces = toHashMap(tools.Map(static tool => (tool.Key, new Item<Key>(tool.Name) { Icon = tool.Icon, Note = tool.Help })));
        return Declared.Switcher is Arrangement.List
            ? new Menu<TState>(tools.Map<Row<TState>>(tool => new Operation<TState>(_ => Open.Settable ? Open.Write(EditPhase.Commit, tool.Key) : Fault.Of(SkiaReason.Derived, Open.Key)) {
                Key = tool.Key, Name = tool.Name, Icon = tool.Icon, Help = tool.Help,
            }), State)
            : new Tabs(tools.Map(static tool => tool.Key), key => faces[key], Open with { Value = active }) { Axis = axis, Style = new(StyleRole.Switcher) };
    }
}

public sealed record EdgeHandle : View.Component {
    public Bound<PanelState> Panel { get; init; }
    public Side Side { get; init; }

    public EdgeHandle(Bound<PanelState> panel, Side side) => (Panel, Side, Style) = (panel, side, new Look(StyleRole.Flex));

    public override View Drawn(Context context) {
        PanelState state = Panel.Value.IfNone(PanelState.Docked);
        bool collapsed = state == PanelState.Collapsed;
        PanelState next = collapsed ? PanelState.Docked : PanelState.Collapsed;
        float turn = Side.Map(near: 180f, far: 0f, top: -90f, bottom: 90f) + (collapsed ? 180f : 0f);
        return state == PanelState.Closed ? Empty : new Layers(new Layers { Style = new(StyleRole.Chevron) { Transform = SKMatrix.CreateRotationDegrees(turn) } }) {
            Key = Panel.Key,
            Style = new(StyleRole.EdgeHandle) { States = DisclosureState.Marks(collapsed, Panel.Settable) },
            Behavior = Behavior.None with { Part = Panel.Settable ? new Part.Press(_ => Panel.Write(EditPhase.Commit, next)) : None },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, collapsed ? "Panel.Show" : "Panel.Hide"),
                Expanded = !collapsed,
            },
        };
    }
}

public sealed record Notices(Seq<(Key Key, Toast Toast, NodaTime.Duration Lifetime)> Shown, Func<Key, IO<Unit>> Dismissed) : View.Component {
    private static readonly Key s_surface = Grips.Keyed(0);
    private static readonly Grips<bool> s_swiped = new(static _ => [], static (shown, _, _) => (shown, [])) {
        Placed = Some<Func<bool, Vector2, Option<Key>, KeyModifiers, Option<(bool Value, Key Key)>>>(static (shown, _, _, _) => Some((shown, s_surface))),
        Removed = Some<Func<bool, Seq<Key>, Option<(bool Value, HashMap<Key, Option<Key>> Renames)>>>(static (_, _) => Some((Value: false, Renames: HashMap((s_surface, Option<Key>.None))))),
        DraggedOut = true,
    };

    public int Limit { get; init; } = 3;

    public override View Drawn(Context context)
        => new Flex(PhysicalAxis.Vertical, toSeq(Shown.TakeLast(Limit)).Rev()
            .Map<View>(held => Faced(held.Key, held.Toast, held.Lifetime, context.Format.Culture))) {
            Gap = Gap.Float,
        };

    private Flex Faced(Key key, Toast toast, NodaTime.Duration lifetime, CultureInfo culture) {
        bool failed = toast.Progress.Exists(static progress => progress is Progress.Failed);
        IO<Unit> dismiss = Dismissed(key);
        return new(PhysicalAxis.Horizontal,
            toast.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ControlForm.Gauge }).ToSeq()
            + Seq(new Text(toast.Text).Stretched(PhysicalAxis.Horizontal))
            + toast.Action.Map<View>(action => Form.Button(action.Name, Some(action.Run)) with {
                Key = new Key.Named(nameof(Toast.Action)).Under(key),
            }).ToSeq()
            + Seq(Form.Dismiss(dismiss) with {
                Key = new Key.Named(nameof(Form.Dismiss)).Under(key),
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = Messages.Of(typeof(View).Assembly).Write(culture, "Dismiss") },
            })) {
            Key = key,
            Align = UnitPoint.Center,
            Style = new(StyleRole.Popover) {
                Tint = toast.Hue,
                States = failed ? [StyleState.Refused] : [],
            },
            Behavior = Behavior.None with {
                Part = new Part.Drag<bool>(Bound.OnCommit(key, toast.Text, value: true, shown => shown ? unitIO : dismiss), s_swiped),
                Expires = toast.Progress.ForAll(static progress => progress is Progress.Done) ? Expiry.Validated(lifetime, dismiss).ToOption() : None,
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Status,
                Label = toast.Text,
                StatusText = string.IsNullOrWhiteSpace(toast.Text) ? None : Some(toast.Text),
                Live = failed ? AccessLive.Assertive : AccessLive.Polite,
            },
        };
    }
}
