using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Wacton.Unicolour;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FieldControls<TState>(Snapshot<TState> State) : FieldReader<TState, View> where TState : notnull {
    private sealed record ChosenReader(Snapshot<TState> Held) : FieldReader<TState, Option<Bound<Selection>>> {
        public override Option<Bound<Selection>> Read<T>(Field<TState, T> field)
            => field.Member.In(Held) switch {
                Bound<Key> one => Some(Keyed.Chosen(one, static key => Some(key), static (_, key) => Some(key))),
                Bound<Option<Key>> lead => Some(lead.Focused(static key => Some<Selection>(new Selection.One(key)), static (_, chosen) => chosen.Lead)),
                Bound<Seq<Key>> ordered => Some(ordered.Focused(static keys => Some<Selection>(new Selection.Many(keys)),
                    static (_, chosen) => chosen.Ordered)),
                Bound<HashSet<Key>> many => Some(many.Focused(static keys => Some<Selection>(new Selection.Many(toSeq(keys))),
                    static (_, chosen) => toHashSet(chosen.Ordered))),
                _ => None,
            };

        public override Option<Bound<Selection>> Read<T>(Items<TState, T> items) => None;
    }

    internal FieldControls Controls { get; init => field = value with { Hover = State.Hovered }; } = new() { Hover = State.Hovered };
    internal HashSet<Type> Within { get; init; } = [typeof(TState)];

    public override View Read<T>(Field<TState, T> field) {
        Option<(int Count, Option<T> Value, Func<T, Fin<Option<ItemPicture>>> Picture)> samples = field.Samples
            .Bind(static held => held is FieldSamples<TState> typed ? Some(typed) : None)
            .Bind(steps => State.Committed.Head.Map(state => {
                Func<T, Fin<Option<ItemPicture>>> picture = trial => field.Member.Written(state, trial).Map(steps.Picture);
                return (steps.Count, field.Member.Read(state), picture);
            }));
        return Controls.Build(field.Member.In(State), field.Kind, field.Arrangement, Some(Face(field.Face)), field.Presets,
            field.Drawing,
            samples,
            Some(() => !Within.Contains(typeof(T)) && Group.Opened<T>() is { IsEmpty: false } opened
                ? Some<View>(Nested(field, opened)) : None));
    }

    public override View Read<T>(Items<TState, T> items) {
        Option<TState> target = State.Targets.Head;
        return new CollectionView<T>(items.Member.In(State), Face(items.Face),
            items.Identity.IfNone(static () => static item => Item.KeyOf(item))) {
            Key = items.Member.Key,
            Arrangement = (Controls.Results || items.Arrangement).IfNone(static () => new Arrangement.List()),
            Find = Controls.Find,
            Hover = Controls.Hover,
            Holds = target.Map(head => par(items.Holds, head)).IfNone(static () => static _ => true),
            Weight = Bind(items.Weight),
            Hovered = Bind(items.Hovered),
            Activated = Bind(items.Activated),
            Renamed = target.Bind(head => items.Renamed.Map(rename => par(rename, head))),
            Viewed = Bind(items.Viewed),
            Ordered = items.Ordered,
            Removable = items.Removable,
            Added = items.Added.Bind(command => CommandState.Resolve(command, State, items.Member).Action),
            Chosen = items.Selected.Bind(selected => selected.Read(new ChosenReader(State))),
            Layout = Controls.Layout,
            Relaid = Controls.Relaid,
            Pictures = Controls.Pictures,
            Behavior = Behavior.None with { Menu = Controls.Actions },
        };

        Option<Func<TInput, TResult>> Bind<TInput, TResult>(Option<Func<TState, TInput, TResult>> action)
            => from head in target from run in action select par(run, head);
    }

    private Func<T, Item<T>> Face<T>(Func<TState, T, Item<T>> face) where T : notnull
        => State.Targets.Head.Map(head => par(face, head)).IfNone(static () => Item.Of);

    private Form<TState> Nested<T>(Field<TState, T> field, Seq<Group<T>> opened) where T : notnull {
        Seq<Group<TState>> groups = opened.Map(group => group.Under(field.Member)).Strict();
        return new Form<TState>(State, field.Kind == Some(ControlKind.Summary)
            ? [new Group<TState>(groups.Map(static Row<TState> (group) => group)) { Name = field.Member.Name, Help = field.Member.Help, Folded = true, Key = field.Member.Key }]
            : groups) {
            Controls = Controls,
            Layout = Controls.Layout.IfNone(() => new SessionLayout(field.Member.Key)),
            Within = Within.TryAdd(typeof(T)),
        };
    }
}

internal sealed record FieldControls {
    private sealed record VariationReader<T>(FieldControls Controls, Bound<T> Bound, T Owner, StateMember<T, float> Share, Option<ControlKind> Kind,
        Option<(int Count, Option<T> Value, Func<T, Fin<Option<ItemPicture>>> Picture)> Steps)
        : IMemberReader<T, Option<View>> where T : notnull {
        public Option<View> Read<TLead>(StateMember<T, TLead> member) where TLead : notnull {
            Property<T, TLead> property = Property.Of<T, TLead>(member.Key);
            Domain<TLead> domain = property.Domain(Owner);
            return from current in member.Get(Owner)
                   from value in Domain.Number(current).Filter(double.IsFinite)
                   from least in Share.Get(Owner).Filter(float.IsFinite)
                   let flipped = value * least > value
                   let scale = Bound.Domain is Domain<T>.Measured { Scale: var outer } ? outer : domain.EffectiveScale
                   let focused = Bound.Focused(ReadPair, (owner, pair) =>
                       WritePair(owner, flipped ? pair.Low : pair.High, flipped ? pair.High : pair.Low))
                   select (View)new Slider<(double Low, double High)>(focused with { Domain = new Domain<(double, double)>.Measured(scale) }) {
                       Kind = Kind.IfNone(ControlKind.Bar),
                       Primary = Some(flipped ? 0 : 1),
                       SharedColumns = Controls.Labels,
                       Behind = Controls.Samples(Bound.Key, Steps, new Domain<TLead>.Measured(scale), member.Get, member.Write),
                   };

            Option<(double Low, double High)> ReadPair(T owner)
                => from primary in member.Get(owner).Bind(Domain.Number).Filter(double.IsFinite)
                   from share in Share.Get(owner).Filter(float.IsFinite)
                   let other = primary * share
                   select other > primary ? (primary, other) : (other, primary);

            Fin<T> WritePair(T owner, double primary, double other)
                => from before in member.Get(owner).ToFin(Fault.Of(SkiaReason.Missing, member.Key))
                   from next in Domain.Numbered(Some(before), primary).IfNone(() => Fault.Of(EditingReason.Unfit, member.Key))
                   from changed in member.Write(owner, next)
                   from final in Share.Write(changed, primary is 0d ? 0f : float.Clamp((float)(other / primary), -1f, 1f))
                   select final;
        }
    }

    private sealed record Present<T>(Bound<T> Value, ControlKind Control, Option<object> Instance) : IShapeReader<View> where T : notnull {
        public View Read<TInner>() where TInner : notnull
            => (Value, Instance.Bind(static seed => seed is TInner made ? Some(Some(made)) : None)) switch {
                (Bound<Option<TInner>> held, var seed) => new Toggle(held.Focused(static value => Some(value.IsSome), (value, on) => (on, value.IsSome) switch {
                    (false, _) => Option<TInner>.None,
                    (true, true) => value,
                    (true, false) => seed.ToFin(Fault.Of(SkiaReason.Missing, typeof(TInner))),
                })) { Kind = Control },
                _ => new Readout<T>(Value),
            };
    }

    private sealed record Driving<T>(FieldControls Controls, Bound<T> Value, Option<ControlKind> Kind, Option<Arrangement> Arrangement,
        Option<(int Count, Option<T> Value, Func<T, Fin<Option<ItemPicture>>> Picture)> Steps) : IShapeReader<Option<View>> where T : notnull {
        public Option<View> Read<TInner>() where TInner : notnull
            => Value is Bound<Driven<TInner>> driven
                ? Some<View>(new DriverField<TInner>(driven) {
                    Kind = Kind.Filter(static kind => kind == ControlKind.Pad).IfNone(ControlKind.Bar),
                    Editor = number => Controls.Build(number, Kind, Arrangement, steps: Steps.Map(step => (step.Count, number.Value, Pictured<TInner>(step.Picture)))),
                })
                : None;

        private static Func<TInner, Fin<Option<ItemPicture>>> Pictured<TInner>(Func<T, Fin<Option<ItemPicture>>> picture) where TInner : notnull
            => sample => new Driven<TInner>(sample) is T whole ? picture(whole) : Fault.Of(EditingReason.Unfit, sample);
    }

    private sealed record Many<T>(FieldControls Controls, Bound<T> Values, Option<ControlKind> Kind, Option<Arrangement> Arrangement)
        : IShapeReader<View> where T : notnull {
        public View Read<TItem>() where TItem : notnull
            => Values switch {
                Bound<HashSet<TItem>> values => Controls.Offered(new Chosen<TItem>.Many(values), values, Kind, Arrangement),
                _ => new Readout<T>(Values),
            };
    }

    internal Option<SessionLayout> Layout { get; init; }
    internal Func<Func<SessionLayout, SessionLayout>, IO<Unit>> Relaid { get; init; } = static _ => unitIO;
    internal Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;
    internal Option<Arrangement> Results { get; init; }
    internal Option<Key> Labels { get; init; }
    internal Seq<Command<Unit>> Actions { get; init; }
    internal Option<Key> Hover { get; init; }
    internal Search Find { get; init; } = Search.Everything;
    internal ValidationPlacement Validation { get; init; } = ValidationPlacement.Inline;
    internal bool Divided { get; init; }

    internal View Build<T>(Bound<T> source, Option<ControlKind> kind, Option<Arrangement> arrangement, Option<Func<T, Item<T>>> face = default,
        Seq<(string Name, T Value)> presets = default, Option<Func<Bound<T>, View>> custom = default,
        Option<(int Count, Option<T> Value, Func<T, Fin<Option<ItemPicture>>> Picture)> steps = default,
        Option<Func<Option<View>>> nested = default) where T : notnull {
        CultureInfo culture = source.Format.Culture;
        Option<Numbers<T>> numeric = Numbers.Of<T>();
        Option<(SessionLayout Layout, Numbers<T> Numbers)> link =
            from held in Layout
            from numbers in numeric
            where !numbers.Ordered && source.Settable && (source.Value || source.Reference).Exists(value => numbers.Read(value).Count > 1)
            select (held, numbers);
        Bound<T> bound = (from linked in link
                          where linked.Layout.Linked.Contains(source.Key)
                          select source.Focused(static value => Some(value), linked.Numbers.Linked, source.Domain, source.Restored)).IfNone(source) with {
            Presets = source.Presets + presets,
            Actions = source.Actions + Actions,
        };
        bool masked = TextField.Masked(bound.Domain, kind);
        View drawn = custom.Match(
            Some: draw => draw(bound),
            None: () => masked && bound is Bound<string> text
                ? new TextField(text) { Kind = kind.IfNone(ControlKind.Text) }
                : Variation(bound, kind, steps).IfNone(() => Chosen(bound, kind, Results || arrangement, face, numeric, steps, nested)));
        View patched = drawn switch {
            Slider<T> bar => bar with {
                Behind = bar.Behind + Samples(bound.Key, steps, bar.Value.Domain, Some, static (_, sample) => sample),
                SharedColumns = Labels,
            },
            _ => drawn,
        };
        View control = (from held in link
                        let lockKey = new Key.Named(nameof(SessionLayout.Linked)).Under(bound.Key)
                        let linkLabel = Readout.Words.Write(culture, "Value.Link", ("field", bound.Name))
                        select (View)new View.Flex(PhysicalAxis.Horizontal, patched with { BoxSizing = patched.BoxSizing with { Width = Sizing.Fill } }, new Toggle(
                            Form.LayoutFlag(bound.Key, linkLabel, held.Layout, Relaid,
                                static state => state.Linked, static (state, linked) => state with { Linked = linked }) with {
                                Key = lockKey,
                            }) {
                            Key = lockKey,
                            Kind = ControlKind.Button,
                            Content = [new View.Layers { Style = StyleRole.Lock }],
                        })).IfNone(patched).Showing(bound);
        return control with {
            Key = bound.Key,
            Behavior = control.Behavior with {
                Lift = masked ? None : control.Behavior.Lift || Some(Lift.Text(_ => bound.Text)),
                Drop = control.Behavior.Drop || (bound.Settable
                    ? Some(Drop.Of<Transfer.Text>((pasted, _, _) => Dropped(bound, pasted.Value.Trim())))
                    : None),
            },
            Spoken = control.Spoken with {
                Value = masked ? None : control.Spoken.Value || bound.Text.Map<AccessValue>(static text => new AccessValue.Text(text)),
            },
        };
    }

    private static Fin<IO<Unit>> Dropped<T>(Bound<T> bound, string typed) where T : notnull
        => ((typed is T text ? Some(text) : None)
                || (bound.Domain switch {
                    Domain<T>.Offered { Items: var items } => items,
                    Domain<T>.Any or Domain<T>.Measured or Domain<T>.Text or Domain<T>.File
                        => StateShape.Of<T>() is StateShape.Choice { Items: var items } ? toSeq(items.Map(static item => item.Item).OfType<T>()) : [],
                }).Find(item => string.Equals(bound.Domain.Written(bound.Format, item), typed, StringComparison.OrdinalIgnoreCase)))
            .Match<Fin<IO<Unit>>>(
                Some: value => bound.Write(EditPhase.Commit, value),
                None: () => from numbers in Numbers.Of<T>().ToFin(Fault.Of(SkiaReason.Unreadable, typed))
                            let scale = bound.Domain.EffectiveScale
                            from basis in (bound.Value || bound.Reference).ToFin(Fault.Of(SkiaReason.Missing, bound.Key))
                            from accepted in numbers.Parsed(basis, scale, bound.Format, typed)
                            select bound.Mixed
                                ? bound.Edited(new Edit<T>(EditPhase.Commit, current => numbers.Parsed(current, scale, bound.Format, typed)))
                                : bound.Write(EditPhase.Commit, accepted));

    // --- [CHOICE]

    private View Chosen<T>(Bound<T> bound, Option<ControlKind> kind, Option<Arrangement> arrangement, Option<Func<T, Item<T>>> face,
        Option<Numbers<T>> numeric, Option<(int Count, Option<T> Value, Func<T, Fin<Option<ItemPicture>>> Picture)> steps, Option<Func<Option<View>>> nested) where T : notnull
        => bound switch {
            Bound<string> { Settable: false, Domain: Domain<string>.Any or Domain<string>.Text } text => new TextField(text) { Kind = kind.IfNone(ControlKind.Text) },
            { Settable: false } => new Readout<T>(bound) { Kind = kind },
            _ when DrivenValues.InnerShape(typeof(T)) is { IsSome: true } inner => inner.Bind(shape => shape.Read(new Driving<T>(this, bound, kind, arrangement, steps)))
                .IfNone(() => new Readout<T>(bound)),
            Bound<bool> flag => new Toggle(flag) { Kind = kind.IfNone(ControlKind.ToggleSwitch) },
            { Domain: Domain<T>.Offered } => Offered(new Chosen<T>.One(bound), bound, kind, arrangement, face),
            Bound<Unicolour> color => new ColorPicker(color) { Kind = kind.IfNone(ControlKind.Bar) },
            Bound<ColorRamp> ramp => new GradientEditor(ramp),
            Bound<ResponseCurve> curve => new CurveEditor(curve) { Kind = kind.IfNone(ControlKind.Bar) },
            Bound<Shares> shares => new ShareEditor(shares),
            _ when numeric.IsSome => kind.IfNone(ControlKind.Bar).SwitchPartially(
                bound,
                @default: static (held, kind) => (View)new Slider<T>(held) { Kind = kind },
                pad: static held => new Pad<T>(held),
                sphere: static held => new Pad<T>(held) { Kind = ControlKind.Sphere }),
            _ when bound.Domain is Domain<T>.File || typeof(T).IsAssignableTo(typeof(FileSystemInfo))
                => new FileField<T>(bound) { Kind = kind.IfNone(ControlKind.Text) },
            Bound<string> text => new TextField(text) { Kind = kind.IfNone(ControlKind.Text) },
            Bound<Seq<string>> texts => new TokenField<string>(texts),
            Bound<NodaTime.LocalDate> or Bound<NodaTime.LocalTime> or Bound<NodaTime.LocalDateTime> or Bound<NodaTime.DateInterval> or Bound<NodaTime.YearMonth>
                => new DateField<T>(bound) { Kind = kind.IfNone(ControlKind.Text) },
            Bound<Shortcut> chord => new ShortcutField(chord),
            _ => StateShape.Of<T>() switch {
                StateShape.Choice => Offered(new Chosen<T>.One(bound), bound, kind, arrangement, face),
                StateShape.Sequence { Element: StateShape.Choice item, Set: true }
                    => item.Read(new Many<T>(this, bound, kind, arrangement)),
                StateShape.Maybe maybe => maybe.Inner.Read(new Present<T>(bound, kind.IfNone(ControlKind.ToggleSwitch), maybe.Instance)),
                StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping
                    => nested.Bind(static draw => draw()).IfNone(() => new Readout<T>(bound)),
                StateShape.Value => new Readout<T>(bound),
            },
        };

    private ChoiceField<T> Offered<T>(Chosen<T> choices, Bound bound, Option<ControlKind> kind, Option<Arrangement> arrangement,
        Option<Func<T, Item<T>>> face = default) where T : notnull
        => new(choices) {
            Kind = kind, Arrangement = arrangement, Face = face.IfNone(static () => Item.Of),
            Query = Layout.Map(layout => Form.LayoutValue(new Key.Named(nameof(SessionLayout.Queries)).Under(bound.Key),
                Readout.Words.Write(bound.Format.Culture, "Search"), layout, Relaid,
                held => held.Queries.Find(bound.Key), (held, text) => held with { Queries = held.Queries.AddOrUpdate(bound.Key, text) }) with { Format = bound.Format }),
            Pictures = Pictures, Find = Find, Hover = Hover,
        };

    // --- [VARIATION]

    private Option<View> Variation<T>(Bound<T> bound, Option<ControlKind> kind,
        Option<(int Count, Option<T> Value, Func<T, Fin<Option<ItemPicture>>> Picture)> steps) where T : notnull {
        StateShape shape = StateShape.Of<T>();
        return bound.Settable && shape is StateShape.Record { Lead: var lead } record && record.Stored.Count is 3
            ? from owner in bound.Value
              from primary in lead.Bind(static member => member is StateMember<T> { Settable: true } owned ? Some(owned) : None)
              from share in record.Stored.Choose(member => member is StateMember<T, float> { Settable: true } number && number.Key != primary.Key
                  && number.Range.Exists(static range => range is (-1d, 1d)) ? Some(number) : None).Head
              where record.Stored.Exists(member => member.Key != primary.Key && member.Key != share.Key
                  && member.Shape is StateShape.Maybe && member.Held(owner).Exists(static value => value is IOptional { IsSome: true }))
              from view in primary.Read(new VariationReader<T>(this, bound, owner, share, kind, steps))
              select view
            : None;
    }

    private Seq<View> Samples<T, TValue>(Key key, Option<(int Count, Option<T> Value, Func<T, Fin<Option<ItemPicture>>> Picture)> steps,
        Domain<TValue> domain, Func<T, Option<TValue>> read, Func<T, TValue, Fin<T>> write) where T : notnull where TValue : notnull
        => (from step in steps
            let samples = domain.Spread(step.Value.Bind(read), step.Count, centered: true).Strict()
            where !samples.IsEmpty
            let value = step.Value.ToFin(Fault.Of(SkiaReason.Missing, key))
            select new View.Flex(PhysicalAxis.Horizontal, samples.Map(sample => value.Bind(owner => write(owner, sample)).Bind(step.Picture).Match(
                Succ: picture => picture.Map(art => LivePicture.Pictured(art, Pictures)).IfNone(static () => new View.Layers { Style = StyleRole.Well }),
                Fail: error => new View.Layers {
                    Style = new(StyleRole.Well) { States = [StyleState.Refused] },
                    Behavior = Behavior.None with { Help = Some<View>(new View.Text(error.Message)) },
                }).Grown())) {
                Style = ElementStyle.Styled(StyleRole.Field, ViewStyle.Unpainted with {
                    Clips = true,
                    Lengths = [(LengthProperty.Gap, new StyleLength(0f)), (LengthProperty.Inset, new StyleLength(0f))],
                }),
            }.Grown()).ToSeq();
}
