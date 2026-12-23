using System.Globalization;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Sequences;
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

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Form<TState>(Snapshot<TState> State, params Seq<Group<TState>> Groups) : View.Component where TState : notnull {
    internal FieldControls Controls { get; init; } = new();
    public required SessionLayout Layout { get; init => (field, Controls) = (value, Controls with { Layout = value }); }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get => Controls.Relaid; init => Controls = Controls with { Relaid = value }; }
    internal Option<Arrangement> Results { get => Controls.Results; init => Controls = Controls with { Results = value }; }
    public Search Filter { get => Controls.Find; init => Controls = Controls with { Find = value }; }
    public Option<Key> Labels { get => Controls.Labels; init => Controls = Controls with { Labels = value }; }
    public Arrangement Arrangement { get; init; } = new Arrangement.Form();
    public ValidationPlacement Validation { get => Controls.Validation; init => Controls = Controls with { Validation = value }; }
    public bool Divided { get => Controls.Divided; init => Controls = Controls with { Divided = value }; }
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get => Controls.Pictures; init => Controls = Controls with { Pictures = value }; }
    internal HashSet<Type> Within { get; init; } = [typeof(TState)];

    public override View Drawn(Context context) {
        Option<Key> shared = Labels || Key;
        Option<Axis> reach = FieldRow.Reach(context);
        Option<float> sized = from key in shared from axis in reach from width in Layout.Sized.Find(key) select axis.Constrained(width);
        Tracks columns = FieldRow.Columns(context, shared, sized);
        Seq<(Group<TState> Group, Key Key)> groups = Groups.Map((group, index) => (Group: group, Key: group.Key.IfNone(() => new Key.Position((uint)index))))
            .Filter(held => Shown(held.Group)).Strict();
        Seq<Seq<View>> pinned = PinnedFields(groups.Map(static held => held.Group)).Bind(field => Cells(field, columns, context)).Strict();
        Seq<(Key Key, string Name, View Section)> sections = groups.Choose(held => Sectioned(held.Group, held.Key, columns, context)
            .Map(section => (held.Key, Name: held.Group.Name.IfNone(held.Key.Identifier), Section: section))).Strict();
        View body = new Flex(PhysicalAxis.Vertical, [
            .. pinned.IsEmpty ? [] : Seq<View>(new Flex(PhysicalAxis.Vertical,
                new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Pin) { States = [StyleState.Chosen] } }) { Style = new(StyleRole.Header) },
                FieldRow.Laid(pinned, columns)) {
                Key = new Key.Named(nameof(SessionLayout.Pinned)),
            }),
            .. sections.IsEmpty ? [] : Arrangement switch {
                Arrangement.Line => Seq<View>(Evenly(sections.Map(static held => held.Section), Gap.Group)),
                Arrangement.Tabs => Seq<View>(Tabbed(sections)),
                Arrangement.Form or Arrangement.Icons or Arrangement.List or Arrangement.Outline or Arrangement.Table
                    or Arrangement.Frames or Arrangement.Gallery or Arrangement.Sheets or Arrangement.Sentence => sections.Map(static held => held.Section),
            },
        ]) {
            Gap = Gap.Group,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        return (from key in shared
                from axis in reach
                where Within.Count is 1
                let plane = new PlotPlane.Track(PhysicalAxis.Horizontal, axis)
                let rest = axis.Constrained(FieldRow.Rest(context))
                let current = sized.IfNone(rest)
                let extent = new Sizing.Fixed(new Metric.Icons(1f))
                let handle = (Form.Resizer(Form.Sized(key, Layout, Relaid), key, nameof(Labels), current, Some(rest), plane) with {
                    Face = static (_, _) => new Layers { Style = new(StyleRole.Grip) }.Grown(),
                }).Drawn(plane) with { BoxSizing = new BoxSizing(extent, extent) }
                select new Layers(body, new Layers(Empty, handle) {
                    Align = UnitPoint.Trailing,
                    BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(current)), Sizing.Fill),
                }).Stretched(PhysicalAxis.Horizontal)).IfNone(body);
    }

    // --- [SECTIONS]

    private static Flex Evenly(Seq<View> views, Gap gap)
        => new(PhysicalAxis.Horizontal, views.Map(view => view with {
            BoxSizing = view.BoxSizing with { Width = new Sizing.Share(Fraction.Clamped(1f / views.Count)) },
        })) { Gap = gap };

    private Tabs Tabbed(Seq<(Key Key, string Name, View Section)> sections) {
        Key tabset = new Key.Named(nameof(Tabs)).Under((Key || Labels).IfNone(Layout.Tool));
        Seq<Key> keys = sections.Map(static section => section.Key).Strict();
        HashMap<Key, (string Name, View Section)> tabs = toHashMap(sections.Map(static section => (section.Key, (section.Name, section.Section))));
        return new(keys, key => new Item<Key>(tabs[key].Name), Form.LayoutValue(tabset, nameof(Tabs), Layout, Relaid,
            layout => keys.Find(key => layout.Unfolded.Contains(key.Under(tabset))) || keys.Head,
            (layout, key) => layout with { Unfolded = layout.Unfolded.Filter(found => !found.Within(tabset)).TryAdd(key.Under(tabset)) })) {
            Content = Some<Func<Key, View>>(key => tabs[key].Section),
        };
    }

    private Option<View> Sectioned(Group<TState> group, Key key, Tracks columns, Context context) {
        bool open = !group.Folded || Layout.Unfolded.Contains(key) || !Filter.Terms.IsEmpty;
        Arrangement arrangement = group.Arrangement.IfNone(Arrangement);
        Form<TState> kept = this with { Filter = Narrowed(group, context.Format.Culture) };
        Option<Seq<(int Index, Row<TState> Row, Seq<Seq<View>> Cells)>> matches = open && !kept.Filter.Terms.IsEmpty ? Some(Projected()) : None;
        return matches.Exists(static rows => rows.IsEmpty) ? None : Some<View>(new Section(
            new Heading(group.Name) {
                Help = group.Help,
                Role = group.Folded || arrangement is Arrangement.Gallery ? TypeRole.Heading : TypeRole.Title,
                MaxLines = None,
                Highlight = Filter,
                Actions = group.On.Map(on => Form.Control(on, State)).ToSeq()
                    + (group.Actions.IsEmpty ? [] : Seq<View>(Strip<TState>.Horizontal(group.Actions, State))),
            }, () => Body(matches.IfNone(Projected))) {
            Key = key,
            Divided = Divided,
            Open = group.Folded ? Some(Form.Unfolded(key, Layout, Relaid) with { Value = Some(open) }) : None,
        });

        Seq<(int Index, Row<TState> Row, Seq<Seq<View>> Cells)> Projected()
            => group.Rows.Map(static (row, index) => (Row: row, Index: index)).Filter(held => Shown(held.Row))
                .Map(held => (held.Index, held.Row, Cells: kept.Cells(held.Row, new Key.Position((uint)held.Index).Under(key), columns, context)))
                .Filter(static held => !held.Cells.IsEmpty).Strict();

        View Body(Seq<(int Index, Row<TState> Row, Seq<Seq<View>> Cells)> rows) {
            Seq<Seq<View>> cells = rows.Bind(static row => row.Cells);
            return arrangement switch {
                Arrangement.Sentence sentence => WithDetails(Sentence(group, sentence, rows, context), rows, columns),
                Arrangement.Frames => WithDetails(Framed(rows), rows, columns),
                Arrangement.Line when group.Arrangement.IsSome => Evenly(rows.Map(static row => (View)new Flex(PhysicalAxis.Vertical, row.Cells.Flatten())), Gap.Row),
                Arrangement.Form or Arrangement.Line or Arrangement.Icons or Arrangement.List or Arrangement.Outline
                    or Arrangement.Table or Arrangement.Sheets or Arrangement.Gallery or Arrangement.Tabs
                    => rows.Exists(static row => row.Row.Arrangement.Exists(static layout => layout is Arrangement.Frames)) ? WithDetails(Framed(rows), rows, columns)
                        : rows.Exists(static row => row.Row is Field<TState> { Steps.IsSome: true }) ? new Grid(columns, cells).Stretched(PhysicalAxis.Horizontal)
                        : FieldRow.Laid(cells, columns),
            };
        }
    }

    private static View WithDetails(View face, Seq<(int Index, Row<TState> Row, Seq<Seq<View>> Cells)> rows, Tracks columns) {
        Seq<Seq<View>> notes = rows.Bind(static row => row.Cells.Head.Map(static cells => cells.Init.Filter(static cell => cell.Spoken.Role == Some(AccessRole.Status)))
            .Filter(static cells => !cells.IsEmpty).ToSeq() + row.Cells.Tail).Strict();
        return notes.IsEmpty ? face : new Flex(PhysicalAxis.Vertical, face, FieldRow.Laid(notes, columns)) { Gap = Gap.Row };
    }

    // --- [FILTERING]

    private bool Holds(Row<TState> row)
        => row switch {
            Field<TState> field => field.Property.In(State).IsConfigured,
            Group<TState> group => group.Rows.Exists(Holds),
            Command<TState> or Display<TState> => false,
        };

    internal bool Shown(Row<TState> row) => State.Targets.ForAll(row.Shown);

    internal Search Narrowed(Row<TState> row, CultureInfo culture)
        => Filter.Terms.IsEmpty || (row switch {
            Field<TState> field => Seq(row.Name.IfNone(field.Property.Name)) + (row.Help || field.Property.Help).ToSeq() + row.Terms,
            Command<TState> or Display<TState> or Group<TState> => row.Name.ToSeq() + row.Help.ToSeq() + row.Terms,
        }).Exists(term => Filter.Matches(term, culture)) ? Search.Everything : Filter;

    internal Seq<Field<TState>> PinnedFields(Seq<Group<TState>> shown)
        => Layout.Pinned.IsEmpty ? [] : toSeq(shown.Bind(Pinned).DistinctBy(static field => field.Property.Key));

    private Seq<Field<TState>> Pinned(Row<TState> row)
        => row switch {
            Field<TState> field => (Layout.Pinned.Contains(field.Property.Key) ? Seq(field) : []) + field.Folded.Filter(Shown).ToSeq().Bind(Pinned),
            Group<TState> group => group.Rows.Filter(Shown).Bind(Pinned),
            Command<TState> or Display<TState> => [],
        };

    // --- [ROWS]

    private Seq<Seq<View>> Cells(Row<TState> row, Key fallback, Tracks columns, Context context) {
        return row switch {
            Field<TState> field => Cells(field, columns, context),
            Command<TState> command => Span(command.Read(new Commands(this, context.Format.Culture))),
            Display<TState> display => Narrowed(display, context.Format.Culture).Terms.IsEmpty ? Span(State.Targets.Head.Bind(state => display.View(state, None))) : [],
            Group<TState> group => Span(Sectioned(group, group.Key.IfNone(fallback), columns, context)),
        };

        Seq<Seq<View>> Span(Option<View> content) => content.Map(view => Seq(FieldRow.Spanned(view, columns))).ToSeq();
    }

    private Seq<Seq<View>> Cells(Field<TState> field, Tracks columns, Context context) {
        CultureInfo culture = context.Format.Culture;
        Key key = field.Property.Key;
        string name = field.Name.IfNone(field.Property.Name);
        Form<TState> kept = this with { Filter = Narrowed(field, culture) };
        View control = field.Read(new FieldControls<TState>(State) { Within = Within, Controls = kept.Controls with { Labels = columns.Shared } });
        bool visible = kept.Filter.Terms.IsEmpty || field.Arrangement.IsSome || (Results.IsSome && field.Property.Shape is StateShape.Sequence or StateShape.Choice)
            || control.Spoken.Value.Exists(value => Filter.Matches(value.Spoken(context.Format), culture));
        Option<Group<TState>> folded = field.Folded.Filter(Shown);
        bool open = Layout.Unfolded.Contains(key) || !Filter.Terms.IsEmpty;
        Seq<Seq<View>> details = folded.Filter(_ => open).ToSeq().Bind(more => more.Rows.Map(static (row, index) => (Row: row, Key: new Key.Position((uint)index)))
            .Filter(held => Shown(held.Row)).Bind(held => kept.Cells(held.Row, held.Key.Under(key), columns, context))).Strict();
        return visible || !details.IsEmpty ? Rendered() + details : [];

        Seq<Seq<View>> Rendered() {
            View pinnable = control with {
                Behavior = control.Behavior with {
                    Menu = control.Behavior.Menu + Strip<TState>.Listed(field.Actions, State)
                        + Seq<Command<Unit>>(Row.Run<Unit>(Messages.Of(typeof(View).Assembly).Write(culture, Layout.Pinned.Contains(key) ? "Unpin" : "Pin"),
                            _ => Relaid(layout => layout with { Pinned = layout.Pinned.SymmetricExcept([key]) })) with {
                            Key = new Key.Named(nameof(SessionLayout.Pinned)).Under(key),
                        }),
                },
            };
            View held = field.Form == Some(ControlForm.Scrub) && pinnable is Grid grid ? grid with { Columns = grid.Columns with { Shared = columns.Shared } } : pinnable;
            Seq<View> tools = folded.Map(more => {
                Bound<bool> unfolded = Form.Unfolded(key, Layout, Relaid);
                View chevron = DisclosureState.Of(open).Drawn(Some(unfolded.Write(EditPhase.Commit, !open)), new Key.Named(nameof(Field<>.Folded)).Under(key), name);
                return open || more.Rows.Filter(Shown).Exists(Holds) ? chevron.WithState(StyleState.Changed) : chevron;
            }).ToSeq()
                + field.Action.Filter(action => Shown(action.Command)).Map(action => {
                    View button = Form.Button(action.Command, State);
                    return State.Targets.Exists(action.Active) ? button.WithState(StyleState.Chosen) : new Layers(button) { Style = new(StyleRole.Actions) };
                }).ToSeq();
            return new FieldRow(name, held) {
                Key = key,
                Help = field.Help || field.Property.Help,
                Refused = State.Refused.Find(key),
                Validation = Validation,
                Wide = FieldRow.UsesFullWidth(field.Form, Results || field.Arrangement),
                Tools = tools,
                Highlight = Filter,
                Quiet = State.Held.Exists(active => active != key),
            }.Rows(columns, culture);
        }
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
            return (row.TemplateKey.Map(static key => key.Identifier).IfNone(position), $"\uFFFC{position}\uFFFC");
        }).Strict();
        HashMap<string, View> visible = toHashMap(rows.Choose(row =>
            from cells in row.Cells.Head
            from control in cells.Last
            select (slots[row.Index].Token, control.WithState(StyleState.Borderless) with { BoxSizing = BoxSizing.Content })));
        Seq<string> clauses = group.Template.Match(
            Some: template => {
                string phrase = group.Messages.Write(culture, template,
                    State.Targets.Head.Map(group.Args).IfNone([]) + slots.Map(static slot => (slot.Name, Value: (MessageValue)slot.Token)));
                string body = end.Filter(suffix => phrase.EndsWith(suffix, StringComparison.Ordinal)).Map(suffix => phrase[..^suffix.Length]).IfNone(phrase);
                Seq<string> hidden = slots.Map(static slot => slot.Token).Filter(token => !visible.ContainsKey(token)).Strict();
                return (separator.Length > 0 ? toSeq(body.Split(separator, StringSplitOptions.None)) : Seq(body))
                    .Filter(clause => !hidden.Exists(token => clause.Contains(token, StringComparison.Ordinal)));
            },
            None: () => rows.Map(row => slots[row.Index].Token).Filter(visible.ContainsKey)).Strict();
        Look look = Look.Styled(StyleRole.Sentence, new ViewStyle { Type = sentence.Role, Lengths = [(StyleLength.Gap, new Metric.Points(0f))] });
        Seq<string> slices = (clauses.IsEmpty ? Option<string>.None : end.Fold(string.Join(separator, clauses), static (text, suffix) => text + suffix)).Match(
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

    internal static Fin<Seq<(T Value, Key Key, Item<T> Face, CommandState<TState>.Executable Action)>> Choices<T>(
        Offer<TState, T> offer, Snapshot<TState> state, Search find, CultureInfo culture) where T : notnull
        => CommandState.Candidates(offer, state).Map(choices => choices.Choose(choice =>
            from key in choice.Command.Key
            let face = choice.Face.In(culture)
            where find.Matches(face, culture)
            from action in CommandState.Resolve(choice.Command, state) is CommandState<TState>.Executable ready ? Some(ready) : None
            select (choice.Value, key, face, action)));

    private sealed record Commands(Form<TState> Owner, CultureInfo Culture) : CommandReader<TState, Option<View>> {
        public override Option<View> Read(Update<TState> change) => Button(change);

        public override Option<View> Read(Operation<TState> effect) => Button(effect);

        public override Option<View> Read<T>(Offer<TState, T> offer) {
            Search find = Owner.Narrowed(offer, Culture);
            return (Owner.Results || offer.Arrangement).Bind(layout => Choices(offer, Owner.State, layout is Arrangement.Tabs ? Search.Everything : find, Culture)
                .ToOption().Map(static entries => entries.Strict()).Filter(static entries => !entries.IsEmpty)
                .Map<View>(choices => Offered(offer, layout, choices, find))) || Button(offer);
        }

        private Option<View> Button(Command<TState> command)
            => Owner.Narrowed(command, Culture).Terms.IsEmpty || command.Arrangement.IsSome ? Some<View>(Strip<TState>.Horizontal([command], Owner.State)) : None;

        private CollectionView<(Key Key, T Value)> Offered<T>(Offer<TState, T> offer, Arrangement layout,
            Seq<(T Value, Key Key, Item<T> Face, CommandState<TState>.Executable Action)> choices, Search find) where T : notnull {
            Key key = offer.Key.IfNone(Editing.Key.Slot.Handle);
            string name = offer.Name.IfNone(key.Identifier);
            StateScope<(Key Key, T Value), T> scope = new(static item => Some(item.Value));
            HashMap<Key, (Item<T> Face, CommandState<TState>.Executable Action)> byKey = toHashMap(choices.Map(static entry => (entry.Key, (entry.Face, entry.Action))));
            return new CollectionView<(Key Key, T Value)>(Bound.ReadOnly(key, name, choices.Map(static entry => (entry.Key, entry.Value))) with { Format = Owner.State.Format },
                item => byKey[item.Key].Face.Under(scope), static item => item.Key) {
                Key = key,
                Arrangement = layout,
                Find = find,
                Pictures = Owner.Pictures,
                Layout = Owner.Layout,
                Relaid = Owner.Relaid,
                Ordered = false,
                Removable = false,
                Hovered = Some((Option<(Key Key, T Value)> item) => item.Bind(held => byKey[held.Key].Action.Preview).IfNone(() => CommandState.CancelPreview(Owner.State))),
            }.WithSelection(None, item => byKey[item.Key].Action.Run);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Form {

    // --- [CONTROLS]

    public static View Control<TState>(Field<TState> field, Snapshot<TState> state) where TState : notnull => field.Read(new FieldControls<TState>(state));

    public static View Control<T>(Bound<T> value, Option<ControlForm> form = default, Option<Arrangement> arrangement = default,
        Option<Func<T, Item<T>>> face = default, Seq<(string Name, T Value)> presets = default) where T : notnull
        => new FieldControls().Build(value, form, arrangement, face, presets);

    public static FieldRow Row<T>(Bound<T> value, Option<ControlForm> form = default, Option<Arrangement> arrangement = default,
        Option<Func<T, Item<T>>> face = default, Option<ValidationPlacement> validation = default, Option<Key> sharedColumns = default) where T : notnull
        => new(value.Name, new FieldControls { Labels = sharedColumns }.Build(value, form, arrangement, face)) {
            Key = value.Key,
            Help = value.Help,
            Refused = value.Refused,
            Validation = validation.IfNone(ValidationPlacement.Note),
            Wide = FieldRow.UsesFullWidth(form, arrangement),
            SharedColumns = sharedColumns,
        };

    public static View.Text Refusal(Key key, Error error)
        => new(error.Message) {
            Key = Key.Slot.Refusal.Under(key),
            Role = TypeRole.Note,
            Style = new(StyleRole.Caption) { States = [StyleState.Refused] },
            Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Polite, StatusText = error.Message },
        };

    // --- [LAYOUT]

    public static Bound<bool> Unfolded(Key key, SessionLayout layout, Func<Func<SessionLayout, SessionLayout>, IO<Unit>> relaid)
        => LayoutFlag(key, nameof(SessionLayout.Unfolded), layout, relaid,
            static held => held.Unfolded, static (held, unfolded) => held with { Unfolded = unfolded });

    internal static Bound<bool> LayoutFlag(Key key, string name, SessionLayout layout, Func<Func<SessionLayout, SessionLayout>, IO<Unit>> relaid,
        Func<SessionLayout, HashSet<Key>> read, Func<SessionLayout, HashSet<Key>, SessionLayout> write)
        => LayoutValue(key, name, layout, relaid, held => Some(read(held).Contains(key)),
            (held, on) => write(held, on ? read(held).TryAdd(key) : read(held).Remove(key)));

    internal static Bound<HashMap<Key, float>> Sized(Key key, SessionLayout layout, Func<Func<SessionLayout, SessionLayout>, IO<Unit>> relaid)
        => LayoutValue(key, nameof(SessionLayout.Sized), layout, relaid, static held => Some(held.Sized), static (held, sized) => held with { Sized = sized });

    internal static Bound<T> LayoutValue<T>(Key key, string name, SessionLayout layout, Func<Func<SessionLayout, SessionLayout>, IO<Unit>> relaid,
        Func<SessionLayout, Option<T>> read, Func<SessionLayout, T, SessionLayout> write) where T : notnull {
        Option<T> current = read(layout);
        return new(key, name, current, edit => IO.lift(() => edit.From(current)).Bind(_ => relaid(held => edit.From(read(held)).Match(
            Succ: wanted => write(held, wanted), Fail: _ => held)))) { Settable = true };
    }

    internal static Part.Drag<float> Resizer(Bound<HashMap<Key, float>> sized, Key key, string name, float length, Option<float> rest, PlotPlane.Track plane) {
        Axis axis = plane.Axis;
        float current = axis.Constrained(length);
        Bound<float> width = sized.Focused(lengths => lengths.Find(key).Map(axis.Constrained) || Some(current), (lengths, next) => lengths.AddOrUpdate(key, axis.Constrained(next))) with {
            Key = key,
            Name = name,
            Value = current,
            Default = rest.Map(axis.Constrained),
        };
        return new(width, Grips.Along(plane, Lens.identity<float>()) with {
            Placed = Grips<float>.s_fixedPlacement,
            Incremented = Some<Func<float, Key, int, Gear, KeyModifiers, Option<float>>>((held, _, steps, gear, _) => axis.Constrained(held + steps * (float)gear.Factor * 8f)),
        }) { Gearing = Some<float>(MathF.Sign(axis.Domain.Span)) };
    }

    // --- [BUTTONS]

    public static View.Layers Button(string label, Option<IO<Unit>> run, Option<string> help = default, Option<Icon> icon = default, Option<Emphasis> emphasis = default)
        => Pressed(Faced(icon.Map<View>(static glyph => new View.Glyph(glyph)).ToSeq().Add(new View.Text(label) { Role = TypeRole.Label, MaxLines = 1 }), iconOnly: false),
            emphasis.IfNone(Emphasis.Standard).Map<HashSet<StyleState>>(standard: [], primary: [StyleState.Primary], destructive: [StyleState.Destructive]),
            run, Accessible.Derived with { Role = AccessRole.Button, Label = label, Help = help }) with {
            Align = UnitPoint.Center,
        };

    public static View Button<TState>(Row<TState> row, Snapshot<TState> state) where TState : notnull => Button(row, state, None);

    internal static View Button<TState>(Row<TState> row, Snapshot<TState> state, Option<bool> iconOnly) where TState : notnull {
        View control = row switch {
            Field<TState, bool> flag => Flagged(flag),
            Field<TState> field => Control(field, state),
            Command<TState> command => Action(command, CommandState.Resolve(command, state)),
            Display<TState> display => state.Targets.Head.Bind(target => display.View(target, None)).IfNone(View.Empty),
            Group<TState> group => Divided(group),
        };
        return control with {
            Key = row.Key || control.Key || row.Name.Map(static Key (name) => new Key.Named(name)),
            Spoken = control.Spoken.Combine(Accessible.Derived with { Label = row.Name, Help = row.Help, Shortcut = row.Keys }),
            Behavior = control.Behavior with { Help = control.Behavior.Help || CommandAppearance.HelpTip(row.Help || row.Name.Filter(_ => iconOnly.IfNone(row.Icon.IsSome))) },
        };

        View Face(Row<TState> source)
            => Faced(CommandAppearance.Caption(source, static name => new View.Text(name) { Role = TypeRole.Label, MaxLines = 1 }), iconOnly);

        Toggle Flagged(Field<TState, bool> flag) {
            Bound<bool> bound = flag.Member.In(state);
            Option<string> failure = bound.Refused.Map(static reason => reason.Message);
            return new(bound with { Settable = bound.Settable && failure.IsNone }) {
                Form = flag.Form == Some(ControlForm.Momentary) ? ControlForm.Momentary : ControlForm.Button,
                Content = [Face(flag)],
                Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(failure) },
                Spoken = Accessible.Derived with { Help = failure, Validation = failure.Map(static message => new AccessValidation(Invalid: true) { Message = message }) },
            };
        }

        View Action(Row<TState> source, CommandState<TState> resolved) {
            HashSet<StyleState> states = Strip<TState>.Emphasized(source);
            Accessible announced = CommandAppearance.Spoken(source, resolved is CommandState<TState>.Offered || source is Group<TState>
                ? AccessRole.MenuButton : AccessRole.Button, None, resolved.Refusal);
            return resolved switch {
                CommandState<TState>.Offered { Choices: var choices } => new View.Opening(Face(source), () => new Menu<TState>(choices, state)) {
                    Style = new(StyleRole.Button) { States = states },
                    Spoken = announced,
                },
                CommandState<TState>.Executable or CommandState<TState>.Refused => Pressed(Face(source), states, resolved.Action, announced),
            };
        }

        View Divided(Group<TState> group) {
            Seq<Row<TState>> members = Strip<TState>.Shown(Interface<TState>.Members(group), state).Strict();
            return members.Choose(static row => row is Command<TState> command ? Some(command) : None).Head
                .Bind(first => CommandState.Resolve(first, state) is CommandState<TState>.Executable executable ? Some((Command: first, State: executable)) : None)
                .Match(Some: lead => new View.Opening(Action(lead.Command, lead.State), () => new Menu<TState>(members, state)) {
                    Trigger = new Trigger.Held(),
                    Spoken = Accessible.Derived with {
                        Label = group.Name || lead.Command.Name,
                        Help = group.Help || lead.Command.Help,
                        Shortcut = group.Keys || lead.Command.Keys,
                    },
                }, None: () => Action(group, members.IsEmpty ? new CommandState<TState>.Refused(Fault.Of(SkiaReason.Missing, group.Key)) : new CommandState<TState>.Offered(members)));
        }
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

    internal static View.Layers Glyphed(View face)
        => new(face) {
            Style = new(StyleRole.Button),
            Spoken = Accessible.Derived with { Role = AccessRole.Button },
        };

    private static View.Layers Pressed(View face, HashSet<StyleState> states, Option<IO<Unit>> run, Accessible spoken)
        => new(face) {
            Style = new(StyleRole.Button) { States = run.IsSome ? states : states.TryAdd(StyleState.Disabled) },
            Behavior = Behavior.None with {
                Part = run.Map<Part>(static effect => new Part.Press(_ => effect)),
                Help = CommandAppearance.HelpTip(spoken.Help),
            },
            Spoken = spoken,
        };

    private static View Faced(Seq<View> parts, Option<bool> iconOnly)
        => parts.Strict() switch {
            [] => View.Empty,
            [var only] => only,
            [var icon, ..] => iconOnly.Match(Some: only => only ? icon : new View.Flex(PhysicalAxis.Horizontal, parts) { Align = UnitPoint.Center },
                None: () => new View.Fitted(new View.Flex(PhysicalAxis.Horizontal, parts) { Align = UnitPoint.Center }, icon) { Along = PhysicalAxis.Horizontal }),
        };
}
