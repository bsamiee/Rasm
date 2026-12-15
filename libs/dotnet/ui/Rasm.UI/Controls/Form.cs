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
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Form<TState>(Snapshot<TState> State, params Seq<Group<TState>> Groups) : View.Component where TState : notnull {
    public required SessionLayout Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => IO.pure(unit);
    public Search Filter { get; init; } = Search.Everything;
    public Option<Key> Labels { get; init; }
    public Arrangement Arrangement { get; init; } = new Arrangement.Form();
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Option<Key> shared = Labels || Key;
        Tracks columns = Columns(shared, context);
        Seq<Field<TState>> pinned = Groups.Bind(Pinned).Strict();
        View body = new View.Stack(PhysicalAxis.Vertical,
            (pinned.IsEmpty ? [] : Seq(Pinning(pinned, shared, columns, context)))
            + Arranged(Groups.Map((group, index) => (Group: group, Key: Keyed(group, new Key.Ordinal((uint)index))))
                .Choose(held => Section(held.Group, held.Key, shared, columns, context).Map(section => (held.Key, Name: held.Group.Name.IfNone(held.Key.Identifier), Section: section))).Strict())) {
            Gap = Gap.Group,
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        return shared.Bind(key => Gripped(key, body, context)).IfNone(body);
    }

    private Seq<View> Arranged(Seq<(Key Key, string Name, View Section)> sections)
        => Arrangement switch {
            Arrangement.Line => [new View.Stack(PhysicalAxis.Horizontal, sections.Map(held => held.Section with {
                Sizing = held.Section.Sizing with { Width = new Sizing.Share(Fraction.Clamped(1f / sections.Count)) },
            })) { Gap = Gap.Group }],
            Arrangement.Tabs => [new Tabs(sections.Map(static held => held.Key), key => new Item<Key>(sections.Find(held => held.Key == key).Map(static held => held.Name).IfNone(key.Identifier)), Opened(sections.Map(static held => held.Key))) {
                Content = Some<Func<Key, View>>(key => sections.Find(held => held.Key == key).Map(static held => held.Section).IfNone(() => new View.Layers())),
            }],
            Arrangement.Form or Arrangement.Icons or Arrangement.List or Arrangement.Outline or Arrangement.Table or Arrangement.Frames or Arrangement.Gallery
                => sections.Map(static held => held.Section),
        };

    private Bound<Key> Opened(Seq<Key> keys) {
        Option<Key> current = keys.Find(Layout.Unfolded.Contains) || keys.Head;
        return new(new Key.Named(nameof(Arrangement)), nameof(Arrangement), current, edit => IO.lift(() => current.ToFin(Fault.Of(UIReason.Missing, keys)).Bind(edit.Change))
            .Bind(key => Relaid(layout => layout with { Unfolded = layout.Unfolded.Except(keys).TryAdd(key) }))) {
            Settable = true,
        };
    }

    private Tracks Columns(Option<Key> shared, Context context)
        => new(
            shared.Bind(Layout.Sized.Find).Match<Sizing>(
                Some: static width => new Sizing.Fixed(new Length.Points(width)),
                None: () => Sizing.Content with { Limits = new Limits(None, Some<Length>(new Length.Points(context.Width * (float)context.Theme.Theme.Metrics.Label))) }),
            Sizing.Fill) { Shared = shared };

    private View Pinning(Seq<Field<TState>> pinned, Option<Key> shared, Tracks columns, Context context)
        => new View.Stack(PhysicalAxis.Vertical,
            new View.Stack(PhysicalAxis.Horizontal, new View.Layers { Style = new(StyleRole.Pin) { States = [StyleState.Chosen] } }) { Style = new(StyleRole.Header) },
            Laid(pinned.Bind(field => Cells(field, shared, columns, context)), columns)) {
            Key = new Key.Named(nameof(SessionLayout.Pinned)),
        };

    private Option<View> Section(Group<TState> group, Key key, Option<Key> shared, Tracks columns, Context context) {
        CultureInfo culture = context.Format.Culture;
        bool open = !group.Folded || Layout.Unfolded.Contains(key) || !Filter.Terms.IsEmpty;
        bool named = group.Name.Exists(name => Filter.Matches(name, culture));
        Form<TState> kept = named ? this with { Filter = Search.Everything } : this;
        Seq<Seq<Seq<View>>> rows = group.Rows.Filter(Shown).Map((row, index) => kept.Cells(row, new Key.Ordinal((uint)index), shared, columns, context)).Filter(static held => !held.IsEmpty).Strict();
        Seq<View> title = group.Name.Map(name => (View)new View.Text(Filter.Marked(name, culture)) { Role = TypeRole.Title, Sizing = BoxSizing.Content with { Width = Sizing.Fill } }).ToSeq()
            + group.On.Map(on => Form.Control(on, State)).ToSeq()
            + (group.Actions.IsEmpty ? [] : Seq<View>(new Strip<TState>(group.Actions.Map(static action => (Row<TState>)action), State) { Axis = PhysicalAxis.Horizontal }))
            + (group.Folded ? Seq(Outline.Chevron(Some(open), Some(Relaid(layout => layout with { Unfolded = layout.Unfolded.SymmetricExcept([key]) })))) : []);
        View content = group.Arrangement.Exists(static arrangement => arrangement is Arrangement.Line)
            ? new View.Stack(PhysicalAxis.Horizontal, rows.Map(row => (View)new View.Stack(PhysicalAxis.Vertical, row.Bind(identity)) {
                Sizing = BoxSizing.Content with { Width = new Sizing.Share(Fraction.Clamped(1f / rows.Count)) },
            })) { Gap = Gap.Row }
            : Laid(rows.Bind(identity), columns);
        return rows.IsEmpty && !Filter.Terms.IsEmpty && !named
            ? None
            : Some<View>(new View.Stack(PhysicalAxis.Vertical, (title.IsEmpty ? [] : Seq<View>(new View.Stack(PhysicalAxis.Horizontal, title) { Align = UnitPoint.Center })) + (open ? Seq(content) : [])) {
                Key = key,
                Gap = Gap.Row,
                Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = group.Name, Help = group.Help, Expanded = group.Folded ? Some(open) : None },
            });
    }

    private Seq<Seq<View>> Cells(Row<TState> row, Key fallback, Option<Key> shared, Tracks columns, Context context)
        => row switch {
            Field<TState> field => Cells(field, shared, columns, context),
            Command<TState> command => Hits(command.Name, context) ? [[Spanned(new Strip<TState>([command], State) { Axis = PhysicalAxis.Horizontal }, columns)]] : [],
            Display<TState> display => Hits(display.Name, context)
                ? State.Targets.Head.Bind(state => display.View(state, None)).Map(view => Seq(Seq(Spanned(view, columns)))).IfNone([])
                : [],
            Group<TState> group => Section(group, Keyed(group, fallback), shared, columns, context).Map(view => Seq(Seq(Spanned(view, columns)))).IfNone([]),
        };

    private Seq<Seq<View>> Cells(Field<TState> field, Option<Key> shared, Tracks columns, Context context) {
        CultureInfo culture = context.Format.Culture;
        Key key = field.Property.Key;
        string name = field.Name.IfNone(field.Property.Name);
        View read = field.Read(new FormReader<TState>(State) { Layout = Layout, Relaid = Relaid, Pictures = Pictures });
        View control = read is Form<TState> nested ? nested with { Filter = Filter, Labels = shared } : read;
        View held = Quieted(control with {
            Behavior = control.Behavior with {
                Menu = control.Behavior.Menu.Add(Row<Unit>.Run(nameof(SessionLayout.Pinned), _ => Relaid(layout => layout with { Pinned = layout.Pinned.SymmetricExcept([key]) }))),
            },
        }, key);
        View caption = Quieted(new View.Text(Filter.Marked(name, culture)) {
            Role = TypeRole.Label,
            Layout = new() { MaxLines = 1 },
            Behavior = Behavior.None with { Help = (field.Help || field.Property.Help).Map(static help => (View)new View.Text(help) { Role = TypeRole.Note }) },
        }, key);
        Seq<View> line = field.Form.Exists(static form => form == ControlForm.Scrub)
            ? [Spanned(held is View.Grid grid ? grid with { Columns = grid.Columns with { Shared = shared } } : held, columns)]
            : [caption, held];
        Seq<Seq<View>> note = State.Refused.Find(key).Map(error => Seq(Spanned(new View.Text(error.Message) {
            Role = TypeRole.Note,
            Style = new(StyleRole.Caption) { States = [StyleState.Refused] },
        }, columns))).ToSeq();
        return Filter.Terms.IsEmpty || Filter.Matches(name, culture) || control.Spoken.Value.Exists(value => Filter.Matches(value.Spoken(context.Format), culture))
            ? Seq(line) + note
            : [];
    }

    private View Gripped(Key key, View body, Context context)
        => (from range in AxisRange.Validated(0f, context.Width).ToOption()
            let plane = new PlotPlane.Track(PhysicalAxis.Horizontal, new Axis.Linear(range))
            let rest = context.Width * (float)context.Theme.Theme.Metrics.Label
            select Form.Resizer(Form.Sized(key, Layout, Relaid), key, nameof(Labels), Layout.Sized.Find(key).IfNone(rest), Some(rest), plane).Drawn(plane, body)).IfNone(body);

    // --- [ROWS]

    private bool Shown(Row<TState> row) => State.Targets.ForAll(row.Shown);

    private static Key Keyed(Group<TState> group, Key fallback) => group.Name.Map<Key>(static name => new Key.Named(name)).IfNone(fallback);

    private bool Hits(Option<string> name, Context context) => Filter.Terms.IsEmpty || name.Exists(held => Filter.Matches(held, context.Format.Culture));

    private Seq<Field<TState>> Pinned(Row<TState> row)
        => row switch {
            Field<TState> field when Layout.Pinned.Contains(field.Property.Key) => [field],
            Group<TState> group => group.Rows.Bind(Pinned),
            Field<TState> or Command<TState> or Display<TState> => [],
        };

    private View Quieted(View view, Key key) => State.Held.Exists(held => held != key) ? new View.Layers(view) { Style = new(StyleRole.Quiet) } : view;

    private static View Spanned(View view, Tracks columns) => view with { Sizing = view.Sizing with { Span = new CellSpan(columns.Sizes.Count, 1) } };

    private static View Laid(Seq<Seq<View>> rows, Tracks columns)
        => new View.Fitted(
            new View.Grid(columns, rows) { Sizing = BoxSizing.Content with { Width = Sizing.Fill } },
            new View.Stack(PhysicalAxis.Vertical, rows.Bind(static row => row.Map(static cell => cell with { Sizing = cell.Sizing with { Span = None } }))) { Gap = Gap.Row });
}

internal sealed record FormReader<TState>(Snapshot<TState> State) : FieldReader<TState, View> where TState : notnull {
    public Option<SessionLayout> Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => IO.pure(unit);
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    // --- [FIELDS]

    public override View Read<T>(Field<TState, T> field) {
        Bound<T> bound = Linked(field.Member.In(State));
        Func<T, Item<T>> face = State.Targets.Head.Match<Func<T, Item<T>>>(Some: head => value => field.Face(head, value), None: static () => static value => Item<T>.Named(unit, value));
        View control = Locked(bound, field.Control switch {
            FieldForm<T>.Drawn { Draw: var draw } => draw(bound),
            FieldForm<T>.Stated or FieldForm<T>.Derived => Chosen(field, bound, face),
        });
        return control with {
            Key = field.Member.Key,
            Behavior = control.Behavior with {
                Menu = control.Behavior.Menu + (bound.Settable
                    ? field.Presets.Map(preset => Row<Unit>.Run(preset.Name, _ => bound.Write(EditPhase.Commit, preset.Value))).Cons(Row<Unit>.Run(nameof(Bound.Reset), _ => bound.Reset))
                    : []),
                Lift = control.Behavior.Lift || Some(Lift.Text(_ => Some(bound.Text))),
                Drop = control.Behavior.Drop || Pasted(bound),
            },
            Spoken = control.Spoken with {
                Label = control.Spoken.Label || Some(bound.Name),
                Help = control.Spoken.Help || bound.Help,
                Value = control.Spoken.Value || Some<AccessValue>(new AccessValue.Text(bound.Text)),
            },
        };
    }

    public override View Read<T>(Items<TState, T> items)
        => new Elements<T>(
            items.Member.In(State),
            State.Targets.Head.Match<Func<T, Item<T>>>(Some: head => item => items.Face(head, item), None: static () => static item => Item<T>.Named(unit, item)),
            items.Identity.IfNone(static () => static item => new Key.Named(Item<T>.Named(unit, item).Name))) {
            Key = items.Member.Key,
            Arrangement = items.Arrangement.IfNone(static () => new Arrangement.List()),
            Ordered = items.Ordered,
            Removable = items.Removable,
            Added = items.Added.Bind(command => Ran(items.Member, command)),
            Chosen = items.Selected.Bind(selected => selected.Read(new ChosenReader(State))),
            Layout = Layout,
            Relaid = Relaid,
            Pictures = Pictures,
        };

    // --- [CHOICE]

    private View Chosen<T>(Field<TState, T> field, Bound<T> bound, Func<T, Item<T>> face) where T : notnull
        => (bound, field.Form) switch {
            ( { Settable: false }, var form) => new Reading<T>(bound) { Form = form },
            (Bound<bool> flag, var form) => new Toggle(flag) { Form = form.IfNone(ControlForm.Switch) },
            ( { Domain: Domain<T>.Offered }, var form) => new Choice<T>(new Chosen<T>.One(bound)) { Form = form, Arrangement = field.Arrangement, Face = face, Query = Query(bound.Key), Pictures = Pictures },
            (Bound<Unicolour> color, var form) => new ColorBar(color) { Form = form.IfNone(ControlForm.Bar) },
            (Bound<ColorRamp> ramp, _) => new RampBar(ramp),
            (Bound<ToneCurve> curve, var form) => new CurveBar(curve) { Form = form.IfNone(ControlForm.Bar) },
            (_, var form) when Numbers<T>.Derived.IsSome => form.Filter(static held => held == ControlForm.Pad || held == ControlForm.Sphere).Match<View>(
                Some: held => new Pad<T>(bound) { Form = held },
                None: () => form.Exists(static held => held == ControlForm.Dial)
                    ? new Dial<T>(bound)
                    : new Bar<T>(bound) { Form = form.IfNone(ControlForm.Bar), Presets = field.Presets }),
            (_, var form) when bound.Domain is Domain<T>.File || typeof(T).IsAssignableTo(typeof(FileSystemInfo)) => new FileField<T>(bound) { Form = form.IfNone(ControlForm.Entry) },
            (Bound<string> text, var form) => new TextField(text) { Form = form.IfNone(ControlForm.Entry) },
            (Bound<Seq<string>> texts, _) => new Tokens<string>(texts),
            (Bound<NodaTime.LocalDate> or Bound<NodaTime.LocalTime> or Bound<NodaTime.LocalDateTime> or Bound<NodaTime.DateInterval>, var form)
                => new DateField<T>(bound) { Form = form.IfNone(ControlForm.Bar) },
            (Bound<Shortcut> chord, _) => new ShortcutField(chord),
            (_, var form) => Shaped(field, bound, face, form),
        };

    private View Shaped<T>(Field<TState, T> field, Bound<T> bound, Func<T, Item<T>> face, Option<ControlForm> form) where T : notnull
        => StateShape.Of<T>() switch {
            StateShape.Choice => new Choice<T>(new Chosen<T>.One(bound)) { Form = form, Arrangement = field.Arrangement, Face = face, Query = Query(bound.Key), Pictures = Pictures },
            StateShape.Sequence { Element: StateShape.Choice item } when typeof(T).IsGenericType && typeof(T).GetGenericTypeDefinition() == typeof(HashSet<>)
                => item.Read(new Many<T>(bound, form, field.Arrangement, Query(bound.Key), Pictures)),
            StateShape.Record or StateShape.Cases or StateShape.Optional or StateShape.Sequence => Nested(field, form.Exists(static held => held == ControlForm.Summary)),
            StateShape.Value => new Reading<T>(bound),
        };

    private Form<TState> Nested<T>(Field<TState, T> field, bool summary) where T : notnull {
        Seq<Group<TState>> groups = Group<T>.Derived.Map(group => group.Under<TState>(
            field.Member.Read,
            field.Member.Write.IfNone(() => (_, _) => Fault.Of(UIReason.Derived, field.Member.Key)))).Strict();
        return new Form<TState>(State, summary ? [new Group<TState>(groups.Map(static group => (Row<TState>)group)) { Name = field.Member.Name, Help = field.Member.Help, Folded = true }] : groups) {
            Layout = Layout.IfNone(() => new SessionLayout(field.Member.Key)),
            Relaid = Relaid,
            Pictures = Pictures,
        };
    }

    private sealed record Many<T>(Bound<T> Values, Option<ControlForm> Form, Option<Arrangement> Arrangement, Option<Bound<string>> Query, Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures)
        : IShapeReader<View> where T : notnull {
        public View Read<TItem>() where TItem : notnull
            => Values switch {
                Bound<HashSet<TItem>> values => new Choice<TItem>(new Chosen<TItem>.Many(values)) { Form = Form, Arrangement = Arrangement, Query = Query, Pictures = Pictures },
                _ => new Reading<T>(Values),
            };
    }

    private Option<Bound<string>> Query(Key key)
        => Layout.Map(layout => new Bound<string>(new Key.Named(nameof(SessionLayout.Queries)).Under(key), nameof(SessionLayout.Queries), Some(layout.Queries.Find(key).IfNone(string.Empty)),
            edit => IO.lift(() => edit.Change(layout.Queries.Find(key).IfNone(string.Empty))).Bind(text => Relaid(held => held with { Queries = held.Queries.AddOrUpdate(key, text) }))) {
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
            select (View)new View.Stack(PhysicalAxis.Horizontal, control with { Sizing = control.Sizing with { Width = Sizing.Fill } }, new Toggle(new Bound<bool>(
                new Key.Named(nameof(SessionLayout.Linked)).Under(bound.Key),
                nameof(SessionLayout.Linked),
                Some(layout.Linked.Contains(bound.Key)),
                _ => Relaid(held => held with { Linked = held.Linked.SymmetricExcept([bound.Key]) })) { Settable = true }) {
                Form = ControlForm.Button,
                Content = [new View.Layers { Style = new(StyleRole.Lock) }],
            })).IfNone(control);

    // --- [ITEMS]

    private Option<IO<Unit>> Ran<T>(Property<TState, Seq<T>> member, Command<TState> command) where T : notnull
        => command is Change<TState> change
            ? Some(State.Edited(member, new Edit<TState>(EditPhase.Commit, change.Apply)))
            : command is Effect<TState> effect
                ? State.Targets.Head.Map(head => IO.lift(() => effect.Run(head)).Bind(static run => run))
                : None;

    private sealed record ChosenReader(Snapshot<TState> Held) : FieldReader<TState, Option<Bound<Selection>>> {
        public override Option<Bound<Selection>> Read<T>(Field<TState, T> field)
            => field.Member.In(Held) switch {
                Bound<Key> one => Some(Form.Focused(one, one.Key, one.Name, static key => Some<Selection>(new Selection.One(Some(key))),
                    static (_, chosen) => chosen.Lead.ToFin(Fault.Of(UIReason.Missing, chosen)))),
                Bound<Option<Key>> lead => Some(Form.Focused(lead, lead.Key, lead.Name, static key => Some<Selection>(new Selection.One(key)), static (_, chosen) => FinSucc(chosen.Lead))),
                Bound<HashSet<Key>> many => Some(Form.Focused(many, many.Key, many.Name, static keys => Some<Selection>(new Selection.Many(keys)),
                    static (_, chosen) => FinSucc(chosen switch {
                        Selection.One { Chosen: var key } => toHashSet(key.ToSeq()),
                        Selection.Many { Chosen: var keys } => keys,
                    }))),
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
                        => StateShape.Of<T>() is StateShape.Choice { Items: var items } ? items.Choose(static item => item.Item is T held ? Some(held) : None) : [],
                }).Find(item => string.Equals(bound.Domain.Written(bound.Format, item), typed, StringComparison.OrdinalIgnoreCase)))
            .ToFin(Fault.Of(UIReason.Unreadable, typed))
            | (from numbers in Numbers<T>.Derived.ToFin(Fault.Of(UIReason.Unreadable, typed))
               from current in bound.Value.ToFin(Fault.Of(UIReason.Missing, bound.Key))
               let held = numbers.Read(current)
               let parts = toSeq(typed.Split(bound.Format.Culture.TextInfo.ListSeparator, StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
               from _ in guard<Error>(parts.Count == held.Count, () => Fault.Of(UIReason.Unreadable, typed))
               from parsed in parts.Zip(held).Traverse(part => bound.Format.Read(Numbers<T>.Scaled(bound.Domain).Quantity, part.Second, part.First)).As()
               from next in numbers.Written(current, parsed)
               select next);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Form {
    internal static View Control<TState>(Field<TState> field, Snapshot<TState> state) where TState : notnull => field.Read(new FormReader<TState>(state));

    internal static Bound<TInner> Focused<TOuter, TInner>(Bound<TOuter> outer, Key key, string name, Func<TOuter, Option<TInner>> read, Func<TOuter, TInner, Fin<TOuter>> write)
        where TOuter : notnull where TInner : notnull
        => new(key, name, outer.Value.Bind(read), edit => outer.Edited(edit.In(read, write))) {
            Help = outer.Help,
            Settable = outer.Settable,
            Mixed = outer.Mixed,
            Refused = outer.Refused,
            Default = outer.Default.Bind(read),
        };

    internal static Bound<HashMap<Key, float>> Sized(Key key, SessionLayout layout, Func<Func<SessionLayout, SessionLayout>, IO<Unit>> relaid)
        => new(key, nameof(SessionLayout.Sized), Some(layout.Sized), edit => IO.lift(() => edit.Change(layout.Sized)).Bind(sized => relaid(held => held with { Sized = sized }))) {
            Settable = true,
        };

    internal static Part.Drag<float> Resizer(Bound<HashMap<Key, float>> sized, Key key, string name, float length, Option<float> rest, PlotPlane.Track plane)
        => new(new Bound<float>(key, name, Some(length), edit => sized.Edited(edit.In<HashMap<Key, float>>(_ => Some(length), (lengths, next) => lengths.AddOrUpdate(key, next)))) {
            Settable = sized.Settable,
            Default = rest,
        }, Grips.Along(plane, Lens.identity<float>())) {
            Ground = CursorShape.Resizing(plane.Along),
            Gearing = Some(1f),
        };

    internal static View Arrow(int sign, Part.Press press)
        => new View.Layers {
            Style = new(StyleRole.Chevron) { Transform = sign < 0 ? Some(SKMatrix.CreateScale(-1f, 1f)) : None },
            Behavior = Behavior.None with { Part = press },
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };
}
