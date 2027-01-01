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
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FormStyle : Monoid<FormStyle> {
    public static FormStyle Empty { get; } = new();

    public Seq<Func<Disclosure, Disclosure>> Sections { get; init; }
    public Seq<Func<FieldRow, FieldRow>> Rows { get; init; }

    public FormStyle Combine(FormStyle rhs) => new() { Sections = Sections + rhs.Sections, Rows = Rows + rhs.Rows };
}

public sealed record Form<TState>(Snapshot<TState> State) : View.Component, IResults where TState : notnull {
    private sealed record Line(int Index, Row<TState> Row, View Content, Seq<Line> Children = default) {
        internal Key Key => Row.Key.IfNone(() => new Key.Position((uint)Index));
        internal Option<FieldRow> Field => Row is Field<TState> && Content is FieldRow row ? Some(row) : None;
        internal View Face => Field.Map(static row => row.Inline).IfNone(Content);
        internal Seq<Line> Details => Row is Field<TState> ? Children : [];

        internal Option<IO<Unit>> First(BuildContext context)
            => (Field.Map(static row => row.Control).IfNone(Content) is IResults results ? results.First(context) : None)
                || Children.Choose(line => line.First(context)).Head;
    }

    private sealed record Drawing(Form<TState> Owner, BuildContext Context, Option<Bound<SessionLayout>> Layout, SessionLayout Saved, Tracks Columns, Search Filter)
        : CommandReader<TState, Option<View>> {
        public override Option<View> Read(Command<TState>.Change change) => Button(change);
        public override Option<View> Read(Command<TState>.Run effect) => Button(effect);

        public override Option<View> Read<T>(Command<TState>.Choose<T> offer) {
            Snapshot<TState> state = Owner.State;
            CultureInfo culture = state.Format.Culture;
            return (from layout in Owner.Results || offer.Arrangement
                    from candidates in CommandState.Candidates(offer, state).ToOption()
                    let find = layout is Arrangement.Tabs ? Search.Everything : Filter
                    let choices = candidates.Choose(choice =>
                        from key in choice.Command.Key
                        let face = choice.Face.In(culture)
                        where find.Matches(face, culture)
                        from action in CommandState.Resolve(choice.Command, state) is CommandState<TState>.Executable ready ? Some(ready) : None
                        select (choice.Value, Key: key, Face: face, Action: action)).Strict()
                    where !choices.IsEmpty
                    select (View)Offered(offer, layout, choices)) || Button(offer);
        }

        private Option<View> Button(Command<TState> command)
            => !Searching || command.Arrangement.IsSome ? Some<View>(Toolbar<TState>.Horizontal([command], Owner.State)) : None;

        private CollectionView<T> Offered<T>(Command<TState>.Choose<T> offer, Arrangement layout,
            Seq<(T Value, Key Key, Item<T> Face, CommandState<TState>.Executable Action)> choices) where T : notnull {
            Snapshot<TState> state = Owner.State;
            Key key = offer.Key.IfNone(Handle);
            HashMap<T, (Key Key, Item<T> Face, CommandState<TState>.Executable Action)> items = toHashMap(choices.Map(static entry => (entry.Value, (entry.Key, entry.Face, entry.Action))));
            return new CollectionView<T>(Bound.ReadOnly(key, offer.Name.IfNone(key.Identifier), choices.Map(static entry => entry.Value)) with { Format = state.Format },
                item => items[item].Face, item => items[item].Key) {
                Key = key,
                Arrangement = layout,
                Find = Filter,
                Ordered = false,
                Removable = false,
                Hovered = Some((Option<T> item) => item.Bind(held => items[held].Action.Preview).IfNone(() => CommandState.CancelPreview(state))),
            }.WithSelection(None, item => items[item].Action.Run);
        }

        private FormStyle Style { get; } = Context.Style<FormStyle>();

        private bool Searching => !Filter.Terms.IsEmpty;

        private bool Opened(Key key) => Layout.IsNone || Searching || Saved.Unfolded.Contains(key);
        private Drawing Under(Row<TState> row) => this with { Filter = Filter.Unanswered(row, Owner.State.Format.Culture) };

        // --- [SECTIONS]

        internal Key Scope => Columns.Shared.IfNone(() => Context.Scope.Map<Key>(static scope => new Key.Path(scope.Path)).IfNone(Saved.Tool));

        internal (Seq<Line> Pinned, Seq<View> Sections, Seq<Line> Results) Contents() {
            Seq<(Group<TState> Group, int Index)> groups = Owner.Groups.Choose((index, group) => Owner.Shown(group) ? Some((group, index)) : None);
            Seq<Row<TState>> pinned = Saved.Pinned.IsEmpty ? [] : toSeq(groups.Bind(held => Pinned(held.Group)).DistinctBy(static field => field.Property.Key))
                .Map(static Row<TState> (field) => field);
            Seq<Line> first = Lines(pinned, Handle);
            Seq<Line> sections = groups.Choose(held => Section(held.Group, held.Index));
            Seq<View> faces = sections.Map(static line => line.Content);
            Option<Tabs> pages = Owner.Arrangement is Arrangement.Tabs tabs && !sections.IsEmpty
                ? Layout.Map(layout => Tabbed(layout, Owner.Key.IfNone(Scope), sections) with { Axis = tabs.Axis, Labels = tabs.Labels }) : None;
            return (first, pages.Map(static page => Seq<View>(page)).IfNone(() => Owner.Arrangement is Arrangement.Line && !sections.IsEmpty ? [Evenly(faces, Gap.Group)] : faces),
                first + pages.Map(page => sections.Find(line => page.Chosen.Value == Some(line.Key)).ToSeq()).IfNone(sections));

            Seq<Field<TState>> Pinned(Row<TState> row)
                => row switch {
                    Field<TState> field => (Saved.Pinned.Contains(field.Property.Key) ? Seq(field) : []) + field.Folded.Filter(Owner.Shown).ToSeq().Bind(Pinned),
                    Group<TState> group => group.Rows.Filter(Owner.Shown).Bind(Pinned),
                    Command<TState> or Display<TState> => [],
                };
        }

        internal IO<Unit> Submit(string text, Option<Seq<Line>> shown = default) {
            Search find = Search.Of(text);
            return find.Terms.IsEmpty ? unitIO : shown.Filter(_ => find == Filter).IfNone(() => (this with { Filter = find }).Contents().Results)
                .Choose(line => line.First(Context)).Head.IfNone(unitIO);
        }

        private Option<Line> Section(Group<TState> group, int index, Option<Key> owner = default) {
            Key key = group.Key.IfNone(() => owner.Fold<Key>(new Key.Position((uint)index), static (position, parent) => position.Under(parent)));
            Arrangement arrangement = group.Arrangement.IfNone(Owner.Arrangement);
            Drawing inner = Under(group);
            bool open = !group.Folded || Opened(key);
            Seq<Line> lines = inner.Lines(group.Rows, key);
            return open && inner.Searching && lines.IsEmpty ? None : Some(Shown());

            Line Shown() {
                Disclosure section = Style.Sections.Fold(new Disclosure(
                    new Heading(group.Name) {
                        Help = group.Help,
                        Role = group.Folded || arrangement is Arrangement.Gallery ? TypeRole.Heading : TypeRole.Title,
                        MaxLines = None,
                        Highlight = Filter,
                        Actions = group.On.Map(on => Form.Control(on, Owner.State)).ToSeq()
                            + (group.Actions.IsEmpty ? [] : Seq<View>(Toolbar<TState>.Horizontal(group.Actions, Owner.State))),
                    }, () => Arranged(group, arrangement, lines)) {
                    Key = key,
                    Open = Layout.Filter(_ => group.Folded).Map(held => held.Unfolded(key) with { Value = open }),
                }, static (held, change) => change(held));
                return new Line(index, group, section, section.Open.ForAll(static bound => bound.Value.IfNone(noneValue: false)) ? lines : []);
            }
        }

        private View Arranged(Group<TState> group, Arrangement arrangement, Seq<Line> lines)
            => arrangement switch {
                Arrangement.Sentence sentence => Noted(new Sentence<TState>(group, sentence, Owner.State, lines.Map(static line => (line.Index, line.Face))), lines),
                Arrangement.Frames => Noted(Framed(lines), lines),
                Arrangement.Line when group.Arrangement.IsSome => Evenly(lines.Map(line => (View)new Flex(PhysicalAxis.Vertical, Cells([line]).Flatten())), Gap.Row),
                Arrangement.Form or Arrangement.Line or Arrangement.Icons or Arrangement.List
                    or Arrangement.Table or Arrangement.Sheets or Arrangement.Gallery or Arrangement.Tabs
                    => lines.Exists(static line => line.Row.Arrangement.Exists(static layout => layout is Arrangement.Frames)) ? Noted(Framed(lines), lines)
                        : lines.Exists(static line => line.Row.Samples.IsSome) ? new Grid(Columns, Cells(lines)).Stretched(PhysicalAxis.Horizontal)
                        : FieldRow.Laid(Cells(lines), Columns),
            };

        private View Noted(View face, Seq<Line> lines) {
            Seq<Seq<View>> notes = lines.Bind(line => line.Field.Bind(row => row.Refusal(Context)).Map(note => Seq(FieldRow.Spanned(note, Columns))).ToSeq() + Cells(line.Details)).Strict();
            return notes.IsEmpty ? face : new Flex(PhysicalAxis.Vertical, face, FieldRow.Laid(notes, Columns)) { Gap = Gap.Row };
        }

        private static Flex Framed(Seq<Line> lines) {
            (Seq<(Row<TState> Row, View Face)> tracks, Seq<(Row<TState> Row, View Face)> strip) =
                lines.Map(static line => (line.Row, line.Face)).Partition(static line => line.Face is ITimelineView);
            return new Flex(PhysicalAxis.Vertical, Seq<View>(new Flex(PhysicalAxis.Horizontal, strip.Map(static line => line.Face with {
                Width = line.Row.Arrangement.Exists(static layout => layout is Arrangement.Frames) ? Sizing.Fill : Sizing.Content,
            })) { Align = UnitPoint.Center }) + tracks.Map(static line => line.Face));
        }

        // --- [LINES]

        internal Seq<Seq<View>> Cells(Seq<Line> lines)
            => lines.Bind(line => line.Field.Map(field => field.Rows(Columns, Context)).IfNone(() => [[FieldRow.Spanned(line.Face, Columns)]]) + Cells(line.Details));

        private Seq<Line> Lines(Seq<Row<TState>> rows, Key owner)
            => rows.Choose((index, row) => !Owner.Shown(row) ? None : row switch {
                Field<TState> field => Fielded(field, index),
                Command<TState> command => command.Read(Under(command)).Map(face => new Line(index, row, face)),
                Display<TState> display => Under(display).Searching ? None
                    : Owner.State.Targets.Head.Bind(state => display.View(state, None)).Map(face => new Line(index, row, face)),
                Group<TState> group => Section(group, index, owner),
            });

        private Option<Line> Fielded(Field<TState> field, int index) {
            Key key = field.Property.Key;
            string name = field.Name.IfNone(field.Property.Name);
            Drawing inner = Under(field);
            (View control, Option<View> link) = field.Read(new FieldControls<TState>(Owner, new FieldControls {
                Find = inner.Filter,
                SharedColumns = Columns.Shared,
                Results = Owner.Results,
                Hover = Owner.State.Hovered,
                Layout = Layout,
                Actions = Toolbar<TState>.Listed(field.Actions, Owner.State) + Layout.Map(held => Pinning(held.Pinned(key))).ToSeq(),
            }));
            Option<Group<TState>> folded = field.Folded.Filter(Owner.Shown);
            bool open = Opened(key);
            Seq<Line> details = folded.Filter(_ => open).ToSeq().Bind(more => inner.Lines(more.Rows, key));
            bool answers = !inner.Searching || field.Arrangement.IsSome || (Owner.Results.IsSome && field.Property.Shape is StateShape.Sequence or StateShape.Choice)
                || control.Accessibility.Value.Exists(value => inner.Filter.Matches(value, Owner.State.Format.Culture))
                || (control is Form<TState> nested && !nested.Prepared(Context).Drawing.Contents().Results.IsEmpty);
            return answers || !details.IsEmpty ? Some(Rowed()) : None;

            Line Rowed() {
                FieldRow row = (Style.Rows + DrawnAppearance.Of(field.Appearance).Rows).Fold(new FieldRow(name, control) {
                    Key = key,
                    Help = field.Help,
                    Refused = control.Accessibility.Refused || Owner.State.Refused.Find(key),
                    ReplacesLabel = true,
                    Placement = LabelPlacement.Of(field.Kind, Owner.Results || field.Arrangement),
                    Tools = [
                        .. link.ToSeq(),
                        .. (from more in folded
                           from held in Layout
                           let chevron = Buttons.Disclosure(open, Some(held.Unfolded(key).Write(EditPhase.Commit, !open)), new Key.Named(nameof(Field<>.Folded)).Under(key), name)
                           select open || more.Rows.Exists(Owner.Configured) ? chevron.WithState(StyleState.Changed) : chevron).ToSeq(),
                        .. field.Action.Filter(action => Owner.Shown(action.Command)).Map(action => {
                            View button = action.Command.Button(Owner.State);
                            return Owner.State.Targets.Exists(action.Active) ? button.WithState(StyleState.Chosen) : new Layers(button) { Style = StyleRole.Actions };
                        }).ToSeq(),
                    ],
                    Highlight = Filter,
                    Quiet = Owner.State.Held.Exists(active => active != key),
                }, static (held, change) => change(held));
                return new Line(index, field, row, details);
            }
        }

        private Command<Unit> Pinning(Bound<bool> pinned) {
            bool held = pinned.Value.IfNone(noneValue: false);
            return Row.Run<Unit>(Readout.Words.Write(Context.Format.Culture, held ? "Unpin" : "Pin"), _ => pinned.Write(EditPhase.Commit, !held)) with {
                Key = new Key.Named(nameof(SessionLayout.Pinned)).Under(pinned.Key),
            };
        }
    }

    private readonly Option<Seq<Group<TState>>> _groups;

    public Seq<Group<TState>> Groups { get => _groups.IfNone(Group.Derived<TState>); init => _groups = Some(value); }
    public Arrangement Arrangement { get; init; } = new Arrangement.Form();
    public Search Filter { get; init; } = Search.Everything;
    public Option<Arrangement> Results { get; init; }
    public Option<bool> Searchable { get; init; }
    public Option<Key> SharedColumns { get; init; }
    internal HashSet<Type> Within { get; init; } = [typeof(TState)];

    public Form(Snapshot<TState> state, params Seq<Group<TState>> groups) : this(state) => Groups = groups;

    private (Drawing Drawing, Option<(float Least, float Most)> Reach, Option<float> Sized) Prepared(BuildContext context) {
        Option<Bound<SessionLayout>> layout = context.Layout.Filter(static held => held.Settable);
        SessionLayout saved = layout.Bind(static held => held.Value).IfNone(static () => new SessionLayout(Handle));
        Option<Key> shared = SharedColumns || Key;
        Option<(float Least, float Most)> reach = FieldRow.Reach(context);
        Option<float> sized = from key in shared from limits in reach from width in saved.Sized.Find(key) select float.Clamp(width, limits.Least, limits.Most);
        return (new Drawing(this, context, layout, saved, FieldRow.Columns(context, shared, sized), Filter), reach, sized);
    }

    internal Func<string, IO<Unit>> First(BuildContext context) => text => Prepared(context).Drawing.Submit(text);
    Option<IO<Unit>> IResults.First(BuildContext context) => Prepared(context).Drawing.Contents().Results.Choose(line => line.First(context)).Head;

    public override View Build(BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        bool root = Within.Count is 1;
        (Drawing prepared, Option<(float Least, float Most)> reach, Option<float> sized) = Prepared(context);
        Option<Bound<SessionLayout>> layout = prepared.Layout;
        Tracks columns = prepared.Columns;
        Option<Bound<string>> query = root && Searchable.IfNone(() => _groups.IsNone && Groups.Count > 1)
            ? layout.Map(held => held.Query(prepared.Scope) with {
                Name = Readout.Words.Write(culture, "Search"),
                Format = State.Format,
            }) : None;
        Drawing drawing = query.IsSome ? prepared with { Filter = Search.Everything.With(query) } : prepared;
        (Seq<Line> Pinned, Seq<View> Sections, Seq<Line> Results) shown = drawing.Contents();
        Seq<Seq<View>> pinned = drawing.Cells(shown.Pinned).Strict();
        View body = new Flex(PhysicalAxis.Vertical, [
            .. query.Field.Map(entry => entry with { Submitted = Some<Func<string, IO<Unit>>>(text => drawing.Submit(text, shown.Results)) }).ToSeq(),
            .. pinned.IsEmpty ? [] : Seq<View>(new Flex(PhysicalAxis.Vertical,
                new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Pin) { States = [StyleState.Chosen] } }) { Style = StyleRole.Header },
                FieldRow.Laid(pinned, columns)) {
                Key = new Key.Named(nameof(SessionLayout.Pinned)),
            }),
            .. shown.Sections.IsEmpty && pinned.IsEmpty ? query.Unfound(culture).ToSeq() : shown.Sections,
        ]) {
            Gap = Gap.Group,
            Width = Sizing.Fill,
            Accessibility = new() { Role = AccessibilityRole.Group },
        };
        return (from held in layout
                from key in columns.Shared
                from limits in reach
                where root
                let rest = float.Clamp(FieldRow.Rest(context), limits.Least, limits.Most)
                let current = sized.IfNone(rest)
                let extent = new Sizing.Fixed(new StyleLength { Icons = 1f })
                select new Layers(body, new Layers(Empty, new ResizeHandle(held.Sized(key), key, current, limits) {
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

    private bool Configured(Row<TState> row)
        => Shown(row) && row switch {
            Field<TState> field => field.Property.In(State).IsConfigured,
            Group<TState> group => group.Rows.Exists(Configured),
            Command<TState> or Display<TState> => false,
        };

    // --- [SECTIONS]

    private static Flex Evenly(Seq<View> views, Gap gap)
        => new(PhysicalAxis.Horizontal, views.Map(view => view with { Width = new Sizing.Share(Fraction.Clamped(1f / views.Count)) })) { Gap = gap };

    private static Tabs Tabbed(Bound<SessionLayout> layout, Key owner, Seq<Line> sections) {
        Key tabset = new Key.Named(nameof(Tabs)).Under(owner);
        Seq<Destination> tabs = sections.Map(static line => new Destination(line.Key, new Item<Key>(line.Row.Name.IfNone(line.Key.Identifier)), () => line.Content)).Strict();
        Seq<Key> keys = tabs.Map(static tab => tab.Key).Strict();
        return new(tabs, layout.Setting(tabset, nameof(Tabs),
            held => keys.Find(key => held.Unfolded.Contains(key.Under(tabset))) || keys.Head,
            (held, key) => held with { Unfolded = held.Unfolded.Filter(found => !found.Within(tabset)).TryAdd(key.Under(tabset)) }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Form {
    public static View Control<TState>(Field<TState> field, Snapshot<TState> state) where TState : notnull
        => field.Read(new FieldControls<TState>(new Form<TState>(state), new FieldControls { Hover = state.Hovered })).Control;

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
            Accessibility = new() { Role = AccessibilityRole.Status, StatusText = error.Message },
        };
}
