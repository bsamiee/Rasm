using System.Globalization;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Controls;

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
        Seq<Tool<TState>> tools = Declared.Shown(State).Strict();
        Option<Tool<TState>> current = Open.Value.Bind(key => tools.Find(tool => tool.Key == key)) || tools.Head;
        return Layout.Bind(static bound => bound.Value).Exists(static layout => layout.Panel == PanelState.Closed)
            ? new Layers()
            : current.Match(Some: tool => Paneled(tool, tools, context), None: static () => new Layers { Style = new(StyleRole.Panel) });
    }

    private View Paneled(Tool<TState> tool, Seq<Tool<TState>> tools, Context context) {
        Side declaredSide = Declared.SwitcherSide;
        Side side = declaredSide.Axis == PhysicalAxis.Horizontal && context.Width > 0f && context.Width < context.Theme.Control * 10f
            ? Side.Top
            : declaredSide;
        PhysicalAxis axis = side.Axis;
        Option<View> tabs = tools.Count > 1 ? Some(Switcher(tools, axis.Cross)) : None;
        bool hasQuery = Query.Bind(static query => query.Value).Exists(static text => text.Length > 0);
        Option<TextField> field = Query.Map(query => new TextField(query) {
            Key = new Key.Named("Search").Under(tool.Key),
            Form = ControlForm.Search,
            Clears = true,
            PreserveOnBlur = true,
            Spoken = Accessible.Derived with { Shortcut = Declared.Search },
            Submitted = Declared.SearchArrangement.Filter(static layout => layout is Arrangement.Gallery).Map<Func<string, IO<Unit>>>(_ => text =>
                State.Targets.Head.Bind(state => new Result(state, Search.Of(text), State.Format.Culture).First([.. tool.Groups])).IfNone(unitIO)),
        });
        Search filter = Query.Bind(static query => query.Value).Map(Search.Of).IfNone(Search.Everything);
        Form<TState> form = new(State, Interface<TState>.Grouped(tool.Groups)) {
            Layout = Layout.Bind(static layout => layout.Value).IfNone(() => new SessionLayout(tool.Key)),
            Relaid = change => Layout.Map(layout => layout.Edited(new Edit<SessionLayout>(EditPhase.Commit, held => change(held)))).IfNone(unitIO),
            Filter = filter,
            Results = Declared.SearchArrangement.Filter(_ => !filter.Terms.IsEmpty),
            Pictures = Pictures,
        };
        Option<View> footer = PersistentFooter();
        return (from arrange in Declared.Panel
                from session in Session
                from search in field
                let arranged = arrange(session, tool, tabs, search, form)
                select footer.Match(
                    Some: bar => new Flex(PhysicalAxis.Vertical, arranged.Grown(), Divider(PhysicalAxis.Vertical), bar).Grown(),
                    None: () => arranged)).IfNone(() => {
                        Option<View> search = field.Map<View>(static entry => entry);
                        Option<View> rail = side == Side.Top
                            ? search.Map(entry => tabs.Map<View>(pages => new SwitcherRow(pages, entry, hasQuery)).IfNone(entry)) || tabs
                            : tabs;
                        View body = new Flex(PhysicalAxis.Vertical, [
                            Title(tool),
                        .. search.Filter(_ => side != Side.Top).ToSeq(),
                        new Scroll(PhysicalAxis.Vertical, form).Grown(),
                        .. footer.Map(bar => Seq(Divider(PhysicalAxis.Vertical), bar)).IfNone([]),
                    ]) { Key = tool.Key }.Grown();
                        View panel = new Flex(axis, side == Side.Near || side == Side.Top ? rail.ToSeq().Add(body) : body.Cons(rail.ToSeq())) {
                            Style = new(StyleRole.Panel),
                            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = tool.Name, Help = tool.Help },
                        }.Grown();
                        return rail.Filter(_ => tabs.IsSome && side.Axis == PhysicalAxis.Horizontal)
                            .Map(view => (View)new Fitted(panel, view) { Along = PhysicalAxis.Horizontal }).IfNone(panel);
                    });
    }

    private Option<View> PersistentFooter() {
        Seq<View> items = Footer + (FooterActions.IsEmpty
            ? Seq<View>()
            : Seq<View>(new Strip<TState>(FooterActions, State) { Axis = PhysicalAxis.Horizontal, SynchronizedCollapse = true }));
        return items.IsEmpty
            ? None
            : Some<View>(new Flex(PhysicalAxis.Horizontal, items) {
                Key = new Key.Named("Footer"),
                Align = UnitPoint.Center,
                Style = new(StyleRole.Toolbar),
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Spoken = Accessible.Derived with { Role = AccessRole.Toolbar },
            });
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
        HashMap<Key, Tool<TState>> keyed = toHashMap(tools.Map(static tool => (tool.Key, tool)));
        return Declared.Switcher switch {
            Arrangement.List => new Menu<TState>(tools.Map(tool => (Row<TState>)new Operation<TState>(_ => Open.Write(EditPhase.Commit, tool.Key)) {
                Key = tool.Key, Name = tool.Name, Icon = tool.Icon, Help = tool.Help,
            }), State),
            Arrangement.Icons or Arrangement.Tabs or Arrangement.Form or Arrangement.Line or Arrangement.Outline or Arrangement.Table
                or Arrangement.Frames or Arrangement.Gallery or Arrangement.Sheets or Arrangement.Sentence
                => new Tabs(tools.Map(static tool => tool.Key), key => keyed.Find(key)
                    .Map(static tool => new Item<Key>(tool.Name) { Icon = tool.Icon, Note = tool.Help })
                    .IfNone(() => new Item<Key>(key.Identifier)), Open) {
                    Axis = axis,
                    Style = new(StyleRole.Switcher),
                },
        };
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
            Style = new(StyleRole.EdgeHandle) { States = (collapsed ? [StyleState.Chosen] : HashSet<StyleState>.Empty).Union(Panel.Settable ? [] : [StyleState.Disabled]) },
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

    private static readonly Key s_surface = new Key.Ordinal(0);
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
        return new(PhysicalAxis.Horizontal,
            toast.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ControlForm.Gauge }).ToSeq()
            + Seq(new Text(toast.Text).Stretched(PhysicalAxis.Horizontal))
            + toast.Action.Map(action => (View)new Layers(new Text(action.Name) { Role = TypeRole.Label, VerticalAlignment = Fraction.Half }) {
                Key = new Key.Named("Action").Under(key),
                Style = new(StyleRole.Button),
                Behavior = Behavior.None with { Part = new Part.Press(_ => action.Run) },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = action.Name },
            }).ToSeq()
            + Seq(Form.Dismiss(Dismissed(key)) with {
                Key = new Key.Named("Dismiss").Under(key),
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = Messages.Of(typeof(View).Assembly).Write(culture, "Cancel") },
            })) {
            Key = key,
            Style = new(StyleRole.Popover) {
                Tint = toast.Hue,
                States = failed ? [StyleState.Refused] : [],
            },
            Behavior = Behavior.None with {
                Part = new Part.Drag<bool>(new Bound<bool>(key, toast.Text, Some(value: true), edit =>
                    edit.Phase == EditPhase.Commit && edit.Change(true).ToOption().Exists(static shown => !shown) ? Dismissed(key) : unitIO) {
                    Settable = true,
                }, s_swiped),
                Expires = toast.Progress.ForAll(static progress => progress switch {
                    Progress.Done => true,
                    Progress.Waiting or Progress.Running or Progress.Failed => false,
                })
                    ? Some(new Expiry(lifetime, Dismissed(key)))
                    : None,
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
