using System.Globalization;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Tabs(Seq<Key> Items, Option<Key> Value, Func<Key, string> Label, Func<Edit<Key>, IO<Unit>> Selected) {
    private static readonly Key s_folded = new Key.Named("overflow");

    // --- [STATE]

    public Option<Func<Key, GlyphSource>> Glyph { get; init; }
    public Option<Func<Key, View>> Face { get; init; }
    public Func<Key, bool> Enabled { get; init; } = static _ => true;
    public Option<Func<Key, View>> Content { get; init; }
    public Option<Func<Edit<Seq<Key>>, IO<Unit>>> Edited { get; init; }
    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Horizontal;

    public View Drawn {
        get {
            Func<Key, Seq<View>> labeled = key => Labeled(key) + Edited.Map(edited => Part.Press.Dismiss(Part.Choice.Without(Items, edited)([key]))).ToSeq();
            View strip = (Glyph.IsSome
                ? new View.Choice(Axis, [Strip(labeled, tabs => new View.Flex(Axis, tabs)), Strip(Iconic, Collapsing)])
                : Strip(labeled, Collapsing)) with {
                Width = Axis.Map(horizontal: Sizing.Grow.Unit, vertical: Option<Sizing>.None),
                Height = Axis.Map(horizontal: Option<Sizing>.None, vertical: Sizing.Grow.Unit),
            };
            return (from content in Content from key in Value select content(key)).Match(
                Some: page => new View.Flex(Axis.Cross, [strip, page with { Width = page.Width | Some<Sizing>(Sizing.Grow.Unit), Height = page.Height | Some<Sizing>(Sizing.Grow.Unit) }]).Grown,
                None: () => strip);
        }
    }

    // --- [STRIPS]

    private View Strip(Func<Key, Seq<View>> content, Func<Seq<View>, View> container)
        => new Part.Choice(Items.Filter(Enabled).Strict(), Value, Selected) {
            Reorder = Items.ForAll(Enabled) ? Edited : None,
            Removed = Edited.Map(edited => Part.Choice.Without(Items, edited)),
        }.Drawn(Items, key => new View.Flex(PhysicalAxis.Horizontal, content(key)) { Role = StyleRole.Tab, Accessible = new Accessible { Role = AccessRole.Tab, Label = Label(key) } }, tabs => container(tabs) with {
            Role = StyleRole.TabList,
            Accessible = new Accessible { Role = AccessRole.TabList, Orientation = Axis },
        });

    private View.Collapsing Collapsing(Seq<View> tabs)
        => new(Axis, tabs, hidden => Overflow(hidden, new Part.Choice(hidden.Filter(Enabled).Strict(), Value, Selected), Labeled)) { Kept = toHashSet((Value.Filter(key => Items.Exists(item => item == key)) || Items.Head).ToSeq()) };

    internal static View Overflow(Seq<Key> hidden, Part.Choice choice, Func<Key, Seq<View>> row)
        => Picker.Dropdown(new View.Flex(PhysicalAxis.Horizontal, [new View.Box { Role = StyleRole.Overflow, Align = UnitPoint.Center }]) { Role = StyleRole.Button }, () => choice.Drawn(hidden,
            key => new View.Flex(PhysicalAxis.Horizontal, row(key)) { Width = Sizing.Grow.Unit, Accessible = new Accessible { Role = AccessRole.MenuItem } },
            static rows => new View.Flex(PhysicalAxis.Vertical, rows) { Role = StyleRole.Menu, Accessible = new Accessible { Role = AccessRole.Menu } })) with {
            Key = s_folded,
        };

    private Seq<View> Iconic(Key key) => Face.Map(face => Seq(face(key))).IfNone(() => Panel.Icon(Glyph.Map(glyph => glyph(key))));

    private Seq<View> Labeled(Key key) => Iconic(key) + (Face.IsSome ? [] : Seq<View>(new View.Text([Label(key)]) { MaxLines = 1, Align = UnitPoint.Center }));
}

public sealed record Breadcrumb(Seq<Key> Path, Func<Key, View> Face, Func<Key, IO<Unit>> Pressed) {
    private static readonly View s_separator = new View.Box { Role = StyleRole.Chevron, Align = UnitPoint.Center };

    public View Drawn
        => new View.Collapsing(PhysicalAxis.Horizontal, Path.Map(Segment), hidden => new View.Flex(PhysicalAxis.Horizontal, [
            Tabs.Overflow(hidden, new Part.Choice(hidden, None, edit => edit.Value.Filter(_ => edit.Phase == EditPhase.Commit).Map(Pressed).IfNone(unitIO)), key => [Face(key) with { Width = Sizing.Grow.Unit }]),
            s_separator,
        ])) {
            From = CollapseEnd.Start,
            Kept = toHashSet(Seq(Path.Head, Path.Last).Somes()),
            States = [StyleState.Borderless],
        };

    private View Segment(Key key) {
        View face = Face(key);
        bool last = Path.Last == Some(key);
        return new View.Flex(PhysicalAxis.Horizontal,
            Seq(new Part.Press(_ => Pressed(key)).Drawn(face with { Role = face.Role | Some(StyleRole.Button), States = last ? face.States.TryAdd(StyleState.Selected) : face.States }))
            + (last ? [] : Seq(s_separator))) {
            Key = key,
        };
    }
}

public sealed record Step(Key Key, string Title, View Content) {
    public Fin<Unit> Valid { get; init; } = unit;
    public Option<string> Summary { get; init; }
}

public sealed record Steps(Seq<Step> Pages, Key Current, Func<Edit<Key>, IO<Unit>> Edited, CommandPresentation Back, CommandPresentation Next, DialogAction Finish) {
    public Option<DialogAction> Cancel { get; init; }

    public Fin<View> Drawn(CultureInfo culture) {
        HashMap<Key, (Step Page, int Index)> indexed = toHashMap(Pages.Map(static (page, index) => (page.Key, (Page: page, Index: index))));
        int reach = int.Min(Pages.TakeWhile(static page => page.Valid.IsSucc).Count + 1, Pages.Count);
        return
            from at in indexed.Find(Current).Map(static held => held.Index).ToFin(Fault.Of(UIReason.Missing, Current))
            let next = Pages.Skip(at + 1).Head
            select (View)new View.Flex(PhysicalAxis.Vertical,
                Seq(new Tabs(Pages.Map(static page => page.Key), Some(Current), key => indexed[key].Page.Title, Edited) {
                    Face = Some<Func<Key, View>>(key => Marker(indexed[key].Page, indexed[key].Index, at, culture)),
                    Enabled = key => indexed[key].Index < reach,
                    Content = Some<Func<Key, View>>(key => indexed[key].Page.Content),
                }.Drawn)
                + DialogAction.Footer(
                    Cancel.ToSeq()
                    + (at > 0 ? Pages.At(at - 1) : Option<Step>.None).Map(prior => new DialogAction(Back, Edited(Edit.Of(EditPhase.Commit, prior.Key)))).ToSeq()
                    + Seq(next.Match(
                        Some: following => new DialogAction(Next, Edited(Edit.Of(EditPhase.Commit, following.Key))) { States = [StyleState.Default] },
                        None: () => Finish with { States = Finish.States.TryAdd(StyleState.Default) })),
                    next.IsSome ? Pages.Skip(at).Head.Map(static page => page.Valid).IfNone(unit) : Pages.Traverse(static page => page.Valid).As().Map(static _ => unit))) {
                Width = Sizing.Grow.Unit,
            };
    }

    private static View.Flex Marker(Step page, int index, int at, CultureInfo culture) {
        bool done = index < at && page.Valid.IsSucc;
        return new(PhysicalAxis.Horizontal, [
            Panel.StatusGlyph(done ? [StyleState.Success] : []).IfNone(() => new View.Text([(index + 1).ToString(culture)]) { Role = StyleRole.Caption, Align = UnitPoint.Center }),
            new View.Flex(PhysicalAxis.Vertical,
                Seq<View>(new View.Text([page.Title]) { MaxLines = 1 })
                + page.Summary.Filter(_ => done).Map(static summary => (View)new View.Text([summary]) { Role = StyleRole.Caption, MaxLines = 1 }).ToSeq()) {
                Align = UnitPoint.Center,
            },
        ]);
    }
}
