using System.ComponentModel;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Controls.Timelines;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Changes to the sections and rows of every form below a view, each taking what the form made and returning it changed")]
public sealed record FormStyle : Monoid<FormStyle> {
    public static FormStyle Empty { get; } = new();

    public Seq<Func<Disclosure, Disclosure>> Sections { get; init; }
    public Seq<Func<FieldRow, FieldRow>> Rows { get; init; }

    public FormStyle Combine(FormStyle rhs) => new() { Sections = Sections + rhs.Sections, Rows = Rows + rhs.Rows };
}

[Description("Editor of every field a record states, or of the groups given in their place")]
public sealed record Form<TState>(Snapshot<TState> State) : View.Component where TState : notnull {
    private readonly Option<Seq<Group<TState>>> _groups;

    public Form(Snapshot<TState> state, params Seq<Group<TState>> groups) : this(state) => Groups = groups;

    public Seq<Group<TState>> Groups { get => _groups.IfNone(Group.Derived<TState>); init => _groups = Some(value); }
    public Arrangement Arrangement { get; init; } = new Arrangement.Form();
    [Description("Words the rows answer. The form offers its own field for them where it is searchable")]
    public Search Filter { get; init; } = Search.Everything;
    [Description("How lists and choices lay out what a search finds, in place of their own arrangement")]
    public Option<Arrangement> Results { get; init; }
    [Description("Whether the form shows a search field. Unstated, it shows one over the groups it derived from a record of several")]
    public Option<bool> Searchable { get; init; }
    [Description("Forms naming one key line their labels up in one column, which a person can resize")]
    public Option<Key> SharedColumns { get; init; }
    internal HashSet<Type> Within { get; init; } = [typeof(TState)];

    public override View Build(BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        bool root = Within.Count is 1;
        Option<Bound<SessionLayout>> layout = context.Layout.Filter(static held => held.Settable);
        SessionLayout saved = layout.Bind(static held => held.Value).IfNone(static () => new SessionLayout(View.Handle));
        Option<Key> shared = SharedColumns || Key;
        Option<Axis> reach = FieldRow.Reach(context);
        Option<float> sized = from key in shared from axis in reach from width in saved.Sized.Find(key) select axis.Constrained(width);
        Tracks columns = FieldRow.Columns(context, shared, sized);
        Option<Bound<string>> query = root && Searchable.IfNone(() => _groups.IsNone && Groups.Count > 1)
            ? layout.Map(held => held.Query(shared.IfNone(static () => new Key.Named(typeof(TState).Name))) with {
                Name = Readout.Words.Write(culture, "Search"),
                Format = State.Format,
            }) : None;
        Search filter = query.Bind(static held => held.Value).Map(static text => Search.Of(text)).IfNone(Filter);
        Drawing drawing = new(this, context, layout, saved, columns, filter);
        Seq<(Group<TState> Group, Key Key)> groups = Groups.Map((group, index) => (Group: group, Key: group.Key.IfNone(() => new Key.Position((uint)index))))
            .Filter(held => Shown(held.Group)).Strict();
        Seq<Seq<View>> pinned = drawing.Cells(drawing.Lines(PinnedFields(groups.Map(static held => held.Group), saved.Pinned)
            .Map(static Row<TState> (field) => field), View.Handle)).Strict();
        Seq<(Key Key, string Name, View Section)> sections = groups.Choose(held => drawing.Section(held.Group, held.Key)
            .Map(section => (held.Key, Name: held.Group.Name.IfNone(held.Key.Identifier), Section: section))).Strict();
        View body = new Flex(PhysicalAxis.Vertical, [
            .. query.Field.ToSeq(),
            .. pinned.IsEmpty ? [] : Seq<View>(new Flex(PhysicalAxis.Vertical,
                new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Pin) { States = [StyleState.Chosen] } }) { Style = StyleRole.Header },
                FieldRow.Laid(pinned, columns)) {
                Key = new Key.Named(nameof(SessionLayout.Pinned)),
            }),
            .. (sections.IsEmpty, Arrangement) switch {
                (true, _) => pinned.IsEmpty ? query.Unfound(culture).ToSeq() : [],
                (false, Arrangement.Line) => Seq<View>(Evenly(sections.Map(static held => held.Section), Gap.Group)),
                (false, Arrangement.Tabs) => layout.Map<View>(held => Tabbed(held, sections)).ToSeq() + (layout.IsSome ? [] : sections.Map(static held => held.Section)),
                (false, Arrangement.Form or Arrangement.Icons or Arrangement.List or Arrangement.Outline or Arrangement.Table
                    or Arrangement.Frames or Arrangement.Gallery or Arrangement.Sheets or Arrangement.Sentence) => sections.Map(static held => held.Section),
            },
        ]) {
            Gap = Gap.Group,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        return (from held in layout
                from key in shared
                from axis in reach
                where root
                let rest = axis.Constrained(FieldRow.Rest(context))
                let current = sized.IfNone(rest)
                let extent = new Sizing.Fixed(new StyleLength { Icons = 1f })
                select new Layers(body, new Layers(Empty, new ResizeHandle(held.Sized(key), key, current, new PlotPlane.Track(PhysicalAxis.Horizontal, axis)) {
                    Name = Readout.Words.Write(culture, "Labels.Resize"),
                    Rest = rest,
                    BoxSizing = new BoxSizing(extent, extent),
                }) {
                    Align = UnitPoint.Trailing,
                    BoxSizing = new BoxSizing(new Sizing.Fixed(new StyleLength(current)), Sizing.Fill),
                }).Stretched(PhysicalAxis.Horizontal)).IfNone(body);
    }

    // --- [ROWS]

    internal bool Shown(Row<TState> row) => State.Targets.ForAll(row.Shown);

    internal Seq<Field<TState>> PinnedFields(Seq<Group<TState>> shown, HashSet<Key> pinned) {
        return pinned.IsEmpty ? [] : toSeq(shown.Bind(Pinned).DistinctBy(static field => field.Property.Key));

        Seq<Field<TState>> Pinned(Row<TState> row)
            => row switch {
                Field<TState> field => (pinned.Contains(field.Property.Key) ? Seq(field) : []) + field.Folded.Filter(Shown).ToSeq().Bind(Pinned),
                Group<TState> group => group.Rows.Filter(Shown).Bind(Pinned),
                Command<TState> or Display<TState> => [],
            };
    }

    [Description("Runs the first choice or item that answers the filter, in the order a person sees them")]
    internal Option<IO<Unit>> First(BuildContext context) {
        Seq<Field<TState>> pinned = PinnedFields(Groups.Filter(Shown), context.Layout.Bind(static held => held.Value).Map(static held => held.Pinned).IfNone([]));
        return new FirstResult<TState>(this, Filter, context.Format.Culture).Of(pinned.Map(static Row<TState> (field) => field) + Groups.Map(static Row<TState> (group) => group));
    }

    private bool Configured(Row<TState> row)
        => Shown(row) && row switch {
            Field<TState> field => field.Property.In(State).IsConfigured,
            Group<TState> group => group.Rows.Exists(Configured),
            Command<TState> or Display<TState> => false,
        };

    internal static Fin<Seq<(T Value, Key Key, Item<T> Face, CommandState<TState>.Executable Action)>> Choices<T>(
        Command<TState>.Choose<T> offer, Snapshot<TState> state, Search find, CultureInfo culture) where T : notnull
        => CommandState.Candidates(offer, state).Map(choices => choices.Choose(choice =>
            from key in choice.Command.Key
            let face = choice.Face.In(culture)
            where find.Matches(face, culture)
            from action in CommandState.Resolve(choice.Command, state) is CommandState<TState>.Executable ready ? Some(ready) : None
            select (choice.Value, key, face, action)));

    // --- [SECTIONS]

    private static Flex Evenly(Seq<View> views, Gap gap)
        => new(PhysicalAxis.Horizontal, views.Map(view => view with {
            BoxSizing = view.BoxSizing with { Width = new Sizing.Share(Fraction.Clamped(1f / views.Count)) },
        })) { Gap = gap };

    private Tabs Tabbed(Bound<SessionLayout> layout, Seq<(Key Key, string Name, View Section)> sections) {
        Key tabset = new Key.Named(nameof(Tabs)).Under((Key || SharedColumns).IfNone(static () => new Key.Named(typeof(TState).Name)));
        Seq<Key> keys = sections.Map(static section => section.Key).Strict();
        return new(sections.Map(static section => new Destination(section.Key, new Item<Key>(section.Name), () => section.Section)), layout.Setting(tabset, nameof(Tabs),
            held => keys.Find(key => held.Unfolded.Contains(key.Under(tabset))) || keys.Head,
            (held, key) => held with { Unfolded = held.Unfolded.Filter(found => !found.Within(tabset)).TryAdd(key.Under(tabset)) }));
    }

    private sealed record Line(int Index, Row<TState> Row, View Face) {
        internal Option<FieldRow> Field { get; init; }
        internal Seq<Line> Details { get; init; }
    }

    private sealed record Drawing(Form<TState> Owner, BuildContext Context, Option<Bound<SessionLayout>> Layout, SessionLayout Saved, Tracks Columns, Search Filter) {
        private FormStyle Style { get; } = Context.Style<FormStyle>();
        private Snapshot<TState> State => Owner.State;
        private CultureInfo Culture => Context.Format.Culture;
        private bool Searching => !Filter.Terms.IsEmpty;

        private bool Opened(Key key) => Layout.IsNone || Searching || Saved.Unfolded.Contains(key);

        private Drawing Under(Row<TState> row) => this with { Filter = Filter.Unanswered(row, Culture) };

        internal Option<View> Section(Group<TState> group, Key key) {
            Arrangement arrangement = group.Arrangement.IfNone(Owner.Arrangement);
            Drawing inner = Under(group);
            bool open = !group.Folded || Opened(key);
            Option<Seq<Line>> found = open && inner.Searching ? Some(inner.Lines(group.Rows, key)) : None;
            return found.Exists(static lines => lines.IsEmpty) ? None : Some<View>(Style.Sections.Fold(new Disclosure(
                new Heading(group.Name) {
                    Help = group.Help,
                    Role = group.Folded || arrangement is Arrangement.Gallery ? TypeRole.Heading : TypeRole.Title,
                    MaxLines = None,
                    Highlight = Filter,
                    Actions = group.On.Map(on => Form.Control(on, State)).ToSeq()
                        + (group.Actions.IsEmpty ? [] : Seq<View>(Toolbar<TState>.Horizontal(group.Actions, State))),
                }, () => Arranged(group, arrangement, found.IfNone(() => inner.Lines(group.Rows, key)))) {
                Key = key,
                Open = Layout.Filter(_ => group.Folded).Map(held => held.Unfolded(key) with { Value = open }),
            }, static (section, change) => change(section)));
        }

        private View Arranged(Group<TState> group, Arrangement arrangement, Seq<Line> lines)
            => arrangement switch {
                Arrangement.Sentence sentence => Noted(new Sentence<TState>(group, sentence, State, lines.Map(static line => (line.Index, line.Face))), lines),
                Arrangement.Frames => Noted(Framed(lines), lines),
                Arrangement.Line when group.Arrangement.IsSome => Evenly(lines.Map(line => (View)new Flex(PhysicalAxis.Vertical, Cells([line]).Flatten())), Gap.Row),
                Arrangement.Form or Arrangement.Line or Arrangement.Icons or Arrangement.List or Arrangement.Outline
                    or Arrangement.Table or Arrangement.Sheets or Arrangement.Gallery or Arrangement.Tabs
                    => lines.Exists(static line => line.Row.Arrangement.Exists(static layout => layout is Arrangement.Frames)) ? Noted(Framed(lines), lines)
                        : lines.Exists(static line => line.Row.Samples.IsSome) ? new Grid(Columns, Cells(lines)).Stretched(PhysicalAxis.Horizontal)
                        : FieldRow.Laid(Cells(lines), Columns),
            };

        private View Noted(View face, Seq<Line> lines) {
            Seq<Seq<View>> notes = lines.Bind(line => line.Field.Bind(static row => row.Refusal).Map(note => Seq(FieldRow.Spanned(note, Columns))).ToSeq() + Cells(line.Details)).Strict();
            return notes.IsEmpty ? face : new Flex(PhysicalAxis.Vertical, face, FieldRow.Laid(notes, Columns)) { Gap = Gap.Row };
        }

        private static Flex Framed(Seq<Line> lines) {
            (Seq<Line> tracks, Seq<Line> strip) = lines.Partition(static line => line.Face is ITimelineView);
            return new Flex(PhysicalAxis.Vertical, Seq<View>(new Flex(PhysicalAxis.Horizontal, strip.Map(static line => line.Face with {
                BoxSizing = line.Face.BoxSizing with { Width = line.Row.Arrangement.Exists(static layout => layout is Arrangement.Frames) ? Sizing.Fill : Sizing.Content },
            })) { Align = UnitPoint.Center }) + tracks.Map(static line => line.Face));
        }

        // --- [LINES]

        internal Seq<Seq<View>> Cells(Seq<Line> lines)
            => lines.Bind(line => line.Field.Map(field => field.Rows(Columns, Context)).IfNone(() => [[FieldRow.Spanned(line.Face, Columns)]]) + Cells(line.Details));

        internal Seq<Line> Lines(Seq<Row<TState>> rows, Key owner)
            => rows.Map(static (row, index) => (Row: row, Index: index)).Filter(held => Owner.Shown(held.Row))
                .Choose(held => Lined(held.Row, held.Index, new Key.Position((uint)held.Index).Under(owner))).Strict();

        private Option<Line> Lined(Row<TState> row, int index, Key position)
            => row switch {
                Field<TState> field => Fielded(field, index),
                Command<TState> command => command.Read(new Commands(this)).Map(face => new Line(index, row, face)),
                Display<TState> display => Under(display).Searching ? None
                    : State.Targets.Head.Bind(state => display.View(state, None)).Map(face => new Line(index, row, face)),
                Group<TState> group => Section(group, group.Key.IfNone(position)).Map(face => new Line(index, row, face)),
            };

        private Option<Line> Fielded(Field<TState> field, int index) {
            Key key = field.Property.Key;
            string name = field.Name.IfNone(field.Property.Name);
            Drawing inner = Under(field);
            (View control, Option<View> link) = field.Read(new FieldControls<TState>(Owner with { Filter = inner.Filter, SharedColumns = Columns.Shared }) {
                Layout = Layout,
                Actions = Toolbar<TState>.Listed(field.Actions, State) + Layout.Map(held => Pinning(held.Pinned(key))).ToSeq(),
            });
            Option<Group<TState>> folded = field.Folded.Filter(Owner.Shown);
            bool open = Opened(key);
            Seq<Line> details = folded.Filter(_ => open).ToSeq().Bind(more => inner.Lines(more.Rows, key)).Strict();
            bool answers = !inner.Searching || field.Arrangement.IsSome || (Owner.Results.IsSome && field.Property.Shape is StateShape.Sequence or StateShape.Choice)
                || control.Spoken.Value.Exists(value => inner.Filter.Matches(value.Spoken(Context.Format), Culture));
            return answers || !details.IsEmpty ? Some(Rowed()) : None;

            Line Rowed() {
                FieldRow row = (Style.Rows + RowAppearance.Of(field).Rows).Fold(new FieldRow(name, control) {
                    Key = key,
                    Help = field.Help,
                    Refused = State.Refused.Find(key),
                    Validation = ValidationPlacement.Inline,
                    Placement = LabelPlacement.Of(field.Kind, Owner.Results || field.Arrangement),
                    Tools = [
                        .. link.ToSeq(),
                        .. (from more in folded
                           from held in Layout
                           let chevron = DisclosureState.Of(open).Drawn(Some(held.Unfolded(key).Write(EditPhase.Commit, !open)), new Key.Named(nameof(Field<>.Folded)).Under(key), name)
                           select open || more.Rows.Exists(Owner.Configured) ? chevron.WithState(StyleState.Changed) : chevron).ToSeq(),
                        .. field.Action.Filter(action => Owner.Shown(action.Command)).Map(action => {
                            View button = action.Command.Button(State);
                            return State.Targets.Exists(action.Active) ? button.WithState(StyleState.Chosen) : new Layers(button) { Style = StyleRole.Actions };
                        }).ToSeq(),
                    ],
                    Highlight = Filter,
                    Quiet = State.Held.Exists(active => active != key),
                }, static (held, change) => change(held));
                return new Line(index, field, row.Inline) { Field = row, Details = details };
            }
        }

        private Command<Unit> Pinning(Bound<bool> pinned) {
            bool held = pinned.Value.IfNone(noneValue: false);
            return Row.Run<Unit>(Readout.Words.Write(Culture, held ? "Unpin" : "Pin"), _ => pinned.Write(EditPhase.Commit, !held)) with {
                Key = new Key.Named(nameof(SessionLayout.Pinned)).Under(pinned.Key),
            };
        }

        // --- [COMMANDS]

        private sealed record Commands(Drawing Drawing) : CommandReader<TState, Option<View>> {
            public override Option<View> Read(Command<TState>.Change change) => Button(change);

            public override Option<View> Read(Command<TState>.Run effect) => Button(effect);

            public override Option<View> Read<T>(Command<TState>.Choose<T> offer) {
                Drawing inner = Drawing.Under(offer);
                return (Drawing.Owner.Results || offer.Arrangement).Bind(layout => Choices(offer, Drawing.State, layout is Arrangement.Tabs ? Search.Everything : inner.Filter, Drawing.Culture)
                    .ToOption().Map(static entries => entries.Strict()).Filter(static entries => !entries.IsEmpty)
                    .Map<View>(choices => Offered(offer, layout, choices, inner.Filter))) || Button(offer);
            }

            private Option<View> Button(Command<TState> command)
                => !Drawing.Under(command).Searching || command.Arrangement.IsSome ? Some<View>(Toolbar<TState>.Horizontal([command], Drawing.State)) : None;

            private CollectionView<(Key Key, T Value)> Offered<T>(Command<TState>.Choose<T> offer, Arrangement layout,
                Seq<(T Value, Key Key, Item<T> Face, CommandState<TState>.Executable Action)> choices, Search find) where T : notnull {
                Snapshot<TState> state = Drawing.State;
                Key key = offer.Key.IfNone(View.Handle);
                StateScope<(Key Key, T Value), T> scope = new(static item => Some(item.Value));
                HashMap<Key, (Item<T> Face, CommandState<TState>.Executable Action)> byKey = toHashMap(choices.Map(static entry => (entry.Key, (entry.Face, entry.Action))));
                return new CollectionView<(Key Key, T Value)>(Bound.ReadOnly(key, offer.Name.IfNone(key.Identifier), choices.Map(static entry => (entry.Key, entry.Value))) with { Format = state.Format },
                    item => byKey[item.Key].Face.Under(scope), static item => item.Key) {
                    Key = key,
                    Arrangement = layout,
                    Find = find,
                    Ordered = false,
                    Removable = false,
                    Hovered = Some((Option<(Key Key, T Value)> item) => item.Bind(held => byKey[held.Key].Action.Preview).IfNone(() => CommandState.CancelPreview(state))),
                }.WithSelection(None, item => byKey[item.Key].Action.Run);
            }
        }
    }
}

internal sealed record FirstResult<TState>(Form<TState> Form, Search Filter, CultureInfo Culture) : FieldReader<TState, Option<IO<Unit>>> where TState : notnull {
    private sealed record Chosen(FirstResult<TState> Result) : CommandReader<TState, Option<IO<Unit>>> {
        public override Option<IO<Unit>> Read(Command<TState>.Change change) => None;

        public override Option<IO<Unit>> Read(Command<TState>.Run effect) => None;

        public override Option<IO<Unit>> Read<T>(Command<TState>.Choose<T> offer)
            => Form<TState>.Choices(offer, Result.Form.State, Result.Filter, Result.Culture).ToOption().Bind(static choices => choices.Head.Map(static choice => choice.Action.Run));
    }

    internal Option<IO<Unit>> Of(Seq<Row<TState>> rows)
        => rows.Filter(Form.Shown).Choose(row => {
            FirstResult<TState> inner = this with { Filter = Filter.Unanswered(row, Culture) };
            return row switch {
                Group<TState> group => inner.Of(group.Rows),
                Field<TState> field => field.Read(inner) || field.Folded.Filter(Form.Shown).Bind(more => inner.Of(more.Rows)),
                Command<TState> command => command.Read(new Chosen(inner)),
                Display<TState> => Option<IO<Unit>>.None,
            };
        }).Head;

    public override Option<IO<Unit>> Read<T>(Field<TState, T> field) => None;

    public override Option<IO<Unit>> Read<T>(Items<TState, T> items)
        => from activate in items.Activated
           from target in Form.State.Targets.Head
           from values in items.Member.In(Form.State).Value
           let held = values.Filter(item => items.Holds(target, item))
           from found in items.Matched.Bind(matched => held.Filter(item => matched(target, item).IsSome).Ranked(item => matched(target, item)).Head)
               || held.Find(item => Filter.Matches(items.Face(target, item).In(Culture), Culture))
           select activate(target, found);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Form {
    public static View Control<TState>(Field<TState> field, Snapshot<TState> state) where TState : notnull => field.Read(new FieldControls<TState>(new Form<TState>(state))).Control;

    public static View Control<T>(Bound<T> value, Option<ControlKind> kind = default, Option<Arrangement> arrangement = default,
        Option<Func<T, Item<T>>> face = default) where T : notnull
        => new FieldControls().Build(value, kind, arrangement, face).Control;

    public static FieldRow Row<T>(Bound<T> value, Option<ControlKind> kind = default, Option<Arrangement> arrangement = default,
        Option<Func<T, Item<T>>> face = default, Option<Key> sharedColumns = default) where T : notnull
        => new(value.Name, new FieldControls { SharedColumns = sharedColumns }.Build(value, kind, arrangement, face).Control) {
            Key = value.Key,
            Help = value.Help,
            Refused = value.Refused,
            Placement = LabelPlacement.Of(kind, arrangement),
            SharedColumns = sharedColumns,
        };

    public static View.Text Refusal(Key key, Error error)
        => new(error.Message) {
            Key = Slots.Refusal.Under(key),
            Role = TypeRole.Note,
            Style = new(StyleRole.Caption) { States = [StyleState.Refused] },
            Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Polite, StatusText = error.Message },
        };
}
