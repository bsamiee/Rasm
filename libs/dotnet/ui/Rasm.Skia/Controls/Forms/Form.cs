using System.Globalization;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Sequences;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Forms;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Form<TState>(Snapshot<TState> State, params Seq<Group<TState>> Groups) : View.Component where TState : notnull {
    public required SessionLayout Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => unitIO;
    internal Option<Arrangement> Results { get; init; }
    public Search Filter { get; init; } = Search.Everything;
    public Option<Key> Labels { get; init; }
    public Arrangement Arrangement { get; init; } = new Arrangement.Form();
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;
    internal HashSet<Type> Within { get; init; } = [typeof(TState)];

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Option<Key> shared = Labels || Key;
        Tracks columns = new(
            shared.Bind(Layout.Sized.Find).Bind(static width => Metric.Points.Validated(width).ToOption()).Match(
                Some: static width => new Sizing.Fixed(width),
                None: () => Sizing.Content with { Limits = new Limits(None, Some<Metric>(new Metric.Points(context.Width * (float)context.Theme.Theme.Metrics.Label))) }),
            Sizing.Fill) { Shared = shared };
        Seq<Group<TState>> groups = Groups.Filter(Shown).Strict();
        Seq<Field<TState>> pinned = groups.Bind(Pinned).Strict();
        View body = new Flex(PhysicalAxis.Vertical,
            (pinned.IsEmpty ? [] : Seq<View>(Pinning(pinned, columns, context)))
            + Arranged(groups.Map((group, index) => (Group: group, Key: group.Key.IfNone(() => new Key.Position((uint)index))))
                .Choose(held => Section(held.Group, held.Key, columns, context)
                    .Map(section => (held.Key, Name: held.Group.Name.IfNone(held.Key.Identifier), Section: section))).Strict())) {
            Gap = Gap.Group,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        return shared.Map(key => Gripped(key, body, context)).IfNone(body);
    }

    private Seq<View> Arranged(Seq<(Key Key, string Name, View Section)> sections)
        => Arrangement switch {
            Arrangement.Line => [new Flex(PhysicalAxis.Horizontal, sections.Map(held => held.Section with {
                BoxSizing = held.Section.BoxSizing with { Width = new Sizing.Share(Fraction.Clamped(1f / sections.Count)) },
            })) { Gap = Gap.Group }],
            Arrangement.Tabs => [Tabbed(sections)],
            Arrangement.Form or Arrangement.Icons or Arrangement.List or Arrangement.Outline or Arrangement.Table
                or Arrangement.Frames or Arrangement.Gallery or Arrangement.Sheets or Arrangement.Sentence
                => sections.Map(static held => held.Section),
        };

    private Tabs Tabbed(Seq<(Key Key, string Name, View Section)> sections) {
        Seq<Key> keys = sections.Map(static section => section.Key).Strict();
        HashMap<Key, (string Name, View Section)> tabs = toHashMap(sections.Map(static section => (section.Key, (section.Name, section.Section))));
        Option<Key> current = keys.Find(Layout.Unfolded.Contains) || keys.Head;
        Bound<Key> chosen = new(new Key.Named(nameof(Arrangement)), nameof(Arrangement), current, edit => IO.lift(() => edit.From(current))
            .Bind(key => Relaid(layout => layout with { Unfolded = layout.Unfolded.Except(keys).TryAdd(key) }))) {
            Settable = true,
        };
        return new(keys, key => new Item<Key>(tabs[key].Name), chosen) {
            Content = Some<Func<Key, View>>(key => tabs[key].Section),
        };
    }

    private Flex Pinning(Seq<Field<TState>> pinned, Tracks columns, Context context)
        => new(PhysicalAxis.Vertical,
            new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Pin) { States = [StyleState.Chosen] } }) { Style = new(StyleRole.Header) },
            Laid(pinned.Bind(field => Cells(field, columns, context)), columns)) {
            Key = new Key.Named(nameof(SessionLayout.Pinned)),
        };

    private Option<View> Section(Group<TState> group, Key key, Tracks columns, Context context) {
        CultureInfo culture = context.Format.Culture;
        bool open = !group.Folded || Layout.Unfolded.Contains(key) || !Filter.Terms.IsEmpty;
        bool named = Hits(group, context);
        Form<TState> kept = named ? this with { Filter = Search.Everything } : this;
        Arrangement arrangement = group.Arrangement.IfNone(Arrangement);
        Seq<(int Index, Row<TState> Row, Seq<Seq<View>> Cells)> rows = group.Rows.Map((row, index) => (Index: index, Row: row, Cells: Shown(row)
                ? kept.Cells(row, new Key.Position((uint)index), columns, context) : Seq<Seq<View>>()))
            .Filter(static held => !held.Cells.IsEmpty).Strict();
        Seq<View> title = group.Name.Map(name => (View)new Text(Filter.Marked(name, culture)) {
            Role = group.Folded || arrangement is Arrangement.Gallery ? TypeRole.Heading : TypeRole.Title,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        }).ToSeq()
            + group.On.Map(on => Form.Control(on, State)).ToSeq()
            + (group.Actions.IsEmpty ? [] : Seq<View>(Strip<TState>.Horizontal(group.Actions, State)))
            + (group.Folded ? Seq(Disclosure(open, key)) : []);
        Seq<Seq<View>> cells = rows.Bind(static row => row.Cells);
        View content = arrangement switch {
            Arrangement.Sentence sentence => Sentence(group, sentence, rows, context),
            Arrangement.Frames => Framed(rows),
            Arrangement.Line when group.Arrangement.IsSome => new Flex(PhysicalAxis.Horizontal, rows.Map(row => (View)new Flex(PhysicalAxis.Vertical, row.Cells.Bind(identity)) {
                BoxSizing = BoxSizing.Content with { Width = new Sizing.Share(Fraction.Clamped(1f / rows.Count)) },
            })) { Gap = Gap.Row },
            Arrangement.Form or Arrangement.Line or Arrangement.Icons or Arrangement.List or Arrangement.Outline
                or Arrangement.Table or Arrangement.Sheets or Arrangement.Gallery or Arrangement.Tabs
                => (rows.Exists(static row => row.Row.Arrangement.Exists(static layout => layout is Arrangement.Frames)),
                    rows.Exists(static row => row.Row is Field<TState> { Steps.IsSome: true })) switch {
                        (true, _) => Framed(rows),
                        (false, true) => new Grid(columns, cells).Stretched(PhysicalAxis.Horizontal),
                        (false, false) => Laid(cells, columns),
                    },
        };
        return rows.IsEmpty && !Filter.Terms.IsEmpty && !named
            ? None
            : Some<View>(new Flex(PhysicalAxis.Vertical,
                (title.IsEmpty ? [] : Seq<View>(new Flex(PhysicalAxis.Horizontal, title) { Align = UnitPoint.Center })) + (open ? Seq(content) : [])) {
                Key = key,
                Gap = Gap.Row,
                Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = group.Name, Help = group.Help, Expanded = group.Folded ? Some(open) : None },
            });
    }

    private Seq<Seq<View>> Cells(Row<TState> row, Key fallback, Tracks columns, Context context) {
        return row switch {
            Field<TState> field => Cells(field, columns, context),
            Command<TState> command => Span((Hits(command, context) ? Some(Search.Everything) : command.Arrangement.Map(_ => Filter))
                .Map(find => command.Read(new Commands(this, find)))),
            Display<TState> display => Hits(display, context) ? Span(State.Targets.Head.Bind(state => display.View(state, None))) : [],
            Group<TState> group => Span(Section(group, group.Key.IfNone(fallback), columns, context)),
        };

        Seq<Seq<View>> Span(Option<View> content) => content.Map(view => Seq(Spanned(view, columns))).ToSeq();
    }

    private Seq<Seq<View>> Cells(Field<TState> field, Tracks columns, Context context) {
        CultureInfo culture = context.Format.Culture;
        Key key = field.Property.Key;
        string name = field.Name.IfNone(field.Property.Name);
        bool matches = Hits(field, context);
        Option<Error> refusal = State.Refused.Find(key);
        View read = field.Read(new FieldControls<TState>(State) {
            Layout = Layout, Relaid = Relaid, Pictures = Pictures,
            Within = Within, Results = Results, Labels = columns.Shared, Find = matches ? Search.Everything : Filter,
        });
        View control = read is Form<TState> nested ? nested with { Filter = Filter, Labels = columns.Shared } : read;
        Option<(Group<TState> Group, bool Open)> folded = field.Folded.Map(group => (group, Layout.Unfolded.Contains(key) || !Filter.Terms.IsEmpty));
        View pinnable = control with {
            Behavior = control.Behavior with {
                Menu = control.Behavior.Menu + Strip<TState>.Listed(field.Actions, State)
                    + Seq<Command<Unit>>(Row.Run<Unit>(nameof(SessionLayout.Pinned), _ => Relaid(layout => layout with { Pinned = layout.Pinned.SymmetricExcept([key]) })) with {
                        Key = new Key.Named("Pin").Under(key),
                    }),
            },
        };
        bool scrubs = field.Form.Exists(static form => form == ControlForm.Scrub);
        View held = Quieted(scrubs && pinnable is Grid grid ? grid with { Columns = grid.Columns with { Shared = columns.Shared } } : pinnable, key);
        Key label = key.Caption();
        View caption = Quieted(refusal.Match(
            Some: static error => new Text(error.Message) { Style = new(StyleRole.Caption) { States = [StyleState.Refused] } },
            None: () => new Text(Filter.Marked(name, culture))) with {
            Key = label,
            Role = TypeRole.Label,
            MaxLines = 1,
            Behavior = Behavior.None with { Help = (field.Help || field.Property.Help).Map(static help => (View)new Text(help) { Role = TypeRole.Note }) },
        }, key);
        Seq<View> tools = folded.Map(more => {
            View chevron = Disclosure(more.Open, key);
            return more.Open || more.Group.Rows.Exists(Holds) ? chevron.WithState(StyleState.Changed) : chevron;
        }).ToSeq()
            + field.Action.Filter(action => Shown(action.Command)).Map(action => {
                View button = Form.Button(action.Command, State);
                return State.Targets.Exists(action.Active) ? button.WithState(StyleState.Chosen) : new Layers(button) { Style = new(StyleRole.Actions) };
            }).ToSeq();
        bool wide = scrubs || (Results || field.Arrangement).Exists(static arrangement =>
            arrangement is Arrangement.List or Arrangement.Frames or Arrangement.Gallery or Arrangement.Sheets);
        View named = held.LabelledBy(label);
        Seq<View> line = (tools.IsEmpty, wide) switch {
            (true, true) => [Spanned(held, columns)],
            (true, false) => [caption, named],
            (false, _) => [Spanned(new Flex(PhysicalAxis.Horizontal,
                Seq(wide ? held.Stretched(PhysicalAxis.Horizontal) : new Grid(columns, Seq(caption, named)).Stretched(PhysicalAxis.Horizontal)) + tools) {
                Key = key,
                Style = new(StyleRole.FieldRow),
                Align = UnitPoint.Center,
            }, columns)],
        };
        Seq<Seq<View>> note = refusal.Filter(_ => wide).Map(error => Seq(Spanned(new Text(error.Message) {
            Key = new Key.Named("Error").Under(key),
            Role = TypeRole.Note,
            Style = new(StyleRole.Caption) { States = [StyleState.Refused] },
            Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Polite },
        }, columns))).ToSeq();
        return matches || Filter.Matches(name, culture) || field.Arrangement.IsSome || (Results.IsSome && field.Property.Shape is StateShape.Sequence or StateShape.Choice)
            || control.Spoken.Value.Exists(value => Filter.Matches(value.Spoken(context.Format), culture))
            ? Seq(line) + note + folded.Filter(static more => more.Open).ToSeq()
                .Bind(more => more.Group.Rows.Filter(Shown).Map((row, index) => (this with { Filter = Search.Everything })
                    .Cells(row, new Key.Position((uint)index), columns, context)).Bind(identity))
            : [];
    }

    private View Gripped(Key key, View body, Context context) {
        float minLabel = float.Min(context.Width * 0.15f, context.Theme.Control * 2f);
        float maxLabel = float.Max(minLabel + 1f, context.Width * 0.7f);
        float rest = float.Clamp(context.Width * (float)context.Theme.Theme.Metrics.Label, minLabel, maxLabel);
        return (from range in AxisRange.Validated(minLabel, maxLabel).ToOption()
                let plane = new PlotPlane.Track(PhysicalAxis.Horizontal, new Axis.Linear(range))
                let current = Layout.Sized.Find(key).IfNone(rest)
                select Form.Resizer(Form.Sized(key, Layout, Relaid), key, nameof(Labels), current, Some(rest), plane).Drawn(plane, body)).IfNone(body);
    }

    // --- [ROWS]

    private View Disclosure(bool open, Key key)
        => DisclosureState.Of(open).Drawn(Some(Relaid(layout => layout with { Unfolded = layout.Unfolded.SymmetricExcept([key]) })), key);

    private bool Holds(Row<TState> row)
        => row switch {
            Field<TState> field => field.Property.In(State).IsConfigured,
            Group<TState> group => group.Rows.Exists(Holds),
            Command<TState> or Display<TState> => false,
        };

    private bool Shown(Row<TState> row) => State.Targets.ForAll(row.Shown);

    private bool Hits(Row<TState> row, Context context) => Filter.Terms.IsEmpty || (row.Name.ToSeq() + row.Help.ToSeq() + row.Terms).Exists(term => Filter.Matches(term, context.Format.Culture));

    private Seq<Field<TState>> Pinned(Row<TState> row)
        => row switch {
            Field<TState> field when Layout.Pinned.Contains(field.Property.Key) => [field],
            Group<TState> group => group.Rows.Filter(Shown).Bind(Pinned),
            Field<TState> or Command<TState> or Display<TState> => [],
        };

    private View Quieted(View view, Key key) => State.Held.Exists(held => held != key) ? view.WithState(StyleState.Muted) : view;

    private static View Spanned(View view, Tracks columns) => view with { BoxSizing = view.BoxSizing with { Span = new CellSpan(columns.Sizes.Count, 1) } };

    private static View Laid(Seq<Seq<View>> rows, Tracks columns) {
        Seq<Seq<View>> cells = rows.Strict();
        View grid = new Grid(columns, cells).Stretched(PhysicalAxis.Horizontal);
        return cells.ForAll(static row => row.Count is 1) ? grid : new Fitted(grid,
            new Flex(PhysicalAxis.Vertical, cells.Bind(static row => row.Map(static cell => cell with { BoxSizing = cell.BoxSizing with { Span = None } }))) { Gap = Gap.Row });
    }

    private static Flex Framed(Seq<(int Index, Row<TState> Row, Seq<Seq<View>> Cells)> rows) {
        Seq<(View Face, bool Frames)> controls = rows.Choose(static row => row.Cells.Head.Bind(static cells => cells.Last)
            .Map(view => (Face: view with { BoxSizing = view.BoxSizing with { Span = None } },
                Frames: row.Row.Arrangement.Exists(static layout => layout is Arrangement.Frames)))).Strict();
        (Seq<(View Face, bool Frames)> tracks, Seq<(View Face, bool Frames)> strip) = controls.Partition(static held => held.Face is ITimelineView);
        return new Flex(PhysicalAxis.Vertical, Seq<View>(new Flex(PhysicalAxis.Horizontal, strip.Map(held => held.Face with {
            BoxSizing = held.Face.BoxSizing with { Width = held.Frames ? Sizing.Fill : Sizing.Content },
        })) { Align = UnitPoint.Center }) + tracks.Map(static held => held.Face));
    }

    private Flex Sentence(Group<TState> group, Arrangement.Sentence sentence, Seq<(int Index, Row<TState> Row, Seq<Seq<View>> Cells)> rows, Context context) {
        CultureInfo culture = context.Format.Culture;
        string separator = sentence.Separator.IfNone(" ");
        Option<string> end = sentence.End.Filter(static text => text.Length > 0);
        Seq<(string Name, string Token)> slots = group.Rows.Map(static (row, index) => {
            string position = index.ToString(CultureInfo.InvariantCulture);
            return (row.Key.Map(static key => key.Identifier).IfNone(position), $"\uFFFC{position}\uFFFC");
        }).Strict();
        HashMap<string, View> visible = toHashMap(rows.Choose(row =>
            from cells in row.Cells.Head
            from control in cells.Last
            select (slots[row.Index].Token, control.WithState(StyleState.Borderless) with { BoxSizing = BoxSizing.Content })));
        string phrase = group.Template.Map(template => Messages.Of(typeof(TState).Assembly).Write(culture, template,
            State.Targets.Head.Map(group.Args).IfNone([]) + slots.Map(static slot => (slot.Name, Value: (MessageValue)slot.Token))))
            .IfNone(() => end.Fold(string.Join(separator, slots.Map(static slot => slot.Token)), static (text, suffix) => text + suffix));
        string body = end.Filter(suffix => phrase.EndsWith(suffix, StringComparison.Ordinal)).Map(suffix => phrase[..^suffix.Length]).IfNone(phrase);
        Seq<string> clauses = separator.Length > 0 ? toSeq(body.Split(separator, StringSplitOptions.None)) : [body];
        Seq<string> hidden = slots.Map(static slot => slot.Token).Filter(token => !visible.ContainsKey(token)).Strict();
        Seq<string> kept = clauses.Filter(clause => !hidden.Exists(token => clause.Contains(token, StringComparison.Ordinal))).Strict();
        Option<string> prose = kept.IsEmpty ? None : Some(end.Fold(string.Join(separator, kept), static (text, suffix) => text + suffix));
        Look look = new(StyleRole.Sentence) {
            Rules = new([(StyleRole.Sentence, new ViewStyle { Type = sentence.Role, Lengths = [(StyleLength.Gap, new Metric.Points(0f))] })]),
        };
        Seq<string> slices = prose.Match(
            Some: text => {
                Seq<int> boundaries = context.Theme.Host.Shaping.LineBreaks(text, culture).Filter(at => at is 0 || at == text.Length
                    || (text[at - 1] != '\uFFFC' && text[at] != '\uFFFC' && !char.IsPunctuation(text, at))
                    || char.IsWhiteSpace(text, at - 1)).Strict();
                return boundaries.Zip(boundaries.Tail, (start, finish) => text[start..finish]);
            },
            None: static () => []);
        Seq<View> words = slices.Map(slice => {
            Seq<View> pieces = toSeq(slice.Split('\uFFFC')).Map((piece, index) => (int.IsOddInteger(index), piece) switch {
                (true, _) => visible.Find($"\uFFFC{piece}\uFFFC"),
                (false, { Length: > 0 }) => Some<View>(new Text(piece) { Role = sentence.Role || Some(TypeRole.Prose) }),
                (false, _) => None,
            }).Somes().Strict();
            return pieces is [var word] ? word : new Flex(PhysicalAxis.Horizontal, pieces) { Style = look, Baseline = Baseline.First };
        });
        return new Flex(PhysicalAxis.Horizontal, words) { Wraps = true, Baseline = Baseline.First, Style = look };
    }

    private sealed record Commands(Form<TState> Owner, Search Find) : CommandReader<TState, View> {
        public override View Read(Update<TState> change) => Button(change);

        public override View Read(Operation<TState> effect) => Button(effect);

        public override View Read<T>(Offer<TState, T> offer)
            => (from head in Owner.State.Targets.Head
                from layout in Owner.Results || offer.Arrangement
                select (View)Offered(offer, head, layout)).IfNone(() => Button(offer));

        private Strip<TState> Button(Command<TState> command) => Strip<TState>.Horizontal([command], Owner.State);

        private CollectionView<T> Offered<T>(Offer<TState, T> offer, TState head, Arrangement layout) where T : notnull {
            Key key = offer.Key.IfNone(Editing.Key.Slot.Handle);
            string name = offer.Name.IfNone(key.Identifier);
            Property<TState, Unit> member = new(key, name, static _ => None);
            Seq<T> values = offer.Offered(head).Strict();
            HashMap<T, Key> keys = toHashMap(values.Map((item, index) => (item, new Key.Ordinal((uint)index).Under(key))));
            HashMap<Key, T> items = toHashMap(values.Map(item => (keys[item], item)));
            Selection current = new Selection.One(None);
            IO<Unit> Apply(EditPhase phase, Option<T> item) => Owner.State.Edited(member, new Edit<TState>(phase, state => item.Match(Some: value => offer.Apply(state, value), None: () => state)));
            return new CollectionView<T>(Bound.ReadOnly(key, name, values), par(offer.Face, head), item => keys[item]) {
                Key = key,
                Arrangement = layout,
                Find = Find,
                Pictures = Owner.Pictures,
                Layout = Owner.Layout,
                Relaid = Owner.Relaid,
                Ordered = false,
                Removable = false,
                Chosen = Some(new Bound<Selection>(key, name, Some(current), edit => IO.lift(() => edit.Change(current))
                    .Bind(next => Apply(edit.Phase, next.Lead.Bind(items.Find)))) { Settable = true }),
                Hovered = Some<Func<Option<T>, IO<Unit>>>(item => Apply(item.IsSome ? EditPhase.Preview : EditPhase.Cancel, item)),
            };
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Form {
    internal static View Control<TState>(Field<TState> field, Snapshot<TState> state) where TState : notnull => field.Read(new FieldControls<TState>(state));

    public static View Button<TState>(Row<TState> row, Snapshot<TState> state) where TState : notnull => Button(row, state, None);

    internal static View Button<TState>(Row<TState> row, Snapshot<TState> state, Option<bool> iconOnly) where TState : notnull
        => Described(row, iconOnly, row switch {
            Field<TState, bool> flag => Flagged(flag, flag.Member.In(state), iconOnly),
            Field<TState> field => Control(field, state),
            Command<TState> command => Strip<TState>.Offering(command, state).Fold<View>(Pressing(command, Strip<TState>.Ran(command, state), iconOnly),
                (face, offered) => new View.Opening(face, new Lazy<View>(() => new Menu<TState>(offered, state)))),
            Display<TState> display => state.Targets.Head.Bind(target => display.View(target, None)).IfNone(() => new View.Layers()),
            Group<TState> group => Divided(group, state, iconOnly),
        }) with {
            Key = row.Key || row.Name.Map(static name => (Key)new Key.Named(name)),
        };

    internal static Bound<HashMap<Key, float>> Sized(Key key, SessionLayout layout, Func<Func<SessionLayout, SessionLayout>, IO<Unit>> relaid)
        => new(key, nameof(SessionLayout.Sized), Some(layout.Sized), edit => IO.lift(() => edit.Change(layout.Sized)).Bind(sized => relaid(held => held with { Sized = sized }))) {
            Settable = true,
        };

    internal static Part.Drag<float> Resizer(Bound<HashMap<Key, float>> sized, Key key, string name, float length, Option<float> rest, PlotPlane.Track plane) {
        Axis axis = plane.Axis;
        Option<float> current = axis.Constrained(length);
        Bound<float> width = sized.Focused(_ => current, (lengths, next) => lengths.AddOrUpdate(key, axis.Constrained(next))) with {
            Key = key,
            Name = name,
            Value = current,
            Default = rest.Map(axis.Constrained),
        };
        return new(width, Grips.Along(plane, Lens.identity<float>()) with {
            Incremented = Some<Func<float, Key, int, Gear, Option<float>>>((held, _, steps, gear) => axis.Constrained(held + steps * (float)gear.Factor * 8f)),
        }) {
            Ground = None,
            Gearing = Some(1f),
        };
    }

    internal static View Dismiss(IO<Unit> remove)
        => new View.Layers {
            Style = new(StyleRole.Dismiss),
            Behavior = Behavior.None with { Part = new Part.Press(_ => remove) { Delete = remove } },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    internal static View Arrow(int sign, Part.Press press)
        => new View.Layers {
            Style = new(StyleRole.Chevron) { Transform = sign < 0 ? Some(SKMatrix.CreateScale(-1f, 1f)) : None },
            Behavior = Behavior.None with { Part = press },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    // --- [BUTTONS]

    private static View Described<TState>(Row<TState> row, Option<bool> iconOnly, View control) where TState : notnull {
        Option<string> tip = iconOnly.Exists(identity) ? row.Help || row.Name : row.Help;
        return control with {
            Spoken = control.Spoken.Combine(Accessible.Derived with { Label = row.Name, Help = row.Help, Shortcut = row.Keys }),
            Behavior = control.Behavior with { Help = control.Behavior.Help || Helped(tip, row.Keys) },
        };
    }

    private static Toggle Flagged<TState>(Field<TState, bool> flag, Bound<bool> bound, Option<bool> iconOnly) where TState : notnull
        => new(bound with { Settable = bound.Settable && bound.Refused.IsNone }) {
            Form = flag.Form.Exists(static form => form == ControlForm.Momentary) ? ControlForm.Momentary : ControlForm.Button,
            Content = [Faced(flag, iconOnly)],
            Behavior = Behavior.None with { Help = bound.Refused.Bind(reason => Helped(Some(reason.Message), flag.Keys)) },
            Spoken = Accessible.Derived with {
                Help = bound.Refused.Map(static reason => reason.Message),
                Validation = bound.Refused.Map(static reason => new AccessValidation(Invalid: true) { Message = reason.Message }),
            },
        };

    private static View.Layers Pressing<TState>(Command<TState> command, Fin<Option<IO<Unit>>> ran, Option<bool> iconOnly) where TState : notnull {
        Option<Error> refusal = ran.Match(Succ: static _ => Option<Error>.None, Fail: static error => error);
        return Glyphed(Faced(command, iconOnly)) with {
            Style = new(StyleRole.Button) { States = Strip<TState>.Emphasized(command) + (refusal.IsSome ? [StyleState.Disabled] : []) },
            Behavior = Behavior.None with {
                Part = ran.ToOption().Flatten().Map<Part>(static effect => new Part.Press(_ => effect)),
                Help = refusal.Bind(reason => Helped(Some(reason.Message), command.Keys)),
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Help = refusal.Map(static reason => reason.Message),
                Validation = refusal.Map(static reason => new AccessValidation(Invalid: true) { Message = reason.Message }),
            },
        };
    }

    private static View.Opening Divided<TState>(Group<TState> group, Snapshot<TState> state, Option<bool> iconOnly) where TState : notnull {
        Lazy<View> menu = new(() => new Menu<TState>(group.Rows, state));
        return group.Rows.Choose(static Option<Command<TState>> (row) => row switch {
            Command<TState> command => Some(command),
            Field<TState> or Display<TState> or Group<TState> => None,
        }).Head.Match(
            Some: first => new View.Opening(Pressing(first, Strip<TState>.Ran(first, state), iconOnly), menu) { Trigger = new Trigger.Held() },
            None: () => new View.Opening(Glyphed(Faced(group, iconOnly)), menu));
    }

    internal static View.Layers Glyphed(View face)
        => new(face) {
            Style = new(StyleRole.Button),
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    private static View Faced<TState>(Row<TState> row, Option<bool> iconOnly) where TState : notnull {
        Seq<View> parts = row.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq()
            + row.Name.Map<View>(static name => new View.Text(name) { Role = TypeRole.Label }).ToSeq();
        View compact = parts.Head.IfNone(static () => new View.Layers());
        View full = new View.Flex(PhysicalAxis.Horizontal, parts) { Align = UnitPoint.Center };
        return iconOnly.Match(Some: only => only ? compact : full, None: () => new View.Fitted(full, compact) { Along = PhysicalAxis.Horizontal });
    }

    private static Option<View> Helped(Option<string> help, Option<Shortcut> keys)
        => help.IsSome || keys.IsSome
            ? Some<View>(new View.Flex(PhysicalAxis.Horizontal,
                help.Map(static text => (View)new View.Text(text) { Role = TypeRole.Note }).ToSeq()
                + keys.Map(static chord => (View)new View.Text(chord.Spelled) { Style = new(StyleRole.Keycap) }).ToSeq()))
            : None;
}
