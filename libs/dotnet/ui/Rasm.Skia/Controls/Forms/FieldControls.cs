using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Wacton.Unicolour;

namespace Rasm.Skia.Controls.Forms;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record FieldControls<TState>(Snapshot<TState> State) : FieldReader<TState, View> where TState : notnull {
    public Option<SessionLayout> Layout { get; init; }
    public Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => unitIO;
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;
    public HashSet<Type> Within { get; init; }
    internal Option<Arrangement> Results { get; init; }
    internal Option<Key> Labels { get; init; }
    public Search Find { get; init; } = Search.Everything;

    // --- [FIELDS]

    public override View Read<T>(Field<TState, T> field) {
        Bound<T> bound = Linked(field.Member.In(State));
        bool masked = TextField.Masked(bound.Domain, field.Form);
        View drawn = field.Control switch {
            FieldForm<T>.Drawn { Draw: var draw } => draw(bound),
            FieldForm<T>.Stated or FieldForm<T>.Derived when masked && bound is Bound<string> text => new TextField(text) { Form = field.Form.IfNone(ControlForm.Entry) },
            FieldForm<T>.Stated or FieldForm<T>.Derived => Variation(field, bound).IfNone(() => Chosen(field, bound)),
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
                        .. bound.Default.IsSome
                            ? Seq<Command<Unit>>(Row.Run<Unit>(nameof(Bound.Reset), _ => bound.Reset) with { Key = new Key.Named(nameof(Bound.Reset)).Under(bound.Key) })
                            : [],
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

    private Func<T, Item<T>> Face<T>(Func<TState, T, Item<T>> face) where T : notnull
        => State.Targets.Head.Map(head => par(face, head)).IfNone(static () => static value => Item.Named(unit, value));

    public override View Read<T>(Items<TState, T> items) {
        Option<TState> target = State.Targets.Head;
        return new CollectionView<T>(items.Member.In(State), Face(items.Face),
            items.Identity.IfNone(static () => static item => new Key.Named(Item.Named(unit, item).Name))) {
            Key = items.Member.Key,
            Arrangement = (Results || items.Arrangement).IfNone(static () => new Arrangement.List()),
            Find = Find,
            Hover = State.Hovered,
            Holds = target.Map(head => par(items.Holds, head)).IfNone(static () => static _ => true),
            Weight = Bind(items.Weight),
            Hovered = Bind(items.Hovered),
            Activated = Bind(items.Activated),
            Renamed = target.Bind(head => items.Renamed.Map(rename => par(rename, head))),
            Viewed = Bind(items.Viewed),
            Ordered = items.Ordered,
            Removable = items.Removable,
            Added = items.Added.Bind(command => Strip<TState>.Run(command, State, items.Member)),
            Chosen = items.Selected.Bind(selected => selected.Read(new ChosenReader(State))),
            Layout = Layout,
            Relaid = Relaid,
            Pictures = Pictures,
        };

        Option<Func<TInput, TResult>> Bind<TInput, TResult>(Option<Func<TState, TInput, TResult>> action)
            => from head in target from run in action select par(run, head);
    }

    // --- [CHOICE]

    private View Chosen<T>(Field<TState, T> field, Bound<T> bound) where T : notnull
        => bound switch {
            { Settable: false } => new Reading<T>(bound) { Form = field.Form },
            Bound<bool> flag => new Toggle(flag) { Form = field.Form.IfNone(ControlForm.Lever) },
            { Domain: Domain<T>.Offered } => Offered(field, bound),
            Bound<Unicolour> color => new ColorBar(color) { Form = field.Form.IfNone(ControlForm.Bar) },
            Bound<ColorRamp> ramp => new RampBar(ramp),
            Bound<ToneCurve> curve => new CurveBar(curve) { Form = field.Form.IfNone(ControlForm.Bar) },
            _ when Numbers<T>.Derived.IsSome => field.Form.IfNone(ControlForm.Bar).SwitchPartially(
                bound,
                @default: static (held, kind) => (View)new Bar<T>(held) { Form = kind },
                dial: static held => new Dial<T>(held),
                pad: static held => new Pad<T>(held),
                sphere: static held => new Pad<T>(held) { Form = ControlForm.Sphere }),
            _ when bound.Domain is Domain<T>.File || typeof(T).IsAssignableTo(typeof(FileSystemInfo)) =>
                new FileField<T>(bound) { Form = field.Form.IfNone(ControlForm.Entry) },
            Bound<string> text => new TextField(text) { Form = field.Form.IfNone(ControlForm.Entry) },
            Bound<Seq<string>> texts => new Tokens<string>(texts),
            Bound<NodaTime.LocalDate> or Bound<NodaTime.LocalTime> or Bound<NodaTime.LocalDateTime> or Bound<NodaTime.DateInterval>
                => new DateField<T>(bound) { Form = field.Form.IfNone(ControlForm.Bar) },
            Bound<Shortcut> chord => new ShortcutField(chord),
            _ => Shaped(field, bound),
        };

    private ChoiceField<T> Offered<T>(Field<TState, T> field, Bound<T> bound) where T : notnull
        => new(new Chosen<T>.One(bound)) {
            Form = field.Form, Arrangement = Results || field.Arrangement, Face = Face(field.Face),
            Query = Query(bound.Key), Pictures = Pictures, Find = Find, Hover = State.Hovered,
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

    private sealed record VariationReader<T>(FieldControls<TState> Reader, Field<TState, T> Field, Bound<T> Bound, T Owner, StateMember<T, float> Share)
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
                           (state, sample) => Field.Member.Read(state).ToFin(Fault.Of(SkiaReason.Missing, Field.Member.Key))
                               .Bind(owner => member.Written(owner, sample)).Bind(trial => Field.Member.Written(state, trial))),
                   };

            Option<(double Low, double High)> ReadPair(T owner)
                => from primary in member.Get(owner).Bind(Domain.Number)
                   from share in Share.Get(owner)
                   let other = primary * share
                   select other > primary ? (primary, other) : (other, primary);

            Fin<T> WritePair(T owner, double primary, double other)
                => from before in member.Get(owner).ToFin(Fault.Of(SkiaReason.Missing, member.Key))
                   from next in Domain.Numbered(Some(before), primary).IfNone(() => Fault.Of(SkiaReason.Derived, member.Key))
                   from changed in member.Written(owner, next)
                   from final in Share.Written(changed, primary is 0d ? 0f : float.Clamp((float)(other / primary), -1f, 1f))
                   select final;
        }
    }

    private View Shaped<T>(Field<TState, T> field, Bound<T> bound) where T : notnull
        => StateShape.Of<T>() switch {
            StateShape.Choice => Offered(field, bound),
            StateShape.Sequence { Element: StateShape.Choice item, Set: true }
                => item.Read(new Many<T>(bound, field.Form, field.Arrangement, Query(bound.Key), Pictures)),
            StateShape.Maybe maybe => maybe.Inner.Read(new Present<T>(bound, field.Form.IfNone(ControlForm.Lever), maybe.Instance)),
            StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping
                when !Within.Contains(typeof(T)) && Group<T>.s_opened.Value is { IsEmpty: false } opened
                => Nested(field, opened, field.Form.Exists(static held => held == ControlForm.Summary)),
            StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping => new Reading<T>(bound),
        };

    private Form<TState> Nested<T>(Field<TState, T> field, Seq<Group<T>> opened, bool summary) where T : notnull {
        Seq<Group<TState>> groups = opened.Map(group => group.Under(
            field.Member.Read,
            field.Member.Write.IfNone(() => (_, _) => Fault.Of(SkiaReason.Derived, field.Member.Key)))).Strict();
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
                    (true, false) => seed.ToFin(Fault.Of(SkiaReason.Missing, typeof(TInner))),
                })) { Form = Control },
                _ => new Reading<T>(Value),
            };
    }

    private sealed record Many<T>(Bound<T> Values, Option<ControlForm> Form, Option<Arrangement> Arrangement,
        Option<Bound<string>> Query, Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures)
        : IShapeReader<View> where T : notnull {
        public View Read<TItem>() where TItem : notnull
            => Values switch {
                Bound<HashSet<TItem>> values => new ChoiceField<TItem>(new Chosen<TItem>.Many(values)) { Form = Form, Arrangement = Arrangement, Query = Query, Pictures = Pictures },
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
                    static (_, chosen) => chosen.Lead.ToFin(Fault.Of(SkiaReason.Missing, chosen)))),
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
            .Match<Fin<T>>(
                Some: static value => value,
                None: () => from numbers in Numbers<T>.Derived.ToFin(Fault.Of(SkiaReason.Unreadable, typed))
                            from current in bound.Value.ToFin(Fault.Of(SkiaReason.Missing, bound.Key))
                            from next in numbers.Parsed(current, Numbers<T>.Scaled(bound.Domain), bound.Format, typed)
                            select next);
}
