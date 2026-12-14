using System.Globalization;
using Rasm.UI.Motion;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DialogAction(CommandPresentation Presentation, IO<Unit> Run) {
    public HashSet<StyleState> States { get; init; }

    internal static Seq<View> Footer(Seq<DialogAction> actions, Fin<Unit> valid)
        => actions.IsEmpty ? [] : Seq<View>(new View.Flex(PhysicalAxis.Horizontal, Seq<View>(new View.Box { Width = Sizing.Grow.Unit }) + actions.Map(action => action.Drawn(valid.IsFail))) {
            Width = Sizing.Grow.Unit,
        });

    private View Drawn(bool gated) {
        HashSet<StyleState> state = gated && States.Contains(StyleState.Default) ? States.TryAdd(StyleState.Disabled) : States;
        return Presentation.Button(state, AccessRole.Button, StyleRole.Button, Some(new Part.Press(_ => Run)), CommandPresentation.IconAndLabel(Presentation, state));
    }
}

public sealed record Dialog(string Title, Seq<View> Content) {
    public UnitPoint Edge { get; init; } = UnitPoint.Center;
    public bool Modal { get; init; } = true;
    public Option<string> Message { get; init; }
    public Seq<View> Tools { get; init; }
    public Seq<DialogAction> Actions { get; init; }
    public Fin<Unit> Valid { get; init; } = unit;
    public Option<IO<Unit>> Dismissed { get; init; }
    public HashSet<StyleState> States { get; init; }

    public View.Layer Drawn {
        get {
            Option<Sizing> spanned = new Sizing.Percent(Fraction.MaxValue);
            bool upright = Edge.X == Fraction.MinValue || Edge.X == Fraction.MaxValue;
            bool level = !upright && (Edge.Y == Fraction.MinValue || Edge.Y == Fraction.MaxValue);
            return new(new View.Flex(PhysicalAxis.Vertical,
                Seq<View>(Panel.Header(Panel.StatusGlyph(States).ToSeq(), Title, None, Tools + Dismissed.Filter(_ => Actions.IsEmpty).Map(Part.Press.Dismiss).ToSeq()))
                + Panel.Scrolled(Message.Map(static text => (View)new View.Text([text]) { Width = Sizing.Grow.Unit }).ToSeq() + Content)
                + DialogAction.Footer(Actions, Valid)) {
                Role = upright || level ? StyleRole.Sheet : StyleRole.Dialog,
                States = States,
            }) {
                Anchor = None,
                Modal = Modal,
                Side = UnitPoint.Center,
                Align = Edge,
                Width = level ? spanned : None,
                Height = upright ? spanned : None,
                Dismissed = Dismissed,
                Accessible = new Accessible { Label = Title, Help = Message },
            };
        }
    }
}

public sealed record Palette<TItem>(Seq<TItem> Items, Func<TItem, CommandPresentation> Presented, TextField Query, Func<Seq<Key>, Part.Choice> Choice) where TItem : notnull {
    public Func<TItem, Option<string>> Group { get; init; } = static _ => None;
    public Func<TItem, Option<View>> Preview { get; init; } = static _ => None;
    public Seq<Key> Recent { get; init; }
    public Option<IO<Unit>> Dismissed { get; init; }

    public Func<HashSet<Key>, View.Layer> Drawn(CultureInfo culture) {
        Search query = Query.Search;
        Seq<(TItem Item, CommandPresentation Shown)> entries = Items.Map(item => (Item: item, Shown: Presented(item))).Strict();
        Seq<(TItem Item, CommandPresentation Shown)> recent = query.Terms.IsEmpty && !Recent.IsEmpty ? Recent.Choose(toHashMap(entries.Map(static entry => (entry.Shown.Key, entry))).Find).Strict() : [];
        HashSet<Key> recents = toHashSet(recent.Map(static entry => entry.Shown.Key));
        Seq<(Option<string> Heading, Seq<(TItem Item, CommandPresentation Shown)> Items)> groups = (recent.IsEmpty ? [] : Seq((Heading: Option<string>.None, Items: recent)))
            + toSeq(entries.Filter(entry => !recents.Contains(entry.Shown.Key) && query.Matches(entry.Shown.Caption, culture)).GroupBy(entry => Group(entry.Item)))
                .Map(static group => (Heading: group.Key, Items: toSeq(group).Strict()));
        Seq<(TItem Item, CommandPresentation Shown)> found = groups.Bind(static group => group.Items).Strict();
        Part.Choice choice = Choice(found.Map(static entry => entry.Shown.Key).Strict());
        Option<(TItem Item, CommandPresentation Shown)> led = choice.Value.Lead.Bind(lead => found.Find(entry => entry.Shown.Key == lead));
        Option<(TItem Item, CommandPresentation Shown)> current = led || found.Head;
        Seq<(Key Key, Func<View> Face)> rows = groups.Map((group, index) =>
            (group.Heading.Map(static title => (View)new View.Text([title]) { Role = StyleRole.Caption, MaxLines = 1, Align = new UnitPoint(Fraction.MinValue, Fraction.MaxValue), Accessible = new Accessible { Role = AccessRole.Heading } })
                || (index > 0 ? Some(View.Divider(PhysicalAxis.Vertical) with { Align = UnitPoint.Center }) : None))
                .Map(lead => (Key: (Key)new Key.Named($"group {group.Heading.IfNone("")}"), Face: (Func<View>)(() => lead))).ToSeq()
            + group.Items.Map(entry => (entry.Shown.Key, Face: (Func<View>)(() => entry.Shown.Item([], None, query.Marked(entry.Shown.Caption, culture)))))).Flatten().Strict();
        HashSet<Key> widest = toHashSet(Optional(found.Map(static entry => entry.Shown).AsEnumerable().MaxBy(static shown => shown.Caption.Length + shown.Shortcut.Map(static shortcut => shortcut.Spelled.Length).IfNone(0))).Map(static shown => shown.Key).ToSeq());
        Func<HashSet<Key>, View.Lazy> listed = (led.IsSome ? choice : choice with { Value = new Selection.One(current.Map(static entry => entry.Shown.Key)) })
            .Windowed(rows, static row => row.Key, static row => row.Face(), new Tracks([Sizing.Grow.Unit]), StyleRole.ListRow);
        Func<HashSet<Key>, View> results = found.IsEmpty
            ? static _ => new View.Box()
            : realized => new View.Scroll(PhysicalAxis.Vertical, listed(realized.Union(widest)) with { Accessible = new Accessible { Role = AccessRole.Menu } }).Grown;
        Func<View, View> beside = current.Bind(entry => Preview(entry.Item)).Match<Func<View, View>>(
            Some: static pane => list => new View.Choice(PhysicalAxis.Horizontal, [new View.Flex(PhysicalAxis.Horizontal, [list, pane]) { Width = Sizing.Grow.Unit }, list]).Grown,
            None: static () => identity);
        return realized => new(new View.Flex(PhysicalAxis.Vertical, [(Query with { Glyph = Query.Glyph | Some(StyleRole.Magnifier) }).Drawn, beside(results(realized))]) {
            Role = StyleRole.Popover,
        }) {
            Anchor = None,
            Side = UnitPoint.Center,
            Align = new UnitPoint(Fraction.Half, Fraction.MinValue),
            Dismissed = Dismissed,
            Accessible = new Accessible { Label = Query.Placeholder },
        };
    }
}

public sealed record Toast(Key Key, View Content, Option<NodaTime.Duration> Lifetime);

public sealed record Toasts(Seq<Toast> Shown, Func<Key, IO<Unit>> Dismissed) {
    private static readonly Key s_surface = new Key.Ordinal(0);
    private static readonly Points<bool> s_swiped = new(static _ => [], static (shown, _, _) => (shown, [])) {
        Placed = static (shown, _, _) => Some((shown, s_surface)),
        Removed = static (_, _) => Some((Value: false, Renames: HashMap((s_surface, Option<Key>.None)))),
        DraggedOut = true,
    };

    public StyleRole Role { get; init; } = StyleRole.Popover;
    public UnitPoint Corner { get; init; } = new(Fraction.MaxValue, Fraction.MaxValue);
    public int Limit { get; init; } = 3;

    public View.Layer Drawn => new(new View.Flex(PhysicalAxis.Vertical, toSeq(Shown.TakeLast(Limit)).Map<View>(toast => new View.Plot(PlotPlane.Cartesian.Unit, [
        new Handles<bool>(Value: true, s_swiped, edit => when(edit.Phase == EditPhase.Commit && edit.Value.Exists(static shown => !shown), Dismissed(toast.Key)).As()).Drawn(PlotPlane.Cartesian.Unit, []),
        new View.Flex(PhysicalAxis.Horizontal, [toast.Content]) { Role = Role, Accessible = new Accessible { Role = AccessRole.Status, Interrupts = Some(value: false) } },
    ]) {
        Key = toast.Key,
        Expires = toast.Lifetime.Map(lifetime => new Expiry(lifetime, Dismissed(toast.Key))),
    })) { Align = Corner }) { Anchor = None, Side = Corner, Align = Corner };
}
