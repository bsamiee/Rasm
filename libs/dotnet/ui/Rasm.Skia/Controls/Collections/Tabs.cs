using System.Globalization;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Collections;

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
        Seq<Key> keys = Keys.Distinct().Strict();
        HashMap<Key, Item<Key>> faces = Keyed.Index(keys.Map(key => (key, Face(key).In(context.Format.Culture))));
        Seq<Key> enabled = keys.Filter(Enabled).Strict();
        HashSet<Key> selectable = toHashSet(enabled);
        Option<Key> active = Chosen.Value.Filter(faces.ContainsKey);
        Key panel = new Key.Named(nameof(StyleRole.Panel)).Under(Chosen.Key);
        Part.Choose choice = new(enabled, Chosen.Focused(static key => Some<Selection>(new Selection.One(Some(key))),
            (_, chosen) => chosen.Lead.ToFin(Fault.Of(SkiaReason.Missing, Chosen.Key)))) {
            Pinned = toHashSet(enabled.Filter(key => faces[key].Pinned)),
            Hovered = Hovered,
            Activated = Activated,
            Order = Order.Map(order => order.Focused(items => Some(items.Filter(selectable.Contains)),
                (items, changed) => Keyed.Reordered(items, identity, selectable, changed))),
            Ordered = Ordered,
            Removable = Removable,
        };
        View tabs = (faces.Values.Any(static face => face.Icon.IsSome)
            ? new Fitted(Tablist(face => Faced(face), items => new Flex(Axis, items) { Gap = Gap.Row }), Tablist(face => Faced(face, compact: true), Overflowed))
            : Tablist(face => Faced(face), Overflowed)).Stretched(Axis);
        return (from content in Content
                from key in active
                select new Flex(Axis.Cross, tabs, new Layers(content(key).Grown()) {
                    Key = panel,
                    Spoken = Accessible.Derived with { Role = AccessRole.Group, LabelledBy = Some(key) },
                }.Grown()) { Gap = Gap.Row }.Grown()).IfNone(tabs);

        View Tablist(Func<Item<Key>, View> draw, Func<Seq<View>, View> container)
            => choice.Drawn(member => container(keys.Map((key, index) => member(Tab(key, index, faces[key], draw), key)))) with {
                Style = new(StyleRole.TabList),
                Spoken = Accessible.Derived with {
                    Role = AccessRole.TabList,
                    Orientation = Axis,
                    Relations = active.Map(static key => new AccessRelations { ActiveDescendant = Some(key) }),
                },
            };

        View Overflowed(Seq<View> items)
            => new Overflowing(Axis, items, hidden => Overflow(hidden, choice with { Keys = hidden.Filter(selectable.Contains) }, key => Faced(faces[key]), context.Format.Culture)) {
                Kept = toHashSet((active || keys.Head).ToSeq()),
            };

        Flex Tab(Key key, int index, Item<Key> face, Func<Item<Key>, View> draw) {
            bool selected = active == Some(key);
            return new(PhysicalAxis.Horizontal, draw(face).Cons(Order.Filter(order => Removable && order.Settable && selectable.Contains(key) && !face.Pinned)
                .Map(order => Form.Dismiss(order.Edited(new Edit<Seq<Key>>(EditPhase.Commit, held => held.Filter(item => item != key)) { Value = keys })) with {
                    Key = new Key.Named(nameof(Removable)).Under(key),
                    Spoken = Accessible.Derived with {
                        Role = AccessRole.Button,
                        Label = Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, "Item.Close", ("item", face.Name)),
                    },
                }).ToSeq())) {
                Style = new(StyleRole.Tab),
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Tab,
                    Label = face.Name,
                    Collection = new AccessSet { PositionInSet = index + 1, SetSize = keys.Count, Selected = selected },
                    Relations = Content.IsSome && selected ? Some(new AccessRelations { Controls = Some(panel) }) : None,
                },
            };
        }
    }

    // --- [FACES]

    internal static Flex Faced(Item<Key> face, bool compact = false)
        => new(PhysicalAxis.Horizontal, face.Icon.Map<View>(static icon => new Glyph(icon)).ToSeq()
            + (compact ? [] : face.Section.Map<View>(static section => new Text(section) { Role = TypeRole.Note }).ToSeq())
            + (compact && face.Icon.IsSome ? [] : Seq<View>(new Text(face.Name) { Role = TypeRole.Label, MaxLines = 1 }))
            + face.Progress.Map<View>(static progress => new ProgressIndicator(progress) { Form = ControlForm.Gauge }).ToSeq()
            + (compact ? [] : face.Note.Map<View>(static note => new Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq())) { Align = UnitPoint.Center };

    internal static View Overflow(Seq<Key> hidden, Part.Choose choose, Func<Key, View> row, CultureInfo culture)
        => Overflow(() => choose.Drawn(member =>
            new Flex(PhysicalAxis.Vertical, hidden.Map(key => {
                View face = row(key);
                return member(face with {
                    Spoken = face.Spoken with { Role = AccessRole.MenuItem },
                }, key);
            })) {
                Style = new(StyleRole.Menu),
                Spoken = Accessible.Derived with { Role = AccessRole.Menu },
            }), culture);

    internal static Opening Overflow(Func<View> menu, CultureInfo culture)
        => new(Form.Glyphed(new Layers { Style = new(StyleRole.Overflow) }) with {
            Spoken = Accessible.Derived with {
                Role = AccessRole.PopUpButton,
                Label = Messages.Of(typeof(View).Assembly).Write(culture, "More"),
            },
        }, new Lazy<View>(menu)) { Key = Editing.Key.Slot.Overflow };

    internal static View Overflow(Func<View> menu)
        => new Adaptive(context => Overflow(menu, context.Format.Culture) with { Key = None }) { Key = Editing.Key.Slot.Overflow };
}

public sealed record Step(Key Key, string Title, View Content) {
    public Fin<Unit> Valid { get; init; } = unit;
    public Option<string> Summary { get; init; }
}

public sealed record Steps(Seq<Step> Pages, Bound<Key> Current, IO<Unit> Finished) : View.Component {
    public Option<IO<Unit>> Cancelled { get; init; }

    public override View Drawn(Context context) {
        Seq<Step> sequence = toSeq(Pages.DistinctBy(static page => page.Key)).Strict();
        HashMap<Key, (Step Page, int Index)> pages = Keyed.Index(sequence.Map(static (page, index) => (page.Key, (page, index))));
        int reach = sequence.TakeWhile(static page => page.Valid.IsSucc).Count;
        return Current.Value.Bind(pages.Find).Match<View>(
            Some: held => new Flex(PhysicalAxis.Vertical,
                new Tabs(sequence.Map(static page => page.Key), key => Marked(pages[key], held.Index), Current) {
                    Enabled = key => pages[key].Index <= reach,
                    Ordered = false,
                    Removable = false,
                    Content = Some<Func<Key, View>>(key => pages[key].Page.Content),
                },
                Footer(held.Index)) { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
            None: () => new Text(Fault.Of(SkiaReason.Missing, Current.Value.Map(static key => key.Identifier).IfNone(nameof(Step))).Message) {
                Role = TypeRole.Note,
                Style = Look.None with { States = [StyleState.Refused] },
            });

        Item<Key> Marked((Step Page, int Index) held, int at)
            => held.Index < at && held.Page.Valid.IsSucc
                ? new Item<Key>(held.Page.Title) { Note = held.Page.Summary, Progress = new Progress.Done() }
                : new Item<Key>(held.Page.Title) { Section = (held.Index + 1).ToString(context.Format.Culture) };

        Flex Footer(int at) {
            Option<Step> next = sequence.At(at + 1);
            Fin<Unit> valid = sequence.Take(at + 1).Traverse(static step => step.Valid).As().Map(static _ => unit);
            return new(PhysicalAxis.Horizontal, [
                .. Cancelled.Map(cancel => Button("Cancel", cancel)).ToSeq(),
                .. at > 0 ? sequence.At(at - 1).Map(prior => Button("Back", Current.Write(EditPhase.Commit, prior.Key))).ToSeq() : [],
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
        => Path.IsEmpty ? new Layers() : new Overflowing(PhysicalAxis.Horizontal, Path.Map<View>((key, index) => Segment(key, index, context)), hidden => new Flex(PhysicalAxis.Horizontal,
            Tabs.Overflow(hidden, new Part.Choose(hidden) { Activated = Some(Pressed) }, key => Tabs.Faced(Face(key).In(context.Format.Culture)) with {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Behavior = Behavior.None with { Part = new Part.Press(_ => Pressed(key)) },
            }, context.Format.Culture),
            s_separator)) {
            From = CollapseEnd.Start,
            Kept = toHashSet(Seq(Path.Head, Path.Last).Somes()),
            Style = Look.None with { States = [StyleState.Borderless] },
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Orientation = PhysicalAxis.Horizontal },
        };

    private Flex Segment(Key key, int index, Context context) {
        bool current = index + 1 == Path.Count;
        Item<Key> face = Face(key).In(context.Format.Culture);
        return new Flex(PhysicalAxis.Horizontal,
            Seq<View>(Tabs.Faced(face) with {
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
        return Panes.Count switch {
            0 => new Layers(),
            1 => panes,
            _ => new Part.Drag<Seq<Factor>>(Weights with { Value = weights }, Grips.Divisions(Along, float.Clamp(MinShare, 0f, 1f / Panes.Count))) {
                Face = (_, _) => new Layers {
                    Style = new(StyleRole.Grip),
                    Spoken = Accessible.Derived with { Role = AccessRole.Separator, Label = Weights.Name, Orientation = Along.Cross },
                }.Stretched(Along.Cross),
            }.Drawn(new PlotPlane.Track(Along, new Axis.Linear(Along.Map(horizontal: AxisRange.Unit, vertical: new AxisRange(1f, 0f)))), panes),
        };

        View Sized(View pane, float width) {
            Sizing.Share share = new(Fraction.Clamped(width));
            return pane with { BoxSizing = Along.Map(horizontal: pane.BoxSizing with { Width = share }, vertical: pane.BoxSizing with { Height = share }) };
        }
    }
}
