using System.Globalization;
using System.Linq.Expressions;
using System.Numerics;
using System.Reflection;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Row<TState> where TState : notnull {

    // --- [FACE]

    public Option<string> Name { get; init; }
    public Option<string> Help { get; init; }
    public Option<Icon> Icon { get => field || Name.Bind(name => Media.Icon.Embedded(typeof(TState).Assembly, name).ToOption()); init; }
    public Option<Shortcut> Keys { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;

    public Key Key
        => this switch {
            Field<TState> field => field.Property.Key,
            Command<TState> or Display<TState> or Group<TState> => new Key.Named(Name.IfNone(string.Empty)),
        };

    // --- [FACTORIES]

    public static Field<TState, T> Of<T>(Expression<Func<TState, T>> member) where T : notnull => new(Property.Of(member));

    public static Field<TState, T> Of<TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member)
        where TInner : notnull where T : notnull
        => new(Property.Of(outer, member));

    public static Items<TState, T> Each<T>(Expression<Func<TState, Seq<T>>> member) where T : notnull => new(Property.Of(member));

    public static Change<TState> Change(string name, Func<TState, Fin<TState>> change) => new(change) { Name = name };

    public static Effect<TState> Run(string name, Func<TState, Fin<IO<Unit>>> run) => new(run) { Name = name };

    public static Offer<TState, T> Choose<T>(string name, Func<TState, Seq<T>> offered, Func<TState, T, Fin<TState>> change) where T : notnull
        => new(offered, change) { Name = name };

    public static Display<TState> At<T>(string name, Func<TState, Spot, Option<T>> reading, Option<Scale> scale = default) where T : notnull
        => new((state, spot) => spot.Map(View (at) => new Reading<T>(scale.Fold(
            new Bound<T>(new Key.Named(name), name, reading(state, at), _ => IO.fail<Unit>(Fault.Of(UIReason.Derived, name))),
            static (bound, held) => bound with { Domain = new Domain<T>.Measured(held) })))) { Name = name };

    public static Display<TState> Show(string name, Func<TState, View> view) => new((state, _) => Some(view(state))) { Name = name };

    // --- [LIFTING]

    private protected static TRow Lifted<TOuter, TRow>(Row<TState> row, TRow lifted, Func<TOuter, Option<TState>> read) where TOuter : notnull where TRow : Row<TOuter>
        => (TRow)(((Row<TOuter>)lifted) with {
            Name = row.Name,
            Help = row.Help,
            Icon = row.Icon,
            Keys = row.Keys,
            Arrangement = row.Arrangement,
            Shown = outer => read(outer).Exists(row.Shown),
        });

    private protected static Func<TOuter, T, Item<T>> Faced<TOuter, T>(Func<TState, T, Item<T>> face, Func<TOuter, Option<TState>> read) where TOuter : notnull where T : notnull
        => (outer, value) => read(outer).Map(state => face(state, value)).IfNone(() => Item<T>.Named(outer, value));
}

public abstract record Field<TState> : Row<TState> where TState : notnull {
    public abstract Property<TState> Property { get; }

    internal abstract Option<ControlForm> Form { get; }

    public abstract R Read<R>(FieldReader<TState, R> reader);

    internal abstract Field<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull;
}

public abstract record FieldReader<TState, R> where TState : notnull {
    public abstract R Read<T>(Field<TState, T> field) where T : notnull;

    public abstract R Read<T>(Items<TState, T> items) where T : notnull;
}

public sealed record Field<TState, T>(Property<TState, T> Member) : Field<TState> where TState : notnull where T : notnull {
    public FieldForm<T> Control { get; init; } = new FieldForm<T>.Derived();
    public Func<TState, T, Item<T>> Face { get; init; } = Item<T>.Named;
    public Seq<(string Name, T Value)> Presets { get; init; }

    public override Property<TState> Property => Member;

    internal override Option<ControlForm> Form
        => Control switch {
            FieldForm<T>.Stated { Form: var form } => Some(form),
            FieldForm<T>.Derived or FieldForm<T>.Drawn => None,
        };

    public override R Read<R>(FieldReader<TState, R> reader) => reader.Read(this);

    internal override Field<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => Lifted(this, new Field<TOuter, T>(Member.Under(read, write)) {
            Control = Control,
            Face = Faced(Face, read),
            Presets = Presets,
        }, read);
}

public sealed record Items<TState, T>(Property<TState, Seq<T>> Member) : Field<TState> where TState : notnull where T : notnull {
    private static readonly ParameterExpression s_item = Expression.Parameter(typeof(T));
    private static readonly Option<Func<T, Key>> s_identity = StateShape.Of<T>() switch {
        StateShape.Record { Members: var members } => Seq(new Key.Named("Id"), new Key.Named("Name"))
            .Choose(key => members.Find(member => member.Key == key))
            .Head
            .Bind(static member => member.Info)
            .Map(static info => Expression.Lambda<Func<T, object?>>(Expression.Convert(Expression.MakeMemberAccess(s_item, info), typeof(object)), s_item).Compile())
            .Map<Func<T, Key>>(static read => item => read(item) switch {
                Key key => key,
                var value => new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{value}")),
            }),
        StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => None,
    };

    public Option<ControlForm> Control { get; init; }
    public Func<TState, T, bool> Holds { get; init; } = static (_, _) => true;
    public Func<TState, T, Item<T>> Face { get; init; } = Item<T>.Named;
    public Option<Func<T, Key>> Identity { get; init; } = s_identity;
    public Option<Field<TState>> Selected { get; init; }
    public Option<Command<TState>> Added { get; init; }
    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;

    public override Property<TState> Property => Member;

    internal override Option<ControlForm> Form => Control;

    public override R Read<R>(FieldReader<TState, R> reader) => reader.Read(this);

    internal override Items<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => Lifted(this, new Items<TOuter, T>(Member.Under(read, write)) {
            Control = Control,
            Holds = (outer, item) => read(outer).Exists(state => Holds(state, item)),
            Face = Faced(Face, read),
            Identity = Identity,
            Selected = Selected.Map(field => field.Under(read, write)),
            Added = Added.Map(command => command.Under(read, write)),
            Ordered = Ordered,
            Removable = Removable,
        }, read);
}

public abstract record Command<TState> : Row<TState> where TState : notnull {
    public Emphasis Emphasis { get; init; } = Emphasis.Standard;

    public abstract Func<TState, Fin<Unit>> Ready { get; }

    public abstract R Read<R>(CommandReader<TState, R> reader);

    internal Command<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull
        => Lifted(this, Within(read, write) with { Emphasis = Emphasis }, read);

    private protected abstract Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull;
}

public abstract record CommandReader<TState, R> where TState : notnull {
    public abstract R Read(Change<TState> change);

    public abstract R Read(Effect<TState> effect);

    public abstract R Read<T>(Offer<TState, T> offer) where T : notnull;
}

public sealed record Change<TState>(Func<TState, Fin<TState>> Apply) : Command<TState> where TState : notnull {
    public override Func<TState, Fin<Unit>> Ready => state => Apply(state).Map(static _ => unit);

    public override R Read<R>(CommandReader<TState, R> reader) => reader.Read(this);

    private protected override Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new Change<TOuter>(new Edit<TState>(EditPhase.Commit, Apply).In(read, write).Change);
}

public sealed record Effect<TState>(Func<TState, Fin<IO<Unit>>> Run) : Command<TState> where TState : notnull {
    public new Func<TState, Fin<IO<Unit>>> Run { get; init; } = Run;

    public override Func<TState, Fin<Unit>> Ready => state => Run(state).Map(static _ => unit);

    public override R Read<R>(CommandReader<TState, R> reader) => reader.Read(this);

    private protected override Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new Effect<TOuter>(outer => read(outer).ToFin(Fault.Of(UIReason.Missing, typeof(TState))).Bind(Run));
}

public sealed record Offer<TState, T>(Func<TState, Seq<T>> Offered, Func<TState, T, Fin<TState>> Apply) : Command<TState> where TState : notnull where T : notnull {
    public Func<TState, T, Item<T>> Face { get; init; } = Item<T>.Named;

    public override Func<TState, Fin<Unit>> Ready
        => state => Offered(state)
            .Map(item => Apply(state, item).Map(static _ => unit))
            .Fold(FinFail<Unit>(Fault.Of(UIReason.Missing, typeof(T))), static (held, next) => held | next);

    public override R Read<R>(CommandReader<TState, R> reader) => reader.Read(this);

    private protected override Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new Offer<TOuter, T>(
            outer => read(outer).ToSeq().Bind(Offered),
            (outer, item) => new Edit<TState>(EditPhase.Commit, state => Apply(state, item)).In(read, write).Change(outer)) {
            Face = Faced(Face, read),
        };
}

public sealed record Display<TState>(Func<TState, Option<Spot>, Option<View>> View) : Row<TState> where TState : notnull;

public readonly record struct Spot(Vector2 Point, Vector2 Share, Key Region, Option<double> Depth);

public sealed record Group<TState>(params Seq<Row<TState>> Rows) : Row<TState> where TState : notnull {

    // --- [DERIVATION]

    private static readonly ParameterExpression s_state = Expression.Parameter(typeof(TState));
    private static readonly Lazy<Seq<Group<TState>>> s_derived = new(static () => Grouped(StateShape.Of<TState>()));

    public static Seq<Group<TState>> Derived => s_derived.Value;

    // --- [STATE]

    public Option<Field<TState, bool>> On { get; init; }
    public Seq<Command<TState>> Actions { get; init; }
    public bool Folded { get; init; }

    // --- [LIFTING]

    public Group<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull
        => Lifted(this, new Group<TOuter>(Rows.Map(Row<TOuter> (row) => row switch {
            Field<TState> field => field.Under(read, write),
            Command<TState> command => command.Under(read, write),
            Display<TState> display => Lifted(display, new Display<TOuter>((outer, spot) => read(outer).Bind(state => display.View(state, spot))), read),
            Group<TState> group => group.Under(read, write),
        })) {
            On = On.Map(on => on.Under(read, write)),
            Actions = Actions.Map(action => action.Under(read, write)),
            Folded = Folded,
        }, read);

    // --- [SHAPES]

    private static Seq<Group<TState>> Grouped(StateShape shape)
        => shape switch {
            StateShape.Record { Members: var members }
                => Seq(new Group<TState>(members.Filter(static member => member.Shape is not StateShape.Record).Bind(Membered([typeof(TState)]))))
                        .Filter(static group => !group.Rows.IsEmpty)
                    + members.Filter(static member => member.Shape is StateShape.Record).Bind(Membered([typeof(TState)])).Choose(static row => row switch {
                        Group<TState> group => Some(group),
                        Field<TState> or Command<TState> or Display<TState> => None,
                    }),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => [new Group<TState>(Whole(shape, []))],
        };

    private static Seq<Row<TState>> Whole(StateShape shape, Seq<Type> path)
        => shape switch {
            StateShape.Record => Expanded(shape, path),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Optional => Rowed(Rooted, shape, path),
        };

    private static Field<TState, TState> Rooted => Of(static state => state);

    private static Seq<Row<TState>> Expanded(StateShape shape, Seq<Type> path)
        => path.Exists(static seen => seen == typeof(TState)) ? [] : Spread(shape, path.Add(typeof(TState)));

    private static Seq<Row<TState>> Spread(StateShape shape, Seq<Type> path)
        => shape switch {
            StateShape.Record { Members: var members } => members.Bind(Membered(path)),
            StateShape.Cases { Of: var cases } => cases.Bind(held => held.Shape.Read(new Opening.Case(held.Name, held.Shape, path))),
            StateShape.Optional { Of: var inner } => inner.Read(new Opening.Inner(inner, path)),
            StateShape.Sequence => typeof(TState) switch {
                { IsConstructedGenericType: true, GenericTypeArguments: [var key, var value] } map
                    when map.GetGenericTypeDefinition() is var definition
                        && (definition == typeof(HashMap<,>) || definition == typeof(Map<,>))
                        && StateShape.Of(key) is StateShape.Choice { Items: var keys } chosen
                    => chosen.Read(new Opening.Keyed(StateShape.Of(value), keys)),
                _ => [],
            },
            StateShape.Value or StateShape.Choice => [],
        };

    private static Func<StateShape.Member, Seq<Row<TState>>> Membered(Seq<Type> path)
        => member => member.Info.ToSeq().Bind(info => member.Shape.Read(new Opening.Member(info, member.Shape, path)));

    private static Seq<Row<TState>> Rowed<T>(Field<TState, T> field, StateShape shape, Seq<Type> path) where T : notnull
        => shape switch {
            StateShape.Record => [Nested(field, shape, path) with { Name = field.Member.Name, Help = field.Member.Help }],
            StateShape.Sequence { Element: var element } => element.Read(new Opening.Listed(field.Member)) switch {
                { IsEmpty: true } => [field, .. Nested(field, shape, path).Rows],
                var items => items,
            },
            StateShape.Value or StateShape.Choice => [field],
            StateShape.Cases or StateShape.Optional => [field, .. Nested(field, shape, path).Rows],
        };

    private static Group<TState> Nested<T>(Field<TState, T> field, StateShape shape, Seq<Type> path) where T : notnull
        => new Group<T>(Group<T>.Expanded(shape, path)).Under(field.Member.Read, field.Member.Write.IfNone(() => (_, _) => Fault.Of(UIReason.Derived, field.Member.Key)));

    // --- [OPENINGS]

    private abstract record Opening : IShapeReader<Seq<Row<TState>>> {
        public abstract Seq<Row<TState>> Read<T>() where T : notnull;

        internal sealed record Member(MemberInfo Info, StateShape Shape, Seq<Type> Path) : Opening {
            public override Seq<Row<TState>> Read<T>() => Rowed(Of(Expression.Lambda<Func<TState, T>>(Expression.MakeMemberAccess(s_state, Info), s_state)), Shape, Path);
        }

        internal sealed record Listed(Property<TState> Member) : Opening {
            public override Seq<Row<TState>> Read<T>()
                => Member switch {
                    Property<TState, Seq<T>> held => [new Items<TState, T>(held)],
                    _ => [],
                };
        }

        internal sealed record Case(string Name, StateShape Shape, Seq<Type> Path) : Opening {
            public override Seq<Row<TState>> Read<T>()
                => Group<T>.Expanded(Shape, Path) switch {
                    { IsEmpty: true } => [],
                    var rows => [new Group<T>(rows).Under<TState>(
                        static state => state switch {
                            T held => Some(held),
                            _ => None,
                        },
                        static (_, held) => held switch {
                            TState made => FinSucc(made),
                            _ => Fault.Of(UIReason.Derived, typeof(TState)),
                        }) with { Name = Name }],
                };
        }

        internal sealed record Inner(StateShape Shape, Seq<Type> Path) : Opening {
            public override Seq<Row<TState>> Read<T>()
                => new Group<T>(Group<T>.Whole(Shape, Path)).Under<TState>(
                    static state => state switch {
                        Option<T> held => held,
                        T held => Some(held),
                        _ => None,
                    },
                    static (_, inner) => (Some(inner), inner) switch {
                        (TState made, _) => FinSucc(made),
                        (_, TState made) => FinSucc(made),
                        _ => Fault.Of(UIReason.Derived, typeof(TState)),
                    }).Rows;
        }

        internal sealed record Keyed(StateShape Value, Seq<(string Name, object Item)> Items) : Opening {
            public override Seq<Row<TState>> Read<T>() => Value.Read(new Entries<T>(Items.Choose(static item => item.Item is T key ? Some((item.Name, Key: key)) : None)));
        }

        internal sealed record Entries<TKey>(Seq<(string Name, TKey Key)> Keys) : Opening where TKey : notnull {
            public override Seq<Row<TState>> Read<T>()
                => Keys.Map(static Row<TState> (entry) => new Field<TState, T>(new Property<TState, T>(new Key.Named(entry.Name), entry.Name, state => state switch {
                    HashMap<TKey, T> map => map.Find(entry.Key),
                    Map<TKey, T> map => map.Find(entry.Key),
                    _ => None,
                }) {
                    Write = (state, value) => state switch {
                        HashMap<TKey, T> map when map.AddOrUpdate(entry.Key, value) is TState made => FinSucc(made),
                        Map<TKey, T> map when map.AddOrUpdate(entry.Key, value) is TState made => FinSucc(made),
                        _ => Fault.Of(UIReason.Derived, entry.Name),
                    },
                }));
        }
    }
}

[SmartEnum]
public sealed partial class Emphasis {
    public static readonly Emphasis Standard = new(), Primary = new(), Destructive = new();
}

public closed record Arrangement {
    public sealed record Form : Arrangement;

    public sealed record Line : Arrangement;

    public sealed record Icons : Arrangement;

    public sealed record List : Arrangement;

    public sealed record Outline : Arrangement;

    public sealed record Table : Arrangement;

    public sealed record Frames : Arrangement {
        public Sizing Height { get; init; } = Sizing.Content;
    }

    public sealed record Gallery : Arrangement {
        public Sizing Tile { get; init; } = Sizing.Content;
    }

    public sealed record Tabs : Arrangement;
}

[SmartEnum]
public sealed partial class ControlForm {
    private static readonly Func<StateShape, bool> s_flag = static shape => shape is StateShape.Optional || (shape is StateShape.Value && Holds<bool>(shape));
    private static readonly Func<StateShape, bool> s_series = static shape => Measured(shape) || (shape is StateShape.Sequence { Element: var element } && Measured(element));
    private static readonly Func<StateShape, bool> s_point = static shape => Numbers(shape, 2, 3) || Holds<UnitPoint>(shape);
    private static readonly Func<StateShape, bool> s_offered = static shape => shape is StateShape.Choice or StateShape.Cases or StateShape.Value or StateShape.Record
        || shape is StateShape.Sequence { Element: StateShape.Choice };
    private static readonly Func<StateShape, bool> s_color = Holds<Unicolour>;
    private static readonly Func<StateShape, bool> s_text = Holds<string>;

    public static readonly ControlForm Switch = new(s_flag);
    public static readonly ControlForm Check = new(s_flag);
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
    public static readonly ControlForm Path = new(static shape => (shape is StateShape.Value { Quantity.IsNone: true } && !Holds<bool>(shape)) || shape.Type.IsAssignableTo(typeof(FileSystemInfo)));
    public static readonly ControlForm Stat = new(Measured);
    public static readonly ControlForm Spark = new(s_series);
    public static readonly ControlForm Summary = new(static shape => shape is StateShape.Record);

    public Func<StateShape, bool> Takes { get; }

    private static bool Holds<T>(StateShape shape) => shape.Type == typeof(T);

    private static bool Measured(StateShape shape) => shape is StateShape.Value { Quantity.IsSome: true };

    private static bool Numbers(StateShape shape, int least, int most)
        => shape is StateShape.Record { Members: var members } && members.Count >= least && members.Count <= most && members.ForAll(static member => Measured(member.Shape));
}

public closed record FieldForm<T> where T : notnull {
    public sealed record Derived : FieldForm<T>;

    public sealed record Stated(ControlForm Form) : FieldForm<T>;

    public sealed record Drawn(Func<Bound<T>, View> Draw) : FieldForm<T>;

    public static implicit operator FieldForm<T>(ControlForm form) => new Stated(form);
}

public sealed record Item<T>(string Name) where T : notnull {
    public Option<string> Section { get; init; }
    public Option<Icon> Icon { get; init; }
    public Option<ItemPicture> Picture { get; init; }
    public Option<string> Note { get; init; }
    public Option<Progress> Progress { get; init; }
    public Option<Field<T, bool>> On { get; init; }
    public Option<Field<T>> Value { get; init; }
    public Seq<Group<T>> Body { get; init; }
    public Seq<Command<T>> Actions { get; init; }

    public static Item<T> Named<TState>(TState _, T value) => new(StateShape.Of<T>().Named(value).IfNone(() => string.Create(CultureInfo.CurrentCulture, $"{value}")));
}

public closed record ItemPicture {
    public sealed record Still(ImageSource Source) : ItemPicture;

    public sealed record Drawn(View View) : ItemPicture;

    public sealed record Live(object Identity, Func<SKSizeI, IO<SKImage>> Render) : ItemPicture;
}

public closed record Progress {
    public sealed record Waiting : Progress;

    public sealed record Running(Option<(long Done, long Total)> Work) : Progress {
        public Option<Fraction> Share
            => Work.Bind(static work => work.Total switch {
                > 0L => Fraction.Validated((float)((double)work.Done / work.Total)).ToOption(),
                _ => None,
            });
    }

    public sealed record Done : Progress;

    public sealed record Failed(Error Reason) : Progress;
}
