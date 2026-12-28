using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FieldControls<TState>(Form<TState> Form) : FieldReader<TState, (View Control, Option<View> Link)> where TState : notnull {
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

    internal Option<Bound<SessionLayout>> Layout { get; init; }
    internal Seq<Command<Unit>> Actions { get; init; }

    public override (View Control, Option<View> Link) Read<T>(Field<TState, T> field) {
        Option<ValueSamples<T>> samples = from held in field.Samples
                                          from picture in held.Picture is StateProjection<TState, ItemPicture> { Read: var read } ? Some(read) : None
                                          from state in Form.State.Committed.Head
                                          select new ValueSamples<T>(held.Count, field.Member.Read(state), trial => field.Member.Written(state, trial).Map(picture));
        return new FieldControls {
            Layout = Layout,
            Actions = Actions,
            Hover = Form.State.Hovered,
            Find = Form.Filter,
            Results = Form.Results,
            SharedColumns = Form.SharedColumns,
        }.Build(field.Member.In(Form.State) with { Presets = field.Presets }, field.Kind, field.Arrangement, Some(Face(field.Face)), field.Drawing, samples,
            Some(() => !Form.Within.Contains(typeof(T)) && Group.Opened<T>() is { IsEmpty: false } opened
                ? Some<View>(Nested(field, opened)) : None));
    }

    public override (View Control, Option<View> Link) Read<T>(Items<TState, T> items) {
        Option<TState> target = Form.State.Targets.Head;
        CollectionView<T> list = new(items.Member.In(Form.State), Face(items.Face),
            items.Identity.IfNone(static () => static item => Item.KeyOf(item))) {
            Key = items.Member.Key,
            Arrangement = items.Arrangement.IfNone(static () => new Arrangement.List()),
            Find = Form.Filter,
            Hover = Form.State.Hovered,
            Holds = target.Map(head => par(items.Holds, head)).IfNone(static () => static _ => true),
            Indexed = Bind(items.Indexed),
            Matched = Bind(items.Matched),
            Followed = target.Bind(head => items.Followed.Map(follow => par(follow, head))),
            Weight = Bind(items.Weight),
            Hovered = Bind(items.Hovered),
            Activated = Bind(items.Activated),
            Renamed = target.Bind(head => items.Renamed.Map(rename => par(rename, head))),
            Viewed = Bind(items.Viewed),
            Carried = Bind(items.Carried),
            Ordered = items.Ordered,
            Removable = items.Removable,
            Added = items.Added.Bind(command => CommandState.Resolve(command, Form.State, items.Member).Action),
            Chosen = items.Selected.Bind(selected => selected.Read(new ChosenReader(Form.State))),
            Behavior = Behavior.None with { Menu = Actions },
        };
        CollectionView<T> changed = target.ToSeq().Bind(head => DrawnAppearance.Of(items.Appearance).Lists.Choose(change => change is StateProjection<TState, Delegate> { Read: var read } ? read(head) : None))
            .Fold(list, static (held, change) => change is Func<CollectionView<T>, CollectionView<T>> own ? own(held) : held);
        return (Form.Results.Fold(changed, static (held, results) => held with { Arrangement = results }), None);

        Option<Func<TInput, TResult>> Bind<TInput, TResult>(Option<Func<TState, TInput, TResult>> action)
            => from head in target from run in action select par(run, head);
    }

    private Func<T, Item<T>> Face<T>(Func<TState, T, Item<T>> face) where T : notnull
        => Form.State.Targets.Head.Map(head => par(face, head)).IfNone(static () => Item.Of);

    private Form<TState> Nested<T>(Field<TState, T> field, Seq<Group<T>> opened) where T : notnull {
        Seq<Group<TState>> groups = opened.Map(group => group.Under(field.Member)).Strict();
        return new Form<TState>(Form.State, field.Kind == Some(ControlKind.Summary)
            ? [new Group<TState>(groups.Map(static Row<TState> (group) => group)) { Name = field.Member.Name, Help = field.Member.Help, Folded = true, Key = field.Member.Key }]
            : groups) {
            Filter = Form.Filter,
            Results = Form.Results,
            SharedColumns = Form.SharedColumns,
            Within = Form.Within.TryAdd(typeof(T)),
        };
    }
}

internal sealed record FieldControls {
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
        Option<ValueSamples<T>> Samples) : IShapeReader<Option<View>> where T : notnull {
        public Option<View> Read<TInner>() where TInner : notnull
            => Value is Bound<Driven<TInner>> driven
                ? Some<View>(new DriverField<TInner>(driven) {
                    Kind = Kind.Filter(static kind => kind == ControlKind.Pad).IfNone(ControlKind.Bar),
                    Editor = number => Controls.Build(number, Kind, Arrangement, samples: Samples.Map(held => new ValueSamples<TInner>(held.Count, number.Value,
                        sample => new Driven<TInner>(sample) is T whole ? held.Picture(whole) : Fault.Of(EditingReason.Unfit, sample)))).Control,
                })
                : None;
    }

    [Description("An item that is of a kind, holds a value of it under a key, or fills an optional value of it")]
    private sealed record Fitting<T>(object Item) : IShapeReader<Option<T>> where T : notnull {
        public Option<T> Read<TInner>() where TInner : notnull
            => (Item switch {
                TInner held => Some(held),
                Entry<TInner> { Value: var held } => Some(held),
                _ => None,
            }).Bind(static held => (held, Some(held)) switch {
                (T whole, _) => Some(whole),
                (_, T optional) => Some(optional),
                _ => None,
            });
    }

    private sealed record Many<T>(FieldControls Controls, Bound<T> Values, Option<ControlKind> Kind, Option<Arrangement> Arrangement)
        : IShapeReader<View> where T : notnull {
        public View Read<TItem>() where TItem : notnull
            => Values switch {
                Bound<HashSet<TItem>> values => Controls.Offered<TItem>(values, values, Kind, Arrangement),
                _ => new Readout<T>(Values),
            };
    }

    internal Option<Bound<SessionLayout>> Layout { get; init; }
    internal Option<Arrangement> Results { get; init; }
    internal Option<Key> SharedColumns { get; init; }
    internal Seq<Command<Unit>> Actions { get; init; }
    internal Option<Key> Hover { get; init; }
    internal Search Find { get; init; } = Search.Everything;

    internal (View Control, Option<View> Link) Build<T>(Bound<T> source, Option<ControlKind> kind, Option<Arrangement> arrangement, Option<Func<T, Item<T>>> face = default,
        Option<Func<Bound<T>, View>> custom = default, Option<ValueSamples<T>> samples = default, Option<Func<Option<View>>> nested = default) where T : notnull {
        Option<Numbers<T>> numeric = Domain.Numbers<T>();
        Option<(Bound<bool> Held, Numbers<T> Numbers)> link =
            from layout in Layout
            from numbers in numeric
            where !numbers.Ordered && source.Settable && (source.Value || source.Reference).Exists(value => numbers.Read(value).Count > 1)
            select (layout.Linked(source.Key), numbers);
        Bound<T> bound = (from linked in link
                          where linked.Held.Value.IfNone(noneValue: false)
                          select source.Focused(static value => Some(value), linked.Numbers.Linked, source.Domain, source.Restored)).IfNone(source) with {
            Presets = source.Presets,
            Actions = source.Actions + Actions,
        };
        bool masked = TextField.Masked(bound.Domain, kind);
        View drawn = custom.Match(
            Some: draw => draw(bound),
            None: () => masked && bound is Bound<string> text
                ? new TextField(text) { Kind = kind.IfNone(ControlKind.Text) }
                : Chosen(bound, kind, Results || arrangement, face, numeric, samples, nested));
        View control = (drawn is ISlider slider ? slider.Placed(behind: samples.Bind(held => held.Shown(bound)).ToSeq(), columns: SharedColumns) : drawn).Showing(bound);
        return (control with {
            Key = bound.Key,
            Behavior = control.Behavior with {
                Lift = masked ? None : control.Behavior.Lift || Some(Lift.Text(_ => bound.Text)),
                Drop = control.Behavior.Drop || (bound.Settable ? Some(new Drop((transfer, _, _) => Dropped(bound, transfer))) : None),
            },
            Accessibility = control.Accessibility with {
                Value = masked ? None : control.Accessibility.Value || bound.Text,
            },
        }, link.Map<View>(linked => {
            Bound<bool> held = linked.Held with {
                Key = new Key.Named(nameof(SessionLayout.Linked)).Under(bound.Key),
                Name = Readout.Words.Write(source.Format.Culture, "Value.Link", ("field", bound.Name)),
            };
            return new Toggle(held) { Key = held.Key, Kind = ControlKind.Button, Content = [new View.Layers { Style = StyleRole.Lock }] };
        }));
    }

    [Description("Takes an item it offers by the key of that item, any other of its own kind within its limits, a color, or text it can read")]
    private static Fin<IO<Unit>> Dropped<T>(Bound<T> bound, DataTransfer transfer) where T : notnull {
        Func<T, Key> identity = Item.Identifier<T>().IfNone(static () => static item => Item.KeyOf(item));
        Seq<T> offered = Choices<T>.Offered(bound);
        return transfer switch {
            CarriedItems { Paths: var paths, Values: var values } => Held(paths.Head.Bind(static path => path.Last).Bind(key => offered.Find(item => identity(item) == key)
                || values.Head.Bind(Own).Filter(value => bound.Domain.Admitted(value).IsSucc) || Own(key).Filter(_ => offered.IsEmpty))),
            string text => Read(text.Trim()),
            Unicolour color => Held(Own(color)),
            null or Seq<FileSystemInfo> or SKData => Fault.Of(SkiaReason.Unfit, transfer),
        };

        static Option<T> Own(object value)
            => value is T held ? Some(held) : (StateShape.Of<T>() switch {
                StateShape.Maybe { Inner: var inner } => inner,
                var whole => whole,
            }).Read(new Fitting<T>(value));

        Fin<IO<Unit>> Held(Option<T> found) => found.Map(value => bound.Write(EditPhase.Commit, value)).ToFin(Fault.Of(SkiaReason.Unfit, transfer));

        Fin<IO<Unit>> Read(string typed)
            => (Own(typed) || offered.Find(item => string.Equals(bound.Domain.Written(bound.Format, item), typed, StringComparison.OrdinalIgnoreCase))).Match<Fin<IO<Unit>>>(
                Some: value => bound.Write(EditPhase.Commit, value),
                None: () => from measured in bound.Measured().ToFin(Fault.Of(SkiaReason.Unreadable, typed))
                            from basis in (bound.Value || bound.Reference).ToFin(Fault.Of(SkiaReason.Missing, bound.Key))
                            from accepted in measured.Parsed(basis, typed)
                            select bound.Mixed
                                ? bound.Edited(new Edit<T>(EditPhase.Commit, current => measured.Parsed(current, typed)))
                                : bound.Write(EditPhase.Commit, accepted));
    }

    // --- [CHOICE]

    private View Chosen<T>(Bound<T> bound, Option<ControlKind> kind, Option<Arrangement> arrangement, Option<Func<T, Item<T>>> face,
        Option<Numbers<T>> numeric, Option<ValueSamples<T>> samples, Option<Func<Option<View>>> nested) where T : notnull
        => bound switch {
            Bound<string> { Settable: false, Domain: Domain<string>.Any or Domain<string>.Text } text => new TextField(text) { Kind = kind.IfNone(ControlKind.Text) },
            { Settable: false } => new Readout<T>(bound) { Kind = kind },
            _ when DrivenValues.InnerShape(typeof(T)) is { IsSome: true } inner => inner.Bind(shape => shape.Read(new Driving<T>(this, bound, kind, arrangement, samples)))
                .IfNone(() => new Readout<T>(bound)),
            Bound<bool> flag => new Toggle(flag) { Kind = kind.IfNone(ControlKind.ToggleSwitch) },
            { Domain: Domain<T>.Offered } => Offered<T>(bound, bound, kind, arrangement, face),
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
            Bound<Seq<string>> texts => new ChoiceField<string>(texts),
            Bound<NodaTime.LocalDate> or Bound<NodaTime.LocalTime> or Bound<NodaTime.LocalDateTime> or Bound<NodaTime.DateInterval> or Bound<NodaTime.YearMonth>
                => new DateField<T>(bound) { Kind = kind.IfNone(ControlKind.Text) },
            Bound<Shortcut> chord => new ShortcutField(chord),
            _ => StateShape.Of<T>() switch {
                StateShape.Choice => Offered<T>(bound, bound, kind, arrangement, face),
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
            Query = Layout.Map(layout => layout.Query(bound.Key) with {
                Key = new Key.Named(nameof(SessionLayout.Queries)).Under(bound.Key),
                Name = Readout.Words.Write(bound.Format.Culture, "Search"),
                Format = bound.Format,
            }),
            Find = Find, Hover = Hover,
        };
}

internal sealed record ValueSamples<T>(int Count, Option<T> Current, Func<T, Fin<Option<ItemPicture>>> Picture) where T : notnull {
    internal Option<View> Shown(Bound<T> bound) {
        Seq<T> samples = bound.Domain.Spread(Current, Count, centered: true).Strict();
        return samples.IsEmpty ? None : Some(new View.Flex(PhysicalAxis.Horizontal, samples.Map(sample => Picture(sample).Match(
            Succ: picture => picture.Map(art => LivePicture.Pictured(art)).IfNone(static () => new View.Layers { Style = StyleRole.Well }),
            Fail: error => new View.Layers {
                Style = new(StyleRole.Well) { States = [StyleState.Refused] },
                Behavior = Behavior.None with { Help = Some<View>(new View.Text(error.Message)) },
            }).Grown())) {
            Style = ElementStyle.Styled(StyleRole.Field, ViewStyle.Unpainted with {
                Clips = true,
                Lengths = [(LengthProperty.Gap, new StyleLength(0f)), (LengthProperty.Inset, new StyleLength(0f))],
            }),
        }.Grown());
    }
}
