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
    private static readonly View s_overflow = new View.Flex(PhysicalAxis.Horizontal, [new View.Box { Role = StyleRole.Overflow, Align = UnitPoint.Center }]) { Role = StyleRole.Button };

    // --- [STATE]

    public Option<Func<Key, GlyphSource>> Glyph { get; init; }
    public Option<Func<Key, View>> Face { get; init; }
    public Func<Key, bool> Enabled { get; init; } = static _ => true;
    public Option<Func<Key, View>> Content { get; init; }
    public Option<Func<Edit<Seq<Key>>, IO<Unit>>> Edited { get; init; }
    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Horizontal;

    public View Drawn {
        get {
            Seq<Tab> tabs = Items.Map(Faced).Strict();
            int chosen = tabs.TakeWhile(tab => Value != Some(tab.Key)).Count;
            View strip = new View.Choice(Axis, Seq(Strip(tabs, [], static tab => tab.Labeled)) + Glyph.Map(_ => Strip(tabs, [], static tab => tab.Iconic)).ToSeq()
                + toSeq(Range(1, int.Max(0, tabs.Count - 1))).Map(hidden => Folded(tabs, tabs.Count - hidden, chosen))) {
                Width = Axis.Map(horizontal: Sizing.Grow.Unit, vertical: Option<Sizing>.None),
                Height = Axis.Map(horizontal: Option<Sizing>.None, vertical: Sizing.Grow.Unit),
            };
            return (from content in Content from key in Value select content(key)).Match(
                Some: page => new View.Flex(Axis.Cross, [strip, page with { Width = page.Width | Some<Sizing>(Sizing.Grow.Unit), Height = page.Height | Some<Sizing>(Sizing.Grow.Unit) }]).Grown,
                None: () => strip);
        }
    }

    // --- [OVERFLOW]

    internal static View Listed(View face) => face with { Width = Sizing.Grow.Unit, Accessible = face.Accessible.Combine(new Accessible { Role = AccessRole.MenuItem }) };

    internal static View Overflow(Seq<(Key Key, View Row)> hidden, Part.Choice choice)
        => Picker.Dropdown(s_overflow, choice.Drawn(member => new View.Flex(PhysicalAxis.Vertical, hidden.Map(held => member(held.Row, held.Key))) {
            Role = StyleRole.Menu,
            Accessible = new Accessible { Role = AccessRole.Menu },
        })) with {
            Key = s_folded,
        };

    // --- [STRIPS]

    private View Folded(Seq<Tab> tabs, int count, int chosen)
        => chosen < count || chosen == tabs.Count
            ? Strip(tabs.Take(count), tabs.Skip(count), Compact)
            : Strip(tabs.Take(count - 1) + tabs.Skip(chosen).Take(1), tabs.Skip(count - 1).Take(chosen - count + 1) + tabs.Skip(chosen + 1), Compact);

    private View Compact(Tab tab) => Glyph.IsSome ? tab.Iconic : tab.Labeled;

    private View Strip(Seq<Tab> shown, Seq<Tab> hidden, Func<Tab, View> face) {
        Seq<Key> enabled = shown.Map(static tab => tab.Key).Filter(Enabled).Strict();
        return new Part.Choice(enabled, Value, Selected) {
            Reorder = hidden.IsEmpty && enabled.Count == shown.Count ? Edited : None,
            Removed = Edited.Map(edited => Part.Choice.Without(Items, edited)),
        }.Drawn(member => new View.Flex(Axis,
            shown.Map(tab => member(face(tab), tab.Key))
            + (hidden.IsEmpty ? [] : Seq(Overflow(hidden.Map(static tab => (tab.Key, tab.Row)), new Part.Choice(hidden.Map(static tab => tab.Key).Filter(Enabled).Strict(), Value, Selected))))) {
            Role = StyleRole.TabList,
            Accessible = new Accessible { Role = AccessRole.TabList, Orientation = Axis },
        });
    }

    private Tab Faced(Key key) {
        Seq<View> iconic = Face.Map(face => Seq(face(key))).IfNone(() => Panel.Icon(Glyph.Map(glyph => glyph(key)))).Strict();
        Seq<View> labeled = Face.IsSome ? iconic : iconic.Add(new View.Text([Label(key)]) { MaxLines = 1, Align = UnitPoint.Center });
        return new(key,
            Framed(labeled + Edited.Map(edited => Part.Press.Dismiss(Part.Choice.Without(Items, edited)([key]))).ToSeq()),
            Framed(iconic),
            Gated(Listed(new View.Flex(PhysicalAxis.Horizontal, labeled))));

        View Framed(Seq<View> content) => Gated(new View.Flex(PhysicalAxis.Horizontal, content) { Role = StyleRole.Tab, Accessible = new Accessible { Role = AccessRole.Tab, Label = Label(key) } });

        View Gated(View view) => Enabled(key) ? view : view.WithState(StyleState.Disabled);
    }

    private sealed record Tab(Key Key, View Labeled, View Iconic, View Row);
}

public sealed record Breadcrumb(Seq<Key> Path, Func<Key, View> Face, Func<Key, IO<Unit>> Pressed) {
    private static readonly View s_separator = new View.Box { Role = StyleRole.Chevron, Align = UnitPoint.Center };

    public View Drawn {
        get {
            Seq<(Key Key, View Segment, View Row)> crumbs = Path.Map(Faced).Strict();
            return new View.Choice(PhysicalAxis.Horizontal, toSeq(Range(0, int.Max(1, crumbs.Count - 1))).Map(hidden => (View)new View.Flex(PhysicalAxis.Horizontal,
                crumbs.Take(1).Map(static crumb => crumb.Segment) + (hidden is 0 ? [] : Folded(crumbs.Skip(1).Take(hidden))) + crumbs.Skip(1 + hidden).Map(static crumb => crumb.Segment)))) {
                States = [StyleState.Borderless],
            };
        }
    }

    private Seq<View> Folded(Seq<(Key Key, View Segment, View Row)> hidden)
        => [Tabs.Overflow(hidden.Map(static crumb => (crumb.Key, crumb.Row)), new Part.Choice(hidden.Map(static crumb => crumb.Key).Strict(), None, edit => edit.Value.Filter(_ => edit.Phase == EditPhase.Commit).Map(Pressed).IfNone(unitIO))), s_separator];

    private (Key Key, View Segment, View Row) Faced(Key key) {
        View face = Face(key);
        bool last = Path.Last == Some(key);
        return (key, new View.Flex(PhysicalAxis.Horizontal,
            Seq(new Part.Press(_ => Pressed(key)).Drawn(face with { Role = face.Role | Some(StyleRole.Button), States = last ? face.States.TryAdd(StyleState.Selected) : face.States }))
            + (last ? [] : Seq(s_separator))) {
            Key = key,
        }, Tabs.Listed(face));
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
