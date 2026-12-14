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
            HashMap<Key, View> labeled = Faced(key => Labeled(key) + Edited.Map(edited => Part.Press.Dismiss(Part.Choice.Without(Items, edited)([key]))).ToSeq());
            HashMap<Key, View> compact = Glyph.IsSome ? Faced(Iconic) : labeled;
            View strip = new View.Choice(Axis, Strip(Items.Count, labeled).Cons(toSeq(Range(0, Items.Count)).Skip(Glyph.IsSome ? 0 : 1).Map(hidden => Strip(Items.Count - hidden, compact)))) {
                Width = Axis.Map(horizontal: Sizing.Grow.Unit, vertical: Option<Sizing>.None),
                Height = Axis.Map(horizontal: Option<Sizing>.None, vertical: Sizing.Grow.Unit),
            };
            return (from content in Content from key in Value select content(key)).Match(
                Some: page => new View.Flex(Axis.Cross, [strip, page with { Width = page.Width | Some<Sizing>(Sizing.Grow.Unit), Height = page.Height | Some<Sizing>(Sizing.Grow.Unit) }]).Grown,
                None: () => strip);
        }
    }

    // --- [OVERFLOW]

    internal static Seq<View> Overflow(Seq<Key> hidden, Func<Seq<Key>, Part.Choice> choice, Func<Key, Seq<View>> row)
        => hidden.IsEmpty ? [] : [
            Picker.Dropdown(new View.Flex(PhysicalAxis.Horizontal, [new View.Box { Role = StyleRole.Overflow, Align = UnitPoint.Center }]) { Role = StyleRole.Button }, choice(hidden).Drawn(hidden,
                key => new View.Flex(PhysicalAxis.Horizontal, row(key)) { Width = Sizing.Grow.Unit, Accessible = new Accessible { Role = AccessRole.MenuItem } },
                static rows => new View.Flex(PhysicalAxis.Vertical, rows) { Role = StyleRole.Menu, Accessible = new Accessible { Role = AccessRole.Menu } })) with {
                Key = s_folded,
            },
        ];

    // --- [STRIPS]

    private View Strip(int count, HashMap<Key, View> faces) {
        int lead = int.Max(count - 1, Value.Bind(key => Items.Position(key)).IfNone(0));
        Seq<Key> shown = Items.Choose((index, key) => index < count - 1 || index == lead ? Some(key) : None).Strict();
        return new Part.Choice(shown.Filter(Enabled).Strict(), Value, Selected) {
            Reorder = count == Items.Count && Items.ForAll(Enabled) ? Edited : None,
            Removed = Edited.Map(edited => Part.Choice.Without(Items, edited)),
        }.Drawn(shown, key => faces[key], tabs => new View.Flex(Axis, tabs + Overflow(toSeq(Items.Except(shown)).Strict(), keys => new Part.Choice(keys.Filter(Enabled).Strict(), Value, Selected), Labeled)) {
            Role = StyleRole.TabList,
            Accessible = new Accessible { Role = AccessRole.TabList, Orientation = Axis },
        });
    }

    private HashMap<Key, View> Faced(Func<Key, Seq<View>> content)
        => toHashMap(Items.Map(key => (key, (View)new View.Flex(PhysicalAxis.Horizontal, content(key)) { Role = StyleRole.Tab, Accessible = new Accessible { Role = AccessRole.Tab, Label = Label(key) } })));

    private Seq<View> Iconic(Key key) => Face.Map(face => Seq(face(key))).IfNone(() => Panel.Icon(Glyph.Map(glyph => glyph(key))));

    private Seq<View> Labeled(Key key) => Iconic(key) + (Face.IsSome ? [] : Seq<View>(new View.Text([Label(key)]) { MaxLines = 1, Align = UnitPoint.Center }));
}

public sealed record Breadcrumb(Seq<Key> Path, Func<Key, View> Face, Func<Key, IO<Unit>> Pressed) {
    private static readonly View s_separator = new View.Box { Role = StyleRole.Chevron, Align = UnitPoint.Center };

    public View Drawn
        => new View.Choice(PhysicalAxis.Horizontal, toSeq(Range(0, int.Max(1, Path.Count - 1))).Map(hidden => (View)new View.Flex(PhysicalAxis.Horizontal,
            Path.Take(1).Map(Segment) + Tabs.Overflow(Path.Choose((index, key) => index > 0 && index <= hidden ? Some(key) : None).Strict(),
                keys => new Part.Choice(keys, None, edit => edit.Value.Filter(_ => edit.Phase == EditPhase.Commit).Map(Pressed).IfNone(unitIO)),
                key => [Face(key) with { Width = Sizing.Grow.Unit }]).Bind(static menu => Seq(menu, s_separator)) + Path.Skip(1 + hidden).Map(Segment)))) {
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
