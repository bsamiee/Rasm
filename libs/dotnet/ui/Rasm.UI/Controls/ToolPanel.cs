using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ToolPanel<TState>(Interface<TState> Declared, Snapshot<TState> State, Bound<Key> Open) : View.Component where TState : notnull {
    public Option<Bound<string>> Query { get; init; }
    public Option<Bound<SessionLayout>> Layout { get; init; }
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    private Seq<Tool<TState>> Shown => Declared.Tools.Filter(tool => State.Targets.Head.Map(tool.Shown).IfNone(true));

    // --- [DRAWING]

    public override View Drawn(Context context)
        => (Open.Value.Bind(key => Shown.Find(tool => Keyed(tool) == key)) || Shown.Head).Match(
            Some: tool => Shown.Count > 1 ? (View)new View.Fitted(Paneled(tool, Some(Switcher)), Switcher) { Along = PhysicalAxis.Horizontal } : Paneled(tool, None),
            None: () => new View.Layers { Style = new(StyleRole.Panel) });

    private View Paneled(Tool<TState> tool, Option<View> switcher)
        => new View.Layers(
            new View.Stack(Declared.Switcher.Side.Map(near: PhysicalAxis.Horizontal, far: PhysicalAxis.Horizontal, top: PhysicalAxis.Vertical, bottom: PhysicalAxis.Vertical),
                Declared.Switcher.Side.Map(near: true, far: false, top: true, bottom: false)
                    ? switcher.ToSeq().Add(Body(tool))
                    : Seq(Body(tool)) + switcher.ToSeq()).Grown,
            new View.Stack(PhysicalAxis.Vertical, new View.Layers().Grown, new View.Layers { Style = new(StyleRole.Wash) }.Stretched(PhysicalAxis.Horizontal)).Grown) {
            Style = new(StyleRole.Panel) { Tint = tool.Hue },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = tool.Name, Help = tool.Help },
        }.Grown;

    private View Body(Tool<TState> tool)
        => new View.Stack(PhysicalAxis.Vertical,
            Seq(Title(tool))
            + Query.Map(query => (View)new TextField(query) { Form = ControlForm.Search, Spoken = Accessible.Derived with { Shortcut = Declared.Search } }).ToSeq()
            + Seq<View>(new View.Scroll(PhysicalAxis.Vertical, new Form<TState>(State, tool.Groups.IsEmpty ? Group<TState>.Derived : tool.Groups) {
                Layout = Layout.Bind(static layout => layout.Value).IfNone(() => new SessionLayout(Keyed(tool))),
                Relaid = change => Layout.Map(layout => layout.Edited(new Edit<SessionLayout>(EditPhase.Commit, held => change(held)))).IfNone(unitIO),
                Filter = Query.Bind(static query => query.Value).Map(Search.Of).IfNone(Search.Everything),
                Pictures = Pictures,
            }).Grown)).Grown;

    private View Title(Tool<TState> tool)
        => new View.Stack(PhysicalAxis.Horizontal,
            Seq<View>(new View.Text(tool.Name) {
                Role = TypeRole.Title,
                Layout = new TextLayout { MaxLines = 1 },
                Behavior = Behavior.None with { Help = tool.Help.Map(static help => (View)new View.Text(help)) },
                Spoken = Accessible.Derived with { Role = AccessRole.Heading },
            }.Stretched(PhysicalAxis.Horizontal))
            + (tool.Actions.IsEmpty ? [] : Seq<View>(new Strip<TState>(tool.Actions.Map(static action => (Row<TState>)action), State) { Axis = PhysicalAxis.Horizontal }))) {
            Style = new(StyleRole.Header),
        };

    private View Switcher
        => Declared.Switcher.Arrangement switch {
            Arrangement.List => new Menu<TState>(Shown.Map(tool => (Row<TState>)new Effect<TState>(_ => Open.Write(EditPhase.Commit, Keyed(tool))) { Name = tool.Name, Icon = tool.Icon, Help = tool.Help }), State),
            Arrangement.Icons or Arrangement.Tabs or Arrangement.Form or Arrangement.Line or Arrangement.Outline or Arrangement.Table or Arrangement.Frames or Arrangement.Gallery
                => new Tabs(Shown.Map(Keyed), key => Shown.Find(tool => Keyed(tool) == key).Map(static tool => new Item<Key>(tool.Name) { Icon = tool.Icon, Note = tool.Help }).IfNone(() => new Item<Key>(key.Identifier)), Open) {
                    Axis = Declared.Switcher.Side.Map(near: PhysicalAxis.Vertical, far: PhysicalAxis.Vertical, top: PhysicalAxis.Horizontal, bottom: PhysicalAxis.Horizontal),
                    Style = new(StyleRole.Switcher),
                },
        };

    private static Key Keyed(Tool<TState> tool) => new Key.Named(tool.Name);
}

public sealed record EdgeHandle(Bound<PanelState> Panel, Side Side) : View.Component {
    public override View Drawn(Context context)
        => new View.Layers {
            Style = new(StyleRole.EdgeHandle) { States = Collapsed ? [StyleState.Chosen] : [] },
            Behavior = Behavior.None with { Part = Panel.Settable ? new Part.Press(_ => Panel.Write(EditPhase.Commit, Collapsed ? PanelState.Docked : PanelState.Collapsed)) : None },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, Collapsed ? "Show panel" : "Hide panel"),
                Expanded = !Collapsed,
            },
        }.Stretched(Side.Map(near: PhysicalAxis.Vertical, far: PhysicalAxis.Vertical, top: PhysicalAxis.Horizontal, bottom: PhysicalAxis.Horizontal));

    private bool Collapsed => Panel.Value.Exists(static state => state == PanelState.Collapsed);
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
        => new View.Stack(PhysicalAxis.Vertical, toSeq(Shown.TakeLast(Limit)).Rev().Map(held => new Part.Drag<bool>(
            new Bound<bool>(held.Key, held.Toast.Text, Some(true), edit => edit.Phase == EditPhase.Commit && edit.Change(true).ToOption().Exists(static shown => !shown) ? Dismissed(held.Key) : unitIO) {
                Settable = true,
            },
            s_swiped).Drawn(PlotPlane.Cartesian.Unit, Faced(held.Key, held.Toast, held.Lifetime)) with {
            Key = held.Key,
        })) {
            Gap = Gap.Float,
        };

    private View Faced(Key key, Toast toast, NodaTime.Duration lifetime)
        => new View.Stack(PhysicalAxis.Horizontal,
            toast.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ProgressStyle.Ring }).ToSeq()
            + Seq<View>(new View.Text(toast.Text).Stretched(PhysicalAxis.Horizontal))
            + toast.Action.Map(static action => (View)new View.Layers(new View.Text(action.Name) { Role = TypeRole.Label }) {
                Style = new(StyleRole.Button),
                Behavior = Behavior.None with { Part = new Part.Press(_ => action.Run) },
                Spoken = Accessible.Derived with { Role = AccessRole.Button },
            }).ToSeq()) {
            Style = new(StyleRole.Popover) {
                Tint = toast.Hue,
                States = toast.Progress.Exists(static progress => progress is Progress.Failed) ? [StyleState.Refused] : [],
            },
            Behavior = Behavior.None with {
                Expires = toast.Progress.ForAll(static progress => progress switch {
                    Progress.Done => true,
                    Progress.Waiting or Progress.Running or Progress.Failed => false,
                })
                    ? Some(new Expiry(lifetime, Dismissed(key)))
                    : None,
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Status, Interrupts = Some(false) },
        };
}
