using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;

namespace Rasm.Presentation.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Tabs(Seq<Key> Keys, Func<Key, Item<Key>> Face, Bound<Key> Chosen) : View.Component {

    // --- [STATE]

    public Func<Key, bool> Enabled { get; init; } = static _ => true;
    public Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<Key, IO<Unit>>> Activated { get; init; }
    public Option<Func<Key, View>> Content { get; init; }
    public Option<Bound<Seq<Key>>> Order { get; init; }
    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;
    public PhysicalAxis Axis { get; init; } = PhysicalAxis.Horizontal;

    // --- [DRAWING]

    public override View Drawn(Context context) {
        HashMap<Key, Item<Key>> faces = toHashMap(Keys.Map(key => (key, Face(key))));
        Seq<Key> enabled = Keys.Filter(Enabled).Strict();
        HashSet<Key> selectable = toHashSet(enabled);
        Option<Key> active = Chosen.Value.Filter(faces.ContainsKey);
        Key panel = new Key.Named(nameof(StyleRole.Panel)).Under(Chosen.Key);
        Part.Choose choice = new(enabled, Chosen.Focused(static key => Some<Selection>(new Selection.One(Some(key))),
            (_, chosen) => chosen.Lead.ToFin(Fault.Of(PresentationReason.Missing, Chosen.Key)))) {
            Pinned = toHashSet(Keys.Filter(key => faces[key].Pinned)),
            Hovered = Hovered,
            Activated = Activated,
            Order = Order.Filter(_ => enabled.Count == Keys.Count),
            Ordered = Ordered,
            Removable = Removable,
        };
        View tabs = (faces.Values.Any(static face => face.Icon.IsSome)
            ? new Fitted(Tablist(Faced, items => new Flex(Axis, items) { Gap = Gap.Row }), Tablist(Iconic, Overflowed))
            : Tablist(Faced, Overflowed)).Stretched(Axis);
        return (from content in Content
                from key in active
                select new Flex(Axis.Cross, tabs, new Layers(content(key).Grown()) {
                    Key = panel,
                    Spoken = Accessible.Derived with { Role = AccessRole.Group, LabelledBy = Some(key) },
                }.Grown()) { Gap = Gap.Row }.Grown()).IfNone(tabs);

        View Tablist(Func<Item<Key>, View> draw, Func<Seq<View>, View> container)
            => choice.Drawn(member => container(Keys.Map((key, index) => member(Tab(key, index, faces[key], draw), key)))) with {
                Style = new(StyleRole.TabList),
                Spoken = Accessible.Derived with {
                    Role = AccessRole.TabList,
                    Orientation = Axis,
                    Relations = active.Map(static key => new AccessRelations { ActiveDescendant = Some(key) }),
                },
            };

        View Overflowed(Seq<View> items)
            => new Overflowing(Axis, items, hidden => Overflow(hidden, choice with { Keys = hidden.Filter(selectable.Contains) }, key => Faced(faces[key]))) {
                Kept = toHashSet((active || Keys.Head).ToSeq()),
            };

        Flex Tab(Key key, int index, Item<Key> face, Func<Item<Key>, View> draw) {
            bool selected = active == Some(key);
            return new(PhysicalAxis.Horizontal, draw(face).Cons(Order.Filter(order => Removable && order.Settable && selectable.Contains(key) && !face.Pinned)
                .Map(order => Form.Dismiss(order.Edited(new Edit<Seq<Key>>(EditPhase.Commit, held => held.Filter(item => item != key)) { Value = Keys })) with {
                    Key = new Key.Named("Close").Under(key),
                }).ToSeq())) {
                Style = new(StyleRole.Tab),
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Tab,
                    Label = face.Name,
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = Keys.Count, Selected = selected },
                    Relations = Content.IsSome && selected ? Some(new AccessRelations { Controls = Some(panel) }) : None,
                },
            };
        }
    }

    // --- [FACES]

    internal static View Faced(Item<Key> face)
        => new Flex(PhysicalAxis.Horizontal,
            face.Icon.Map<View>(static icon => new Glyph(icon)).ToSeq()
            + face.Section.Map<View>(static section => new Text(section) { Role = TypeRole.Note }).ToSeq()
            + Seq<View>(new Text(face.Name) { Role = TypeRole.Label, MaxLines = 1 })
            + Marked(face)
            + face.Note.Map<View>(static note => new Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()) {
            Align = UnitPoint.Center,
        };

    private static Flex Iconic(Item<Key> face)
        => new(PhysicalAxis.Horizontal, face.Icon.Map<View>(static icon => new Glyph(icon)).IfNone(() => new Text(face.Name) { Role = TypeRole.Label }).Cons(Marked(face))) {
            Align = UnitPoint.Center,
            Spoken = Accessible.Derived with { Label = face.Name },
        };

    private static Seq<View> Marked(Item<Key> face) => face.Progress.Map<View>(static progress => new ProgressIndicator(progress) { Form = ControlForm.Gauge }).ToSeq();

    internal static View Overflow(Seq<Key> hidden, Part.Choose choose, Func<Key, View> row)
        => Overflow(() => choose.Drawn(member =>
            new Flex(PhysicalAxis.Vertical, hidden.Map(key => member(row(key) with { Spoken = Accessible.Derived with { Role = AccessRole.MenuItem } }, key))) {
                Style = new(StyleRole.Menu),
                Spoken = Accessible.Derived with { Role = AccessRole.Menu },
            }));

    internal static Opening Overflow(Func<View> menu)
        => new(Form.Glyphed(new Layers { Style = new(StyleRole.Overflow) }) with {
            Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton },
        }, new Lazy<View>(menu)) { Key = Editing.Key.Slot.Overflow };
}

public sealed record Step(Key Key, string Title, View Content) {
    public Fin<Unit> Valid { get; init; } = unit;
    public Option<string> Summary { get; init; }
}

public sealed record Steps(Seq<Step> Pages, Bound<Key> Current, IO<Unit> Finished) : View.Component {
    public Option<IO<Unit>> Cancelled { get; init; }

    public override View Drawn(Context context) {
        HashMap<Key, (Step Page, int Index)> pages = toHashMap(Pages.Map(static (page, index) => (page.Key, (page, index))));
        int reach = Pages.TakeWhile(static page => page.Valid.IsSucc).Count;
        return Current.Value.Bind(pages.Find).Match<View>(
            Some: held => new Flex(PhysicalAxis.Vertical,
                new Tabs(Pages.Map(static page => page.Key), key => Marked(pages[key], held.Index), Current) {
                    Enabled = key => pages[key].Index <= reach,
                    Content = Some<Func<Key, View>>(key => pages[key].Page.Content),
                },
                Footer(held.Page, held.Index)) { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
            None: () => new Text(Fault.Of(PresentationReason.Missing, Current.Value.Map(static key => key.Identifier).IfNone(nameof(Step))).Message) {
                Role = TypeRole.Note,
                Style = Look.None with { States = [StyleState.Refused] },
            });

        Item<Key> Marked((Step Page, int Index) held, int at)
            => held.Index < at && held.Page.Valid.IsSucc
                ? new Item<Key>(held.Page.Title) { Note = held.Page.Summary, Progress = new Progress.Done() }
                : new Item<Key>(held.Page.Title) { Section = (held.Index + 1).ToString(context.Format.Culture) };

        Flex Footer(Step page, int at) {
            Option<Step> next = Pages.At(at + 1);
            Fin<Unit> valid = next.IsSome ? page.Valid : Pages.Traverse(static step => step.Valid).As().Map(static _ => unit);
            return new(PhysicalAxis.Horizontal, [
                .. Cancelled.Map(cancel => Button("Cancel", cancel)).ToSeq(),
                .. Pages.Take(at).Last.Map(prior => Button("Back", Current.Write(EditPhase.Commit, prior.Key))).ToSeq(),
                Button(next.IsSome ? "Next" : "Done", next.Map(step => Current.Write(EditPhase.Commit, step.Key)).IfNone(Finished),
                    [StyleState.Primary], valid.Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error))),
            ]) {
                Align = UnitPoint.Trailing,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            };
        }

        Layers Button(string word, IO<Unit> run, HashSet<StyleState> states = default, Option<Error> refusal = default)
            => new(new Text(Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, word)) { VerticalAlignment = Fraction.Half }) {
                Key = new Key.Named(word).Under(Current.Key),
                Style = new(StyleRole.Button) { States = refusal.IsSome ? states.TryAdd(StyleState.Disabled) : states },
                Behavior = Behavior.None with {
                    Part = refusal.IsSome ? None : new Part.Press(_ => run),
                    Help = refusal.Map<View>(static reason => new Text(reason.Message) { Role = TypeRole.Note }),
                },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Button,
                    Help = refusal.Map(static reason => reason.Message),
                    Validation = refusal.Map(static reason => new AccessValidation(Invalid: true) { Message = reason.Message }),
                },
            };
    }
}

public sealed record Breadcrumbs(Seq<Key> Path, Func<Key, Item<Key>> Face, Func<Key, IO<Unit>> Pressed) : View.Component {
    private static readonly View s_separator = new Layers { Style = new(StyleRole.Chevron) };

    public override View Drawn(Context context)
        => new Overflowing(PhysicalAxis.Horizontal, Path.Map(Segment), hidden => new Flex(PhysicalAxis.Horizontal,
            Tabs.Overflow(hidden, new Part.Choose(hidden), key => Tabs.Faced(Face(key)) with {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Behavior = Behavior.None with { Part = new Part.Press(_ => Pressed(key)) },
            }),
            s_separator)) {
            From = CollapseEnd.Start,
            Kept = toHashSet(Seq(Path.Head, Path.Last).Somes()),
            Style = Look.None with { States = [StyleState.Borderless] },
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = PhysicalAxis.Horizontal },
        };

    private View Segment(Key key, int index) {
        bool current = index + 1 == Path.Count;
        Item<Key> face = Face(key);
        return new Flex(PhysicalAxis.Horizontal,
            Seq(Tabs.Faced(face) with {
                Key = new Key.Named("Crumb").Under(key),
                Style = new(StyleRole.Button) { States = current ? [StyleState.Chosen] : [] },
                Behavior = Behavior.None with { Part = new Part.Press(_ => Pressed(key)) },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Button,
                    Label = face.Name,
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = Path.Count, Selected = current },
                },
            })
            + (current ? [] : Seq(s_separator))) {
            Key = key,
        };
    }
}

public sealed record Split(PhysicalAxis Along, Seq<View> Panes, Bound<Seq<Factor>> Weights) : View.Component {
    public float MinShare { get; init; } = 0.05f;

    public override View Drawn(Context context) {
        Seq<Factor> weights = Weights.Value.Filter(held => held.Count == Panes.Count).IfNone(() => Panes.Map(static _ => Factor.Unit));
        TrackPartition partition = TrackPartition.FromWidths(weights.Map(static weight => (float)weight));
        View panes = new Flex(Along, Panes.Zip(partition.Widths, Sized).Intersperse(Divider(Along)).Strict()) { Gap = Gap.Row }.Grown();
        return Panes.Count > 1
            ? new Part.Drag<Seq<Factor>>(Weights with { Value = weights }, Grips.Divisions(Along, MinShare)) {
                Face = (_, _) => new Layers {
                    Style = new(StyleRole.Grip),
                    Spoken = Accessible.Derived with { Role = AccessRole.Separator, Orientation = Along.Cross },
                }.Stretched(Along.Cross),
            }.Drawn(new PlotPlane.Track(Along, new Axis.Linear(Along.Map(horizontal: AxisRange.Unit, vertical: new AxisRange(1f, 0f)))), panes)
            : panes;

        View Sized(View pane, float width) {
            Sizing.Share share = new(Fraction.Clamped(width));
            return pane with { BoxSizing = Along.Map(horizontal: pane.BoxSizing with { Width = share }, vertical: pane.BoxSizing with { Height = share }) };
        }
    }
}
