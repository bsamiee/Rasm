using System.Globalization;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ToolPanel<TState>(Interface<TState> Declared, Snapshot<TState> State, Bound<Key> Open) : View.Component where TState : notnull {
    internal Option<SessionView> Session { get; init; }
    public Option<Bound<string>> Query { get; init; }
    public Option<Bound<SessionLayout>> Layout { get; init; }
    public Seq<View> Footer { get; init; }
    public Seq<Row<TState>> FooterActions { get; init; }
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Option<SessionLayout> layout = Layout.Bind(static bound => bound.Value);
        Seq<Tool<TState>> tools = Declared.Shown(State).Strict();
        return layout.Exists(static held => held.Panel == PanelState.Closed)
            ? new Layers()
            : (Open.Value.Bind(key => tools.Find(tool => tool.Key == key)) || tools.Head).Match(
                Some: tool => Paneled(tool, tools, layout.IfNone(() => new SessionLayout(tool.Key)), context),
                None: static () => new Layers { Style = new(StyleRole.Panel) });
    }

    private View Paneled(Tool<TState> tool, Seq<Tool<TState>> tools, SessionLayout layout, Context context) {
        Side declaredSide = Declared.SwitcherSide;
        Side side = declaredSide.Axis == PhysicalAxis.Horizontal && context.Width > 0f && context.Width < context.Theme.Control * 10f
            ? Side.Top
            : declaredSide;
        PhysicalAxis axis = side.Axis;
        Option<View> tabs = tools.Count > 1 ? Some(Switcher(tools, axis.Cross)) : None;
        Option<string> text = Query.Bind(static query => query.Value);
        Search filter = text.Map(Search.Of).IfNone(Search.Everything);
        Seq<Group<TState>> groups = Interface<TState>.Grouped(tool.Groups);
        Option<TextField> field = Query.Map(query => new TextField(query) {
            Key = new Key.Named(nameof(Search)).Under(tool.Key),
            Form = ControlForm.Search,
            Clears = true,
            PreserveOnBlur = true,
            Spoken = Accessible.Derived with { Shortcut = Declared.Search },
            Submitted = Declared.SearchArrangement.Filter(static arrangement => arrangement is Arrangement.Gallery).Map<Func<string, IO<Unit>>>(_ => submitted =>
                State.Targets.Head.Bind(state => new Result(state, Search.Of(submitted), State.Format.Culture).First([.. groups])).IfNone(unitIO)),
        });
        Form<TState> form = new(State, groups) {
            Layout = layout,
            Relaid = change => Layout.Map(bound => bound.Edited(new Edit<SessionLayout>(EditPhase.Commit, held => change(held)))).IfNone(unitIO),
            Filter = filter,
            Results = Declared.SearchArrangement.Filter(_ => !filter.Terms.IsEmpty),
            Pictures = Pictures,
        };
        Seq<View> items = FooterActions.IsEmpty ? Footer : Footer.Add(new ActionRow<TState>(FooterActions, State));
        Seq<View> footer = items.IsEmpty ? [] : [Divider(PhysicalAxis.Vertical), new Flex(PhysicalAxis.Horizontal, items) {
            Key = new Key.Named(nameof(Footer)),
            Align = UnitPoint.Center,
            Style = new(StyleRole.Toolbar),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar },
        }];
        Option<View> custom = from arrange in Declared.Panel
                              from session in Session
                              from search in field
                              select arrange(session, tool, tabs, search, form);
        return custom.Match(
            Some: arranged => footer.IsEmpty ? arranged : new Flex(PhysicalAxis.Vertical, arranged.Grown().Cons(footer)).Grown(),
            None: Standard);

        View Standard() {
            bool top = side == Side.Top;
            Option<View> rail = top
                ? field.Map(entry => tabs.Map<View>(pages => new SwitcherRow(pages, entry, text.Exists(static value => value.Length > 0))).IfNone(entry)) || tabs
                : tabs;
            View body = new Flex(PhysicalAxis.Vertical, [
                Title(tool),
                .. field.Filter(_ => !top).ToSeq(),
                new Scroll(PhysicalAxis.Vertical, form).Grown(),
                .. footer,
            ]) { Key = tool.Key }.Grown();
            View panel = new Flex(axis, side == Side.Near || top ? rail.ToSeq().Add(body) : body.Cons(rail.ToSeq())) {
                Style = new(StyleRole.Panel),
                Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = tool.Name, Help = tool.Help },
            }.Grown();
            return tabs.Filter(_ => axis == PhysicalAxis.Horizontal).Map<View>(view => new Fitted(panel, view) { Along = axis }).IfNone(panel);
        }
    }

    private sealed record Result(TState State, Search Filter, CultureInfo Culture) : FieldReader<TState, Option<IO<Unit>>> {
        internal Option<IO<Unit>> First(Seq<Row<TState>> rows)
            => rows.Filter(row => row.Shown(State)).Choose(row => row switch {
                Group<TState> group => First(group.Rows),
                Field<TState> field => field.Read(this),
                Command<TState> or Display<TState> => None,
            }).Head;

        public override Option<IO<Unit>> Read<T>(Field<TState, T> field) => None;

        public override Option<IO<Unit>> Read<T>(Items<TState, T> items)
            => from activate in items.Activated
               from values in items.Member.Read(State)
               from match in values.Find(item => items.Holds(State, item) && Filter.Matches(items.Face(State, item).In(Culture), Culture))
               select activate(State, match);
    }

    private sealed record SwitcherRow(View Pages, View Search, bool Active) : Component {
        public override View Drawn(Context context) {
            Sizing collapsed = new Sizing.Fixed(new Metric.Points(context.Theme.Control));
            return new Layers(
                new Flex(PhysicalAxis.Horizontal, Pages.Stretched(PhysicalAxis.Horizontal), new Layers { BoxSizing = new BoxSizing(collapsed, Sizing.Content) }),
                new SearchBox(Search, collapsed, Active) { Style = new(StyleRole.Flex) }) {
                Align = UnitPoint.Trailing,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            };
        }
    }

    private sealed record SearchBox(View Search, Sizing Collapsed, bool Active) : Component {
        public override View Drawn(Context context)
            => Search with {
                BoxSizing = Search.BoxSizing with {
                    Width = Active || context.Phase.Has(StyleState.FocusWithin) ? new Sizing.Fixed(new Metric.Points(context.Width)) : Collapsed,
                },
            };
    }

    private Flex Title(Tool<TState> tool)
        => new(PhysicalAxis.Horizontal,
            Seq(new Text(tool.Name) {
                Role = TypeRole.Title,
                MaxLines = 1,
                Behavior = Behavior.None with { Help = tool.Help.Map(static help => (View)new Text(help)) },
                Spoken = Accessible.Derived with { Role = AccessRole.Heading },
            }.Stretched(PhysicalAxis.Horizontal))
            + (tool.Actions.IsEmpty ? [] : Seq<View>(new Strip<TState>(tool.Actions.Map(static action => (Row<TState>)action), State) { Axis = PhysicalAxis.Horizontal }))) {
            Style = new(StyleRole.Header),
        };

    private View Switcher(Seq<Tool<TState>> tools, PhysicalAxis axis) {
        return Declared.Switcher is Arrangement.List
            ? new Menu<TState>(tools.Map<Row<TState>>(tool => new Operation<TState>(_ => Open.Write(EditPhase.Commit, tool.Key)) {
                Key = tool.Key, Name = tool.Name, Icon = tool.Icon, Help = tool.Help,
            }), State)
            : Tabbed();

        Tabs Tabbed() {
            HashMap<Key, Item<Key>> faces = toHashMap(tools.Map(static tool => (tool.Key, new Item<Key>(tool.Name) { Icon = tool.Icon, Note = tool.Help })));
            return new(tools.Map(static tool => tool.Key), key => faces[key], Open) { Axis = axis, Style = new(StyleRole.Switcher) };
        }
    }
}

public sealed record EdgeHandle : View.Component {
    public EdgeHandle(Bound<PanelState> panel, Side side) => (Panel, Side, Style) = (panel, side, new Look(StyleRole.Flex));

    public Bound<PanelState> Panel { get; init; }
    public Side Side { get; init; }

    public override View Drawn(Context context) {
        bool collapsed = Panel.Value.Exists(static state => state == PanelState.Collapsed);
        PanelState next = collapsed ? PanelState.Docked : PanelState.Collapsed;
        float turn = Side.Map(near: 180f, far: 0f, top: -90f, bottom: 90f) + (collapsed ? 180f : 0f);
        return Panel.Value.Exists(static state => state == PanelState.Closed) ? new Layers() : new Layers(new Layers {
            Style = new(StyleRole.Chevron) { Transform = SKMatrix.CreateRotationDegrees(turn) },
        }) {
            Key = Panel.Key,
            Style = new(StyleRole.EdgeHandle) { States = DisclosureState.Marks(collapsed, Panel.Settable) },
            Behavior = Behavior.None with { Part = Panel.Settable ? new Part.Press(_ => Panel.Write(EditPhase.Commit, next)) : None },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, collapsed ? "Show panel" : "Hide panel"),
                Expanded = !collapsed,
            },
        };
    }
}

public sealed record Notices(Seq<(Key Key, Toast Toast, NodaTime.Duration Lifetime)> Shown, Func<Key, IO<Unit>> Dismissed) : View.Component {

    // --- [STATE]

    private static readonly Key s_surface = Grips.Keyed(0);
    private static readonly Grips<bool> s_swiped = new(static _ => [], static (shown, _, _) => (shown, [])) {
        Placed = static (shown, _, _) => Some((shown, s_surface)),
        Removed = static (_, _) => Some((Value: false, Renames: HashMap((s_surface, Option<Key>.None)))),
        DraggedOut = true,
    };

    public int Limit { get; init; } = 3;

    // --- [DRAWING]

    public override View Drawn(Context context)
        => new Flex(PhysicalAxis.Vertical, toSeq(Shown.TakeLast(Limit)).Rev().Map<View>(held => Faced(held.Key, held.Toast, held.Lifetime, context.Format.Culture))) {
            Gap = Gap.Float,
        };

    private Flex Faced(Key key, Toast toast, NodaTime.Duration lifetime, CultureInfo culture) {
        bool failed = toast.Progress.Exists(static progress => progress is Progress.Failed);
        IO<Unit> dismiss = Dismissed(key);
        return new(PhysicalAxis.Horizontal,
            toast.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ControlForm.Gauge }).ToSeq()
            + Seq(new Text(toast.Text).Stretched(PhysicalAxis.Horizontal))
            + toast.Action.Map<View>(action => Form.Glyphed(new Text(action.Name) { Role = TypeRole.Label, VerticalAlignment = Fraction.Half }) with {
                Key = new Key.Named(nameof(Toast.Action)).Under(key),
                Behavior = Behavior.None with { Part = new Part.Press(_ => action.Run) },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = action.Name },
            }).ToSeq()
            + Seq(Form.Dismiss(dismiss) with {
                Key = new Key.Named(nameof(Form.Dismiss)).Under(key),
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = Messages.Of(typeof(View).Assembly).Write(culture, "Cancel") },
            })) {
            Key = key,
            Style = new(StyleRole.Popover) {
                Tint = toast.Hue,
                States = failed ? [StyleState.Refused] : [],
            },
            Behavior = Behavior.None with {
                Part = new Part.Drag<bool>(new Bound<bool>(key, toast.Text, Some(value: true), edit =>
                    edit.Phase == EditPhase.Commit && edit.Change(true).ToOption().Exists(static shown => !shown) ? dismiss : unitIO) {
                    Settable = true,
                }, s_swiped),
                Expires = toast.Progress.ForAll(static progress => progress is Progress.Done) ? Some(new Expiry(lifetime, dismiss)) : None,
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Status,
                Label = toast.Text,
                StatusText = toast.Text,
                Live = failed ? AccessLive.Assertive : AccessLive.Polite,
            },
        };
    }
}
