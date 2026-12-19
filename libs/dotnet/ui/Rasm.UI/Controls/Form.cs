using System.Globalization;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Form<TState>(Snapshot<TState> State, params Seq<Group<TState>> Groups) : View.Component where TState : notnull {
    public required SessionLayout Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => IO.pure(unit);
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
        Seq<Field<TState>> pinned = Groups.Filter(Shown).Bind(Pinned).Strict();
        View body = new Flex(PhysicalAxis.Vertical,
            (pinned.IsEmpty ? [] : Seq<View>(Pinning(pinned, shared, columns, context)))
            + Arranged(Groups.Filter(Shown).Map((group, index) => (Group: group, Key: group.Key.IfNone(() => new Key.Position((uint)index))))
                .Choose(held => Section(held.Group, held.Key, shared, columns, context)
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
            Arrangement.Tabs => [new Tabs(sections.Map(static held => held.Key), key => new Item<Key>(sections.Find(held => held.Key == key)
                .Map(static held => held.Name).IfNone(key.Identifier)), Opened(sections.Map(static held => held.Key))) {
                Content = Some<Func<Key, View>>(key => sections.Find(held => held.Key == key).Map(static held => held.Section).IfNone(() => new Layers())),
            }],
            Arrangement.Form or Arrangement.Icons or Arrangement.List or Arrangement.Outline or Arrangement.Table
                or Arrangement.Frames or Arrangement.Gallery or Arrangement.Sheets or Arrangement.Sentence
                => sections.Map(static held => held.Section),
        };

    private Bound<Key> Opened(Seq<Key> keys) {
        Option<Key> current = keys.Find(Layout.Unfolded.Contains) || keys.Head;
        return new(new Key.Named(nameof(Arrangement)), nameof(Arrangement), current, edit => IO.lift(() => current.ToFin(Fault.Of(UIReason.Missing, keys)).Bind(edit.Change))
            .Bind(key => Relaid(layout => layout with { Unfolded = layout.Unfolded.Except(keys).TryAdd(key) }))) {
            Settable = true,
        };
    }

    private Flex Pinning(Seq<Field<TState>> pinned, Option<Key> shared, Tracks columns, Context context)
        => new(PhysicalAxis.Vertical,
            new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Pin) { States = [StyleState.Chosen] } }) { Style = new(StyleRole.Header) },
            Laid(pinned.Bind(field => Cells(field, shared, columns, context)), columns)) {
            Key = new Key.Named(nameof(SessionLayout.Pinned)),
        };

    private Option<View> Section(Group<TState> group, Key key, Option<Key> shared, Tracks columns, Context context) {
        CultureInfo culture = context.Format.Culture;
        bool open = !group.Folded || Layout.Unfolded.Contains(key) || !Filter.Terms.IsEmpty;
        bool named = Hits(group, context);
        Form<TState> kept = named ? this with { Filter = Search.Everything } : this;
        Arrangement arrangement = group.Arrangement.IfNone(Arrangement);
        Seq<(Row<TState> Row, Seq<Seq<View>> Cells)> rows = group.Rows.Map((row, index) => (Row: row, Cells: Shown(row)
                ? kept.Cells(row, new Key.Position((uint)index), shared, columns, context) : Seq<Seq<View>>()))
            .Filter(static held => !held.Cells.IsEmpty).Strict();
        Seq<View> title = group.Name.Map(name => (View)new Text(Filter.Marked(name, culture)) {
            Role = group.Folded || arrangement is Arrangement.Gallery ? TypeRole.Heading : TypeRole.Title,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        }).ToSeq()
            + group.On.Map(on => Form.Control(on, State)).ToSeq()
            + (group.Actions.IsEmpty ? [] : Seq<View>(new Strip<TState>(group.Actions.Map(static action => (Row<TState>)action), State) { Axis = PhysicalAxis.Horizontal }))
            + (group.Folded ? Seq(DisclosureState.Of(open).Drawn(Some(Relaid(layout => layout with { Unfolded = layout.Unfolded.SymmetricExcept([key]) })), key)) : []);
        Seq<Seq<View>> cells = rows.Bind(static row => row.Cells).Strict();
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

    private Seq<Seq<View>> Cells(Row<TState> row, Key fallback, Option<Key> shared, Tracks columns, Context context)
        => row switch {
            Field<TState> field => Cells(field, shared, columns, context),
            Command<TState> command => Hits(command, context) || command.Arrangement.IsSome
                ? [[Spanned(command.Read(new Commands(this, Hits(command, context) ? Search.Everything : Filter)), columns)]] : [],
            Display<TState> display => Hits(display, context)
                ? State.Targets.Head.Bind(state => display.View(state, None)).Map(view => Seq(Seq(Spanned(view, columns)))).IfNone([])
                : [],
            Group<TState> group => Section(group, group.Key.IfNone(fallback), shared, columns, context).Map(view => Seq(Seq(Spanned(view, columns)))).IfNone([]),
        };

    private Seq<Seq<View>> Cells(Field<TState> field, Option<Key> shared, Tracks columns, Context context) {
        CultureInfo culture = context.Format.Culture;
        Key key = field.Property.Key;
        string name = field.Name.IfNone(field.Property.Name);
        View read = field.Read(new FormReader<TState>(State) {
            Layout = Layout, Relaid = Relaid, Pictures = Pictures,
            Within = Within, Results = Results, Labels = shared, Find = Hits(field, context) ? Search.Everything : Filter,
        });
        View control = read is Form<TState> nested ? nested with { Filter = Filter, Labels = shared } : read;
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
        View held = Quieted(scrubs && pinnable is Grid grid ? grid with { Columns = grid.Columns with { Shared = shared } } : pinnable, key);
        Key label = key.Caption();
        View caption = Quieted(State.Refused.Find(key).Match(
            Some: static error => new Text(error.Message) { Style = new(StyleRole.Caption) { States = [StyleState.Refused] } },
            None: () => new Text(Filter.Marked(name, culture))) with {
            Key = label,
            Role = TypeRole.Label,
            MaxLines = 1,
            Behavior = Behavior.None with { Help = (field.Help || field.Property.Help).Map(static help => (View)new Text(help) { Role = TypeRole.Note }) },
        }, key);
        Seq<View> tools = folded.Map(more => Disclosed(more.Group, more.Open, key)).ToSeq()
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
        Key errorKey = new Key.Named("Error").Under(key);
        Seq<Seq<View>> note = State.Refused.Find(key).Filter(_ => wide && tools.IsEmpty).Map(error => Seq(Spanned(new Text(error.Message) {
            Key = errorKey,
            Role = TypeRole.Note,
            Style = new(StyleRole.Caption) { States = [StyleState.Refused] },
            Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Polite },
        }, columns))).ToSeq();
        return Hits(field, context) || Filter.Matches(name, culture) || field.Arrangement.IsSome || (Results.IsSome && field.Property.Open(new Collection()))
            || control.Spoken.Value.Exists(value => Filter.Matches(value.Spoken(context.Format), culture))
            ? Seq(line) + note + folded.Filter(static more => more.Open).ToSeq()
                .Bind(more => more.Group.Rows.Filter(Shown).Map((row, index) => (this with { Filter = Search.Everything })
                    .Cells(row, new Key.Position((uint)index), shared, columns, context)).Bind(identity))
            : [];
    }

    private sealed record Collection : IShapeReader<bool> {
        public bool Read<T>() where T : notnull => StateShape.Of<T>() is StateShape.Sequence or StateShape.Choice;
    }

    private View Gripped(Key key, View body, Context context) {
        float minLabel = float.Min(context.Width * 0.15f, context.Theme.Control * 2f);
        float maxLabel = float.Max(minLabel + 1f, context.Width * 0.7f);
        float rest = float.Clamp(context.Width * (float)context.Theme.Theme.Metrics.Label, minLabel, maxLabel);
        return (from range in AxisRange.Validated(minLabel, maxLabel).ToOption()
                let plane = new PlotPlane.Track(PhysicalAxis.Horizontal, new Axis.Linear(range))
                let current = float.Clamp(Layout.Sized.Find(key).IfNone(rest), minLabel, maxLabel)
                select Form.Resizer(Form.Sized(key, Layout, Relaid), key, nameof(Labels), current, Some(rest), plane).Drawn(plane, body)).IfNone(body);
    }

    // --- [ROWS]

    private View Disclosed(Group<TState> group, bool open, Key key) {
        View chevron = DisclosureState.Of(open).Drawn(Some(Relaid(layout => layout with { Unfolded = layout.Unfolded.SymmetricExcept([key]) })), key);
        return open || group.Rows.Exists(Holds) ? chevron.WithState(StyleState.Changed) : chevron;
    }

    private bool Holds(Row<TState> row)
        => row switch {
            Field<TState> field => field.Read(new HoldingReader<TState>(State)),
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

    private static Flex Framed(Seq<(Row<TState> Row, Seq<Seq<View>> Cells)> rows) {
        Seq<(View Face, bool Frames)> controls = rows.Choose(static row => row.Cells.Head.Bind(static cells => cells.Last)
            .Map(view => (Face: view with { BoxSizing = view.BoxSizing with { Span = None } },
                Frames: row.Row.Arrangement.Exists(static layout => layout is Arrangement.Frames)))).Strict();
        (Seq<(View Face, bool Frames)> tracks, Seq<(View Face, bool Frames)> strip) = controls.Partition(static held => held.Face is ITimelineView);
        return new Flex(PhysicalAxis.Vertical, Seq<View>(new Flex(PhysicalAxis.Horizontal, strip.Map(held => held.Face with {
            BoxSizing = held.Face.BoxSizing with { Width = held.Frames ? Sizing.Fill : Sizing.Content },
        })) { Align = UnitPoint.Center }) + tracks.Map(static held => held.Face));
    }

    private Flex Sentence(Group<TState> group, Arrangement.Sentence sentence, Seq<(Row<TState> Row, Seq<Seq<View>> Cells)> rows, Context context) {
        CultureInfo culture = context.Format.Culture;
        string separator = sentence.Separator.IfNone(" ");
        Option<string> end = sentence.End.Filter(static text => text.Length > 0);
        Seq<(Row<TState> Row, string Name, string Token)> slots = group.Rows.Map(static (row, index) =>
            (row, row.Key.Map(static key => key.Identifier).IfNone(index.ToString(CultureInfo.InvariantCulture)),
                $"\uFFFC{index.ToString(CultureInfo.InvariantCulture)}\uFFFC")).Strict();
        HashMap<string, View> visible = toHashMap(rows.Choose(row =>
            from slot in slots.Find(slot => ReferenceEquals(slot.Row, row.Row))
            from cells in row.Cells.Head
            from control in cells.Last
            select (slot.Token, control.WithState(StyleState.Borderless) with { BoxSizing = BoxSizing.Content })));
        string phrase = group.Template.Map(template => Messages.Of(typeof(TState).Assembly).Write(culture, template,
            State.Targets.Head.Map(group.Args).IfNone([]) + slots.Map(static slot => (slot.Name, Value: (MessageValue)slot.Token))))
            .IfNone(() => end.Fold(string.Join(separator, slots.Map(static slot => slot.Token)), static (text, suffix) => text + suffix));
        string body = end.Filter(suffix => phrase.EndsWith(suffix, StringComparison.Ordinal)).Map(suffix => phrase[..^suffix.Length]).IfNone(phrase);
        Seq<string> clauses = separator.Length > 0 ? toSeq(body.Split(separator, StringSplitOptions.None)) : [body];
        Seq<string> kept = clauses.Filter(clause => !slots.Exists(slot => !visible.ContainsKey(slot.Token) && clause.Contains(slot.Token, StringComparison.Ordinal))).Strict();
        Option<string> prose = kept.IsEmpty ? None : Some(end.Fold(string.Join(separator, kept), static (text, suffix) => text + suffix));
        Look look = new(StyleRole.Sentence) {
            Rules = new([(StyleRole.Sentence, new ViewStyle { Type = sentence.Role, Lengths = [(StyleLength.Gap, new Metric.Points(0f))] })]),
        };
        Seq<string> slices = prose.Match(
            Some: text => {
                Seq<int> boundaries = context.Theme.Host.Shaping.LineBreaks(text, culture).Filter(at => at is 0 || at == text.Length
                    || (text[at - 1] != '\uFFFC' && text[at] != '\uFFFC' && !char.IsPunctuation(text, at))
                    || char.IsWhiteSpace(text, at - 1)).Strict();
                return boundaries.Zip(boundaries.Skip(1)).Map(range => text[range.First..range.Second]);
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

        private Strip<TState> Button(Command<TState> command) => new([command], Owner.State) { Axis = PhysicalAxis.Horizontal };

        private CollectionView<T> Offered<T>(Offer<TState, T> offer, TState head, Arrangement layout) where T : notnull {
            Key key = offer.Key.IfNone(Editing.Key.Slot.Handle);
            string name = offer.Name.IfNone(key.Identifier);
            Property<TState, Unit> member = new(key, name, static _ => None);
            Seq<T> values = offer.Offered(head).Strict();
            HashMap<T, Key> keys = toHashMap(values.Map((item, index) => (item, new Key.Ordinal((uint)index).Under(key))));
            HashMap<Key, T> items = toHashMap(values.Map(item => (keys[item], item)));
            Selection current = new Selection.One(None);
            IO<Unit> Apply(EditPhase phase, Option<T> item) => Owner.State.Edited(member, new Edit<TState>(phase, state => item.Match(Some: value => offer.Apply(state, value), None: () => state)));
            return new CollectionView<T>(new Bound<Seq<T>>(key, name, Some(values), _ => IO.fail<Unit>(Fault.Of(UIReason.Derived, key))),
                item => offer.Face(head, item), item => keys[item]) {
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

internal sealed record HoldingReader<TState>(Snapshot<TState> State) : FieldReader<TState, bool> where TState : notnull {
    public override bool Read<T>(Field<TState, T> field) => Held(field.Member.In(State));

    public override bool Read<T>(Items<TState, T> items) => Held(items.Member.In(State));

    private static bool Held<T>(Bound<T> bound) where T : notnull => bound.Changed || bound.Value.Exists(static value => value is IOptional { IsSome: true });
}

internal sealed record FormReader<TState>(Snapshot<TState> State) : FieldReader<TState, View> where TState : notnull {
    public Option<SessionLayout> Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => IO.pure(unit);
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;
    public HashSet<Type> Within { get; init; }
    internal Option<Arrangement> Results { get; init; }
    internal Option<Key> Labels { get; init; }
    public Search Find { get; init; } = Search.Everything;

    // --- [FIELDS]

    public override View Read<T>(Field<TState, T> field) {
        Bound<T> bound = Linked(field.Member.In(State));
        bool masked = TextField.Masked(bound.Domain, field.Form);
        Func<T, Item<T>> face = State.Targets.Head.Match<Func<T, Item<T>>>(Some: head => value =>
            field.Face(head, value), None: static () => static value => Item.Named(unit, value));
        View drawn = field.Control switch {
            FieldForm<T>.Drawn { Draw: var draw } => draw(bound),
            FieldForm<T>.Stated or FieldForm<T>.Derived when masked && bound is Bound<string> text => new TextField(text) { Form = field.Form.IfNone(ControlForm.Entry) },
            FieldForm<T>.Stated or FieldForm<T>.Derived => Variation(field, bound).IfNone(() => Chosen(field, bound, face)),
        };
        View control = Locked(bound, drawn switch {
            Bar<T> bar => bar with {
                Behind = bar.Behind + Patches(field, bar.Value.Domain, field.Member.Read, field.Member.Written),
                SharedColumns = Labels,
            },
            _ => drawn,
        });
        return control with {
            Key = field.Member.Key,
            Behavior = control.Behavior with {
                Menu = bound.Settable
                    ? [.. control.Behavior.Menu,
                        .. (bound.Default.IsSome || bound.Changed
                            ? Seq<Command<Unit>>(Row.Run<Unit>(nameof(Bound.Reset), _ => bound.Reset) with { Key = new Key.Named("Reset").Under(bound.Key) })
                            : []),
                        .. (bound.Domain.Marked(bound.Value).Map(static held => (Name: held.Mark.Title, held.Value)) + field.Presets)
                        .Map(preset => Row.Run<Unit>(preset.Name, _ => bound.Write(EditPhase.Commit, preset.Value)) with {
                            Key = new Key.Named($"Preset:{preset.Name}").Under(bound.Key),
                        })]
                    : control.Behavior.Menu,
                Lift = masked ? None : control.Behavior.Lift || Some(Lift.Text(_ => bound.Text)),
                Drop = control.Behavior.Drop || Pasted(bound),
            },
            Spoken = control.Spoken with {
                Label = control.Spoken.Label || Some(bound.Name),
                Help = control.Spoken.Help || bound.Help,
                Value = masked ? None : control.Spoken.Value || bound.Text.Map<AccessValue>(static text => new AccessValue.Text(text)),
                Validation = control.Spoken.Validation || bound.Refused.Map(static error => new AccessValidation(Invalid: true) { Message = error.Message }),
            },
        };
    }

    public override View Read<T>(Items<TState, T> items)
        => new CollectionView<T>(
            items.Member.In(State),
            State.Targets.Head.Match<Func<T, Item<T>>>(Some: head => item => items.Face(head, item), None: static () => static item => Item.Named(unit, item)),
            items.Identity.IfNone(static () => static item => new Key.Named(Item.Named(unit, item).Name))) {
            Key = items.Member.Key,
            Arrangement = (Results || items.Arrangement).IfNone(static () => new Arrangement.List()),
            Find = Find,
            Hover = State.Hovered,
            Holds = State.Targets.Head.Match<Func<T, bool>>(Some: head => item => items.Holds(head, item), None: static () => static _ => true),
            Weight = State.Targets.Head.Bind(head => items.Weight.Map<Func<T, float>>(weight => item => weight(head, item))),
            Hovered = State.Targets.Head.Bind(head => items.Hovered.Map<Func<Option<T>, IO<Unit>>>(hover => item => hover(head, item))),
            Activated = State.Targets.Head.Bind(head => items.Activated.Map<Func<T, IO<Unit>>>(activate => item => activate(head, item))),
            Renamed = State.Targets.Head.Bind(head => items.Renamed.Map<Func<T, Edit<string>, IO<Unit>>>(rename => (item, edit) => rename(head, item, edit))),
            Viewed = State.Targets.Head.Bind(head => items.Viewed.Map<Func<HashSet<Key>, IO<Unit>>>(viewed => keys => viewed(head, keys))),
            Ordered = items.Ordered,
            Removable = items.Removable,
            Added = items.Added.Bind(command => Strip<TState>.Run(command, State, items.Member)),
            Chosen = items.Selected.Bind(selected => selected.Read(new ChosenReader(State))),
            Layout = Layout,
            Relaid = Relaid,
            Pictures = Pictures,
        };

    // --- [CHOICE]

    private View Chosen<T>(Field<TState, T> field, Bound<T> bound, Func<T, Item<T>> face) where T : notnull
        => (bound, field.Form) switch {
            ( { Settable: false }, var form) => new Reading<T>(bound) { Form = form },
            (Bound<bool> flag, var form) => new Toggle(flag) { Form = form.IfNone(ControlForm.Lever) },
            ( { Domain: Domain<T>.Offered }, var form) => new Choice<T>(new Chosen<T>.One(bound)) {
                Form = form, Arrangement = Results
                || field.Arrangement, Face = face, Query = Query(bound.Key), Pictures = Pictures, Find = Find, Hover = State.Hovered,
            },
            (Bound<Unicolour> color, var form) => new ColorBar(color) { Form = form.IfNone(ControlForm.Bar) },
            (Bound<ColorRamp> ramp, _) => new RampBar(ramp),
            (Bound<ToneCurve> curve, var form) => new CurveBar(curve) { Form = form.IfNone(ControlForm.Bar) },
            (_, var form) when Numbers<T>.Derived.IsSome => form.IfNone(ControlForm.Bar).SwitchPartially(
                bound,
                @default: static (held, kind) => (View)new Bar<T>(held) { Form = kind },
                dial: static held => new Dial<T>(held),
                pad: static held => new Pad<T>(held),
                sphere: static held => new Pad<T>(held) { Form = ControlForm.Sphere }),
            (_, var form) when bound.Domain is Domain<T>.File || typeof(T).IsAssignableTo(typeof(FileSystemInfo)) =>
                new FileField<T>(bound) { Form = form.IfNone(ControlForm.Entry) },
            (Bound<string> text, var form) => new TextField(text) { Form = form.IfNone(ControlForm.Entry) },
            (Bound<Seq<string>> texts, _) => new Tokens<string>(texts),
            (Bound<NodaTime.LocalDate> or Bound<NodaTime.LocalTime> or Bound<NodaTime.LocalDateTime> or Bound<NodaTime.DateInterval>, var form)
                => new DateField<T>(bound) { Form = form.IfNone(ControlForm.Bar) },
            (Bound<Shortcut> chord, _) => new ShortcutField(chord),
            (_, var form) => Shaped(field, bound, face, form),
        };

    private Seq<View> Patches<T>(Field<TState> field, Domain<T> domain, Func<TState, Option<T>> read, Func<TState, T, Fin<TState>> write) where T : notnull
        => (from steps in field.Steps.Filter(static steps => steps.Count > 0)
            from state in State.Committed.IfNone(State.Targets).Head
            let samples = domain.Spread(read(state), steps.Count, centered: true)
            where !samples.IsEmpty
            select new View.Flex(PhysicalAxis.Horizontal, samples.Map(sample => write(state, sample).Match(
                Succ: trial => steps.Picture(trial).Map(picture => LivePicture.Pictured(picture, Pictures))
                    .IfNone(static () => new View.Layers { Style = new(StyleRole.Well) }),
                Fail: error => new View.Layers {
                    Style = new(StyleRole.Well) { States = [StyleState.Refused] },
                    Behavior = Behavior.None with { Help = Some<View>(new View.Text(error.Message)) },
                }).Grown())) {
                Style = new(StyleRole.Field) {
                    Rules = new([(StyleRole.Field, ViewStyle.Unpainted with {
                        Clip = Clipping.Content,
                        Lengths = [(StyleLength.Gap, new Metric.Points(0f)), (StyleLength.Inset, new Metric.Points(0f))],
                    })]),
                },
            }.Grown()).ToSeq();

    private Option<View> Variation<T>(Field<TState, T> field, Bound<T> bound) where T : notnull
        => StateShape.Of<T>() is StateShape.Record { Lead: var lead, Members: var members } && bound.Settable
            ? from owner in bound.Value
              from primary in lead.Bind(static member => member is StateMember<T> { Settable: true } owned ? Some(owned) : None)
              from share in members.Choose(member => member is StateMember<T, float> { Settable: true } number && number.Key != primary.Key
                  && number.Range.Exists(static range => range is (-1d, 1d)) ? Some(number) : None).Head
              where members.Exists(member => member.Shape is StateShape.Maybe && member.Held(owner).Exists(static value => value is IOptional { IsSome: true }))
              from view in primary.Read(new VariationReader<T>(this, field, bound, owner, share))
              select view
            : None;

    private sealed record VariationReader<T>(FormReader<TState> Reader, Field<TState, T> Field, Bound<T> Bound, T Owner, StateMember<T, float> Share)
        : IMemberReader<T, Option<View>> where T : notnull {
        public Option<View> Read<TLead>(StateMember<T, TLead> member) where TLead : notnull {
            Property<T, TLead> property = Property.Of<T, TLead>(member.Key);
            Domain<TLead> domain = property.Domain(Owner);
            return from current in member.Get(Owner)
                   from value in Domain.Number(current)
                   from least in Share.Get(Owner)
                   let flipped = value * least > value
                   let scale = Numbers<TLead>.Scaled(domain)
                   let focused = Bound.Focused(ReadPair, (owner, pair) =>
                       WritePair(owner, flipped ? pair.Low : pair.High, flipped ? pair.High : pair.Low))
                   select (View)new Bar<(double Low, double High)>(focused with { Domain = new Domain<(double, double)>.Measured(scale) }) {
                       Primary = Some(flipped ? 0 : 1),
                       Behind = Reader.Patches(Field, domain, state => Field.Member.Read(state).Bind(member.Get),
                           (state, sample) => Field.Member.Read(state).ToFin(Fault.Of(UIReason.Missing, Field.Member.Key))
                               .Bind(owner => member.Written(owner, sample)).Bind(trial => Field.Member.Written(state, trial))),
                   };

            Option<(double Low, double High)> ReadPair(T owner)
                => from primary in member.Get(owner).Bind(Domain.Number)
                   from share in Share.Get(owner)
                   let other = primary * share
                   select other > primary ? (primary, other) : (other, primary);

            Fin<T> WritePair(T owner, double primary, double other)
                => from before in member.Get(owner).ToFin(Fault.Of(UIReason.Missing, member.Key))
                   from next in Domain.Numbered(Some(before), primary).IfNone(() => Fault.Of(UIReason.Derived, member.Key))
                   from changed in member.Written(owner, next)
                   from final in Share.Written(changed, primary is 0d ? 0f : float.Clamp((float)(other / primary), -1f, 1f))
                   select final;
        }
    }

    private View Shaped<T>(Field<TState, T> field, Bound<T> bound, Func<T, Item<T>> face, Option<ControlForm> form) where T : notnull
        => StateShape.Of<T>() switch {
            StateShape.Choice => new Choice<T>(new Chosen<T>.One(bound)) {
                Form = form,
                Arrangement = field.Arrangement, Face = face, Query = Query(bound.Key), Pictures = Pictures,
            },
            StateShape.Sequence { Element: StateShape.Choice item, Set: true }
                => item.Read(new Many<T>(bound, form, field.Arrangement, Query(bound.Key), Pictures)),
            StateShape.Maybe maybe => maybe.Inner.Read(new Present<T>(bound, form.IfNone(ControlForm.Lever), maybe.Instance)),
            StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping
                when !Within.Contains(typeof(T)) && Group<T>.s_opened.Value is { IsEmpty: false } opened
                => Nested(field, opened, form.Exists(static held => held == ControlForm.Summary)),
            StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping => new Reading<T>(bound),
        };

    private Form<TState> Nested<T>(Field<TState, T> field, Seq<Group<T>> opened, bool summary) where T : notnull {
        Seq<Group<TState>> groups = opened.Map(group => group.Under(
            field.Member.Read,
            field.Member.Write.IfNone(() => (_, _) => Fault.Of(UIReason.Derived, field.Member.Key)))).Strict();
        return new Form<TState>(State, summary
            ? [new Group<TState>(groups.Map(static group => (Row<TState>)group)) { Name = field.Member.Name, Help = field.Member.Help, Folded = true }] : groups) {
            Layout = Layout.IfNone(() => new SessionLayout(field.Member.Key)),
            Results = Results,
            Relaid = Relaid,
            Pictures = Pictures,
            Within = Within.TryAdd(typeof(T)),
        };
    }

    private sealed record Present<T>(Bound<T> Value, ControlForm Control, Option<object> Instance) : IShapeReader<View> where T : notnull {
        public View Read<TInner>() where TInner : notnull
            => (Value, Instance.Bind(static seed => seed is TInner made ? Some(Some(made)) : None)) switch {
                (Bound<Option<TInner>> held, var seed) => new Toggle(held.Focused(static value => Some(value.IsSome), (value, on) => (on, value.IsSome) switch {
                    (false, _) => Option<TInner>.None,
                    (true, true) => value,
                    (true, false) => seed.ToFin(Fault.Of(UIReason.Missing, typeof(TInner))),
                })) { Form = Control },
                _ => new Reading<T>(Value),
            };
    }

    private sealed record Many<T>(Bound<T> Values, Option<ControlForm> Form, Option<Arrangement> Arrangement,
        Option<Bound<string>> Query, Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures)
        : IShapeReader<View> where T : notnull {
        public View Read<TItem>() where TItem : notnull
            => Values switch {
                Bound<HashSet<TItem>> values => new Choice<TItem>(new Chosen<TItem>.Many(values)) { Form = Form, Arrangement = Arrangement, Query = Query, Pictures = Pictures },
                _ => new Reading<T>(Values),
            };
    }

    private Option<Bound<string>> Query(Key key)
        => Layout.Map(layout => new Bound<string>(new Key.Named(nameof(SessionLayout.Queries)).Under(key), nameof(SessionLayout.Queries), layout.Queries.Find(key),
            edit => IO.lift(() => edit.From(layout.Queries.Find(key))).Bind(text => Relaid(held => held with { Queries = held.Queries.AddOrUpdate(key, text) }))) {
            Settable = true,
        });

    // --- [LINKS]

    private Bound<T> Linked<T>(Bound<T> bound) where T : notnull
        => (from layout in Layout
            where layout.Linked.Contains(bound.Key)
            from numbers in Numbers<T>.Derived
            select bound with { Edited = edit => bound.Edited(new Edit<T>(edit.Phase, held => edit.Change(held).Bind(next => numbers.Linked(held, next)))) }).IfNone(bound);

    private View Locked<T>(Bound<T> bound, View control) where T : notnull
        => (from layout in Layout
            from numbers in Numbers<T>.Derived
            where !numbers.Ordered && bound.Settable && bound.Value.Exists(value => numbers.Read(value).Count > 1)
            select (View)new View.Flex(PhysicalAxis.Horizontal, control with { BoxSizing = control.BoxSizing with { Width = Sizing.Fill } }, new Toggle(new Bound<bool>(
                new Key.Named(nameof(SessionLayout.Linked)).Under(bound.Key),
                nameof(SessionLayout.Linked),
                Some(layout.Linked.Contains(bound.Key)),
                _ => Relaid(held => held with { Linked = held.Linked.SymmetricExcept([bound.Key]) })) { Settable = true }) {
                Key = new Key.Named(nameof(SessionLayout.Linked)).Under(bound.Key),
                Form = ControlForm.Button,
                Content = [new View.Layers { Style = new(StyleRole.Lock) }],
            })).IfNone(control);

    // --- [ITEMS]

    private sealed record ChosenReader(Snapshot<TState> Held) : FieldReader<TState, Option<Bound<Selection>>> {
        public override Option<Bound<Selection>> Read<T>(Field<TState, T> field)
            => field.Member.In(Held) switch {
                Bound<Key> one => Some(one.Focused(static key => Some<Selection>(new Selection.One(Some(key))),
                    static (_, chosen) => chosen.Lead.ToFin(Fault.Of(UIReason.Missing, chosen)))),
                Bound<Option<Key>> lead => Some(lead.Focused(static key => Some<Selection>(new Selection.One(key)), static (_, chosen) => chosen.Lead)),
                Bound<Seq<Key>> ordered => Some(ordered.Focused(static keys => Some<Selection>(new Selection.Many(keys)),
                    static (_, chosen) => chosen.Ordered)),
                Bound<HashSet<Key>> many => Some(many.Focused(static keys => Some<Selection>(new Selection.Many(toSeq(keys))),
                    static (_, chosen) => toHashSet(chosen.Ordered))),
                _ => None,
            };

        public override Option<Bound<Selection>> Read<T>(Items<TState, T> items) => None;
    }

    // --- [TRANSFER]

    private static Option<Drop> Pasted<T>(Bound<T> bound) where T : notnull
        => bound.Settable
            ? Some(Drop.Of<Transfer.Text>((pasted, _, _) => Parsed(bound, pasted.Value.Trim()).Map(value => bound.Write(EditPhase.Commit, value))))
            : None;

    private static Fin<T> Parsed<T>(Bound<T> bound, string typed) where T : notnull
        => ((typed is T text ? Some(text) : None)
                || (bound.Domain switch {
                    Domain<T>.Offered { Items: var items } => items,
                    Domain<T>.Any or Domain<T>.Measured or Domain<T>.Text or Domain<T>.File
                        => StateShape.Of<T>() is StateShape.Choice { Items: var items } ? toSeq(items.Map(static item => item.Item).OfType<T>()) : [],
                }).Find(item => string.Equals(bound.Domain.Written(bound.Format, item), typed, StringComparison.OrdinalIgnoreCase)))
            .ToFin(Fault.Of(UIReason.Unreadable, typed))
            | (from numbers in Numbers<T>.Derived.ToFin(Fault.Of(UIReason.Unreadable, typed))
               from current in bound.Value.ToFin(Fault.Of(UIReason.Missing, bound.Key))
               from parsed in bound.Format.Read(Numbers<T>.Scaled(bound.Domain), numbers.Read(current), typed)
               from next in numbers.Written(current, parsed)
               select next);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Form {
    internal static View Control<TState>(Field<TState> field, Snapshot<TState> state) where TState : notnull => field.Read(new FormReader<TState>(state));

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

    internal static Part.Drag<float> Resizer(Bound<HashMap<Key, float>> sized, Key key, string name, float length, Option<float> rest, PlotPlane.Track plane)
        => new(new Bound<float>(key, name, Some(float.Clamp(length, plane.Axis.Domain.Low, plane.Axis.Domain.High)), edit => sized.Edited(edit.In<HashMap<Key, float>>(
            _ => Some(float.Clamp(length, plane.Axis.Domain.Low, plane.Axis.Domain.High)),
            (lengths, next) => lengths.AddOrUpdate(key, float.Clamp(next, plane.Axis.Domain.Low, plane.Axis.Domain.High))))) {
            Settable = sized.Settable,
            Default = rest.Map(value => float.Clamp(value, plane.Axis.Domain.Low, plane.Axis.Domain.High)),
        }, Grips.Along(plane, Lens.identity<float>()) with {
            Incremented = Some<Func<float, Key, int, Gear, Option<float>>>((current, _, steps, gear) =>
                Some(float.Clamp(current + steps * (float)gear.Factor * 8f, plane.Axis.Domain.Low, plane.Axis.Domain.High))),
        }) {
            Ground = None,
            Gearing = Some(1f),
        };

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
        Option<string> tip = iconOnly == Some(true) ? row.Help || row.Name : row.Help;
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
                Validation = bound.Refused.Map(static reason => new AccessValidation(true) { Message = reason.Message }),
            },
        };

    private static View.Layers Pressing<TState>(Command<TState> command, Fin<Option<IO<Unit>>> ran, Option<bool> iconOnly) where TState : notnull {
        Option<Error> refusal = ran.Match(Succ: static _ => Option<Error>.None, Fail: static error => error);
        return Glyphed(Faced(command, iconOnly)) with {
            Style = new(StyleRole.Button) { States = Strip<TState>.Emphasized(command) + (refusal.IsSome ? [StyleState.Disabled] : []) },
            Behavior = Behavior.None with {
                Part = ran.ToOption().Bind(identity).Map(static effect => (Part)new Part.Press(_ => effect)),
                Help = refusal.Bind(reason => Helped(Some(reason.Message), command.Keys)),
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Help = refusal.Map(static reason => reason.Message),
                Validation = refusal.Map(static reason => new AccessValidation(true) { Message = reason.Message }),
            },
        };
    }

    private static View.Opening Divided<TState>(Group<TState> group, Snapshot<TState> state, Option<bool> iconOnly) where TState : notnull
        => group.Rows.Choose(static Option<Command<TState>> (row) => row switch {
            Command<TState> command => Some(command),
            Field<TState> or Display<TState> or Group<TState> => None,
        }).Head.Match(
            Some: first => new View.Opening(Pressing(first, Strip<TState>.Ran(first, state), iconOnly),
                new Lazy<View>(() => new Menu<TState>(group.Rows, state))) { Trigger = new Trigger.Held() },
            None: () => new View.Opening(Glyphed(Faced(group, iconOnly)), new Lazy<View>(() => new Menu<TState>(group.Rows, state))));

    internal static View.Layers Glyphed(View face)
        => new(face) {
            Style = new(StyleRole.Button),
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    private static View Faced<TState>(Row<TState> row, Option<bool> iconOnly) where TState : notnull
        => Faced(row.Icon.Map(static icon => (View)new View.Glyph(icon)), row.Name.Map(static name => (View)new View.Text(name) { Role = TypeRole.Label }), iconOnly);

    private static View Faced(Option<View> icon, Option<View> label, Option<bool> iconOnly)
        => iconOnly.Match(
            Some: compact => compact
                ? (icon || label).IfNone(static () => new View.Layers())
                : new View.Flex(PhysicalAxis.Horizontal, icon.ToSeq() + label.ToSeq()) { Align = UnitPoint.Center },
            None: () => new View.Fitted(
                new View.Flex(PhysicalAxis.Horizontal, icon.ToSeq() + label.ToSeq()) { Align = UnitPoint.Center },
                (icon || label).IfNone(static () => new View.Layers())) {
                Along = PhysicalAxis.Horizontal,
            });

    private static Option<View> Helped(Option<string> help, Option<Shortcut> keys)
        => help.IsSome || keys.IsSome
            ? Some<View>(new View.Flex(PhysicalAxis.Horizontal,
                help.Map(static text => (View)new View.Text(text) { Role = TypeRole.Note }).ToSeq()
                + keys.Map(static chord => (View)new View.Text(chord.Spelled) { Style = new(StyleRole.Keycap) }).ToSeq()))
            : None;
}
