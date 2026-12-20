using System.Globalization;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Wacton.Unicolour;

namespace Rasm.Skia.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Field<TState> : Row<TState> where TState : notnull {
    public abstract Property<TState> Property { get; }

    public Option<Group<TState>> Folded { get; init; }
    public Seq<Command<TState>> Actions { get; init; }

    public Option<(int Count, Func<TState, Option<ItemPicture>> Picture)> Steps { get; init; }
    public Option<(Command<TState> Command, Func<TState, bool> Active)> Action { get; init; }

    internal abstract Option<ControlForm> Form { get; }

    internal virtual Seq<Row<TState>> Supplemental
        => [.. Folded.ToSeq(), .. Actions, .. Action.Map(static action => action.Command).ToSeq()];

    public abstract TResult Read<TResult>(FieldReader<TState, TResult> reader);

    private protected TField Nested<TOuter, TField>(TField field, Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        where TOuter : notnull where TField : Field<TOuter>
        => (TField)(((Field<TOuter>)Lifted(this, field, read)) with {
            Folded = Folded.Map(group => group.Under(read, write)),
            Actions = Actions.Map(action => action.Under(read, write)),
            Steps = Steps.Map<(int, Func<TOuter, Option<ItemPicture>>)>(steps => (steps.Count, outer => read(outer).Bind(steps.Picture))),
            Action = Action.Map<(Command<TOuter>, Func<TOuter, bool>)>(action => (action.Command.Under(read, write), outer => read(outer).Exists(action.Active))),
        });

    internal abstract Field<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull;
}

public abstract record FieldReader<TState, TResult> where TState : notnull {
    public abstract TResult Read<T>(Field<TState, T> field) where T : notnull;

    public abstract TResult Read<T>(Items<TState, T> items) where T : notnull;
}

public sealed record Field<TState, T>(Property<TState, T> Member) : Field<TState> where TState : notnull where T : notnull {
    public FieldForm<T> Control { get; init; } = new FieldForm<T>.Derived();
    public Func<TState, T, Item<T>> Face { get; init; } = Item.Named;
    public Seq<(string Name, T Value)> Presets { get; init; }

    public override Property<TState> Property => Member;

    internal override Option<ControlForm> Form
        => Control switch {
            FieldForm<T>.Stated { Form: var form } => Some(form),
            FieldForm<T>.Derived or FieldForm<T>.Drawn => None,
        };

    public override TResult Read<TResult>(FieldReader<TState, TResult> reader) => reader.Read(this);

    internal override Field<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => Nested(new Field<TOuter, T>(Member.Under(read, write)) {
            Control = Control,
            Face = Faced(Face, read),
            Presets = Presets,
        }, read, write);
}

public sealed record Items<TState, T>(Property<TState, Seq<T>> Member) : Field<TState> where TState : notnull where T : notnull {
    private static readonly Option<Func<T, Key>> s_identity = StateShape.Of<T>() switch {
        StateShape.Record { Members: var members } => members.Find(static member => member.Identifies)
            .Bind(static member => member is StateMember<T> owned ? owned.Read(new Identifier()) : None),
        StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => None,
    };

    public Option<ControlForm> Control { get; init; }
    public Func<TState, T, bool> Holds { get; init; } = static (_, _) => true;
    public Func<TState, T, Item<T>> Face { get; init; } = Item.Named;
    public Option<Func<T, Key>> Identity { get; init; } = s_identity;
    public Option<Field<TState>> Selected { get; init; }
    public Option<Command<TState>> Added { get; init; }
    public Option<Func<TState, T, float>> Weight { get; init; }
    public Option<Func<TState, Option<T>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<TState, T, IO<Unit>>> Activated { get; init; }
    public Option<Func<TState, T, Edit<string>, IO<Unit>>> Renamed { get; init; }
    public Option<Func<TState, HashSet<Key>, IO<Unit>>> Viewed { get; init; }
    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;

    public override Property<TState> Property => Member;

    internal override Option<ControlForm> Form => Control;

    internal override Seq<Row<TState>> Supplemental => [.. base.Supplemental, .. Selected.ToSeq(), .. Added.ToSeq()];

    public override TResult Read<TResult>(FieldReader<TState, TResult> reader) => reader.Read(this);

    private sealed record Identifier : IMemberReader<T, Option<Func<T, Key>>> {
        public Option<Func<T, Key>> Read<TMember>(StateMember<T, TMember> member) where TMember : notnull
            => Some<Func<T, Key>>(item => member.Get(item).Map(static value => value switch {
                Key key => key,
                var other => new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{other}")),
            }).IfNone(static () => new Key.Path([])));
    }

    internal override Items<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) {
        IO<TState> Owner(TOuter outer) => IO.lift(read(outer).ToFin(Fault.Of(SkiaReason.Missing, Member.Key)));
        return Nested(new Items<TOuter, T>(Member.Under(read, write)) {
            Control = Control,
            Holds = (outer, item) => read(outer).Exists(state => Holds(state, item)),
            Face = Faced(Face, read),
            Identity = Identity,
            Weight = Weight.Map<Func<TOuter, T, float>>(weight => (outer, item) => read(outer).Map(state => weight(state, item)).IfNone(0f)),
            Hovered = Hovered.Map<Func<TOuter, Option<T>, IO<Unit>>>(hovered => (outer, item) => Owner(outer).Bind(state => hovered(state, item))),
            Activated = Activated.Map<Func<TOuter, T, IO<Unit>>>(activated => (outer, item) => Owner(outer).Bind(state => activated(state, item))),
            Renamed = Renamed.Map<Func<TOuter, T, Edit<string>, IO<Unit>>>(renamed => (outer, item, edit) => Owner(outer).Bind(state => renamed(state, item, edit))),
            Viewed = Viewed.Map<Func<TOuter, HashSet<Key>, IO<Unit>>>(viewed => (outer, keys) => Owner(outer).Bind(state => viewed(state, keys))),
            Selected = Selected.Map(field => field.Under(read, write)),
            Added = Added.Map(command => command.Under(read, write)),
            Ordered = Ordered,
            Removable = Removable,
        }, read, write);
    }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public sealed partial class ControlForm {
    private static readonly Func<StateShape, bool> s_flag = static shape => shape is StateShape.Maybe || (shape is StateShape.Value && Holds<bool>(shape));
    private static readonly Func<StateShape, bool> s_series = static shape => Measured(shape) || (shape is StateShape.Sequence { Element: var element } && Measured(element));
    private static readonly Func<StateShape, bool> s_point = static shape => Numbers(shape, 2, 3) || Holds<UnitPoint>(shape);
    private static readonly Func<StateShape, bool> s_offered = static shape => shape is StateShape.Choice or StateShape.Cases or StateShape.Value or StateShape.Record
        or StateShape.Sequence { Element: StateShape.Choice };
    private static readonly Func<StateShape, bool> s_color = Holds<Unicolour>;
    private static readonly Func<StateShape, bool> s_text = Holds<string>;

    public static readonly ControlForm Lever = new(s_flag);
    public static readonly ControlForm Check = new(s_flag);
    public static readonly ControlForm Momentary = new(s_flag);
    public static readonly ControlForm Button = new(s_flag);
    public static readonly ControlForm Bar = new(static shape => s_series(shape) || Numbers(shape, 2, int.MaxValue));
    public static readonly ControlForm Scrub = new(Measured);
    public static readonly ControlForm Stepper = new(Measured);
    public static readonly ControlForm Dial = new(Measured);
    public static readonly ControlForm Meter = new(Measured);
    public static readonly ControlForm Gauge = new(Measured);
    public static readonly ControlForm Pad = new(static shape => s_point(shape) || Holds<UnitLine>(shape) || Holds<UnitRect>(shape) || Holds<ToneCurve>(shape));
    public static readonly ControlForm Sphere = new(s_point);
    public static readonly ControlForm Menu = new(s_offered);
    public static readonly ControlForm Radio = new(s_offered);
    public static readonly ControlForm Ring = new(s_offered);
    public static readonly ControlForm Wheel = new(s_color);
    public static readonly ControlForm Swatches = new(s_color);
    public static readonly ControlForm Entry = new(s_text);
    public static readonly ControlForm Paragraph = new(s_text);
    public static readonly ControlForm Search = new(s_text);
    public static readonly ControlForm Secret = new(s_text);
    public static readonly ControlForm Code = new(s_text);
    public static readonly ControlForm Tokens = new(static shape => shape is StateShape.Sequence { Element: var element } && (element is StateShape.Choice || s_text(element)));
    public static readonly ControlForm Path = new(static shape =>
        (shape is StateShape.Value { Notation.IsNone: true } && !Holds<bool>(shape)) || shape.Type.IsAssignableTo(typeof(FileSystemInfo)));
    public static readonly ControlForm Stat = new(Measured);
    public static readonly ControlForm Spark = new(s_series);
    public static readonly ControlForm Summary = new(static shape => shape is StateShape.Record);

    public Func<StateShape, bool> Takes { get; }

    private static bool Holds<T>(StateShape shape) => shape.Type == typeof(T);

    private static bool Measured(StateShape shape) => shape is StateShape.Value { Notation.IsSome: true };

    private static bool Numbers(StateShape shape, int least, int most)
        => shape is StateShape.Record { Members: var members } && members.Count >= least && members.Count <= most && members.ForAll(static member => Measured(member.Shape));
}

public closed record FieldForm<T> where T : notnull {
    public sealed record Derived : FieldForm<T>;

    public sealed record Stated(ControlForm Form) : FieldForm<T>;

    public sealed record Drawn(Func<Bound<T>, View> Draw) : FieldForm<T>;

    public static implicit operator FieldForm<T>(ControlForm form) => new Stated(form);
}
