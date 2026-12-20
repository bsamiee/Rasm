using System.Globalization;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Presentation.Controls;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Presentation.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Row<TState> where TState : notnull {

    // --- [FACE]

    public Option<string> Name {
        get
            => field || this switch {
                Field<TState> held => Some(held.Property.Name),
                Command<TState> or Display<TState> or Group<TState> => None,
            };
        init;
    }

    public Seq<string> Terms { get; init; }
    public Option<string> Help { get; init; }
    public Option<Icon> Icon { get => field || Name.Bind(static name => Media.Icon.Embedded(typeof(TState).Assembly, name).ToOption()); init; }
    public Option<Shortcut> Keys { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;

    public Option<Key> Key {
        get => this switch {
            Field<TState> held => held.Property.Key,
            Command<TState> or Display<TState> or Group<TState> => field || Name.Map(static name => (Key)new Key.Named(name)),
        };
        init;
    }

    // --- [LIFTING]

    private protected static TRow Lifted<TOuter, TRow>(Row<TState> row, TRow lifted, Func<TOuter, Option<TState>> read) where TOuter : notnull where TRow : Row<TOuter>
        => (TRow)(((Row<TOuter>)lifted) with {
            Name = row.Name,
            Key = row.Key,
            Terms = row.Terms,
            Help = row.Help,
            Icon = row.Icon,
            Keys = row.Keys,
            Arrangement = row.Arrangement,
            Shown = outer => read(outer).Exists(row.Shown),
        });

    private protected static Func<TOuter, T, Item<T>> Faced<TOuter, T>(Func<TState, T, Item<T>> face, Func<TOuter, Option<TState>> read) where TOuter : notnull where T : notnull
        => (outer, value) => read(outer).Map(state => face(state, value)).IfNone(() => Item.Named(outer, value));
}

public abstract record Field<TState> : Row<TState> where TState : notnull {
    public abstract Property<TState> Property { get; }

    public Option<Group<TState>> Folded { get; init; }
    public Seq<Command<TState>> Actions { get; init; }

    public Option<(int Count, Func<TState, Option<ItemPicture>> Picture)> Steps { get; init; }
    public Option<(Command<TState> Command, Func<TState, bool> Active)> Action { get; init; }

    internal abstract Option<ControlForm> Form { get; }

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

    public override TResult Read<TResult>(FieldReader<TState, TResult> reader) => reader.Read(this);

    private sealed record Identifier : IMemberReader<T, Option<Func<T, Key>>> {
        public Option<Func<T, Key>> Read<TMember>(StateMember<T, TMember> member) where TMember : notnull
            => Some<Func<T, Key>>(item => member.Get(item).Map(static value => value switch {
                Key key => key,
                var other => new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{other}")),
            }).IfNone(static () => new Key.Path([])));
    }

    internal override Items<TOuter, T> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) {
        IO<TState> Owner(TOuter outer) => IO.lift(read(outer).ToFin(Fault.Of(PresentationReason.Missing, Member.Key)));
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

public abstract record Command<TState> : Row<TState> where TState : notnull {
    public Emphasis Emphasis { get; init; } = Emphasis.Standard;

    public abstract Func<TState, Fin<Unit>> Ready { get; }

    public abstract TResult Read<TResult>(CommandReader<TState, TResult> reader);

    internal Command<TOuter> Under<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull
        => Lifted(this, Within(read, write) with { Emphasis = Emphasis }, read);

    private protected abstract Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write) where TOuter : notnull;
}

public abstract record CommandReader<TState, TResult> where TState : notnull {
    public abstract TResult Read(Update<TState> change);

    public abstract TResult Read(Operation<TState> effect);

    public abstract TResult Read<T>(Offer<TState, T> offer) where T : notnull;
}

public sealed record Update<TState>(Func<TState, Fin<TState>> Apply) : Command<TState> where TState : notnull {
    public override Func<TState, Fin<Unit>> Ready => state => Apply(state).Map(static _ => unit);

    public override TResult Read<TResult>(CommandReader<TState, TResult> reader) => reader.Read(this);

    private protected override Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new Update<TOuter>(new Edit<TState>(EditPhase.Commit, Apply).In(read, write).Change);
}

public sealed record Operation<TState>(Func<TState, Fin<IO<Unit>>> Effect) : Command<TState> where TState : notnull {
    public override Func<TState, Fin<Unit>> Ready => state => Effect(state).Map(static _ => unit);

    public override TResult Read<TResult>(CommandReader<TState, TResult> reader) => reader.Read(this);

    private protected override Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new Operation<TOuter>(outer => read(outer).ToFin(Fault.Of(PresentationReason.Missing, typeof(TState))).Bind(Effect));
}

public sealed record Offer<TState, T>(Func<TState, Seq<T>> Offered, Func<TState, T, Fin<TState>> Apply) : Command<TState> where TState : notnull where T : notnull {
    public Func<TState, T, Item<T>> Face { get; init; } = Item.Named;

    public override Func<TState, Fin<Unit>> Ready
        => state => Offered(state).FoldWhile(
            Fin.Fail<Unit>(Fault.Of(PresentationReason.Missing, typeof(T))),
            (held, item) => held | Apply(state, item).Map(static _ => unit),
            static step => step.State.IsFail);

    public override TResult Read<TResult>(CommandReader<TState, TResult> reader) => reader.Read(this);

    private protected override Command<TOuter> Within<TOuter>(Func<TOuter, Option<TState>> read, Func<TOuter, TState, Fin<TOuter>> write)
        => new Offer<TOuter, T>(
            outer => read(outer).ToSeq().Bind(Offered),
            (outer, item) => new Edit<TState>(EditPhase.Commit, state => Apply(state, item)).In(read, write).Change(outer)) {
            Face = Faced(Face, read),
        };
}

public sealed record Display<TState>(Func<TState, Option<Spot>, Option<View>> View) : Row<TState> where TState : notnull;

public sealed record Spot(Vector2 Point, Vector2 Share, Key Region, Option<double> Depth);

public sealed record Group<TState>(params Seq<Row<TState>> Rows) : Row<TState> where TState : notnull {

    // --- [DERIVATION]

    internal static readonly Lazy<Seq<Group<TState>>> s_shaped = new(static () => Grouped(StateShape.Of<TState>()));
    internal static readonly Lazy<Seq<Group<TState>>> s_opened = new(static () => StateShape.Of<TState>() switch {
        StateShape.Record => s_shaped.Value,
        (StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe) and var shape
            => Seq(new Group<TState>(Expanded(shape, []))).Filter(static group => !group.Rows.IsEmpty),
    });

    // --- [STATE]

    public Option<Field<TState, bool>> On { get; init; }
    public Seq<Command<TState>> Actions { get; init; }
    public Option<string> Template { get; init; }
    public Func<TState, Seq<(string Name, MessageValue Value)>> Args { get; init; } = static _ => [];
    public bool Folded { get; init; }
    public Func<Snapshot<TState>, SessionView, SolvedTheme, Bound<string>, Seq<Row<TState>>> Content { get; init; } = static (_, _, _, _) => [];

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
            Content = (snapshot, session, theme, query) => new Group<TState>(Content(
                new Snapshot<TState>(snapshot.Targets.Choose(read), (_, edit) => snapshot.Edited(
                    Property.Of(static (TOuter state) => state), edit.In(read, write))) {
                    Default = snapshot.Default.Bind(read), Committed = snapshot.Committed.Map(targets => targets.Choose(read)),
                    Refused = snapshot.Refused, Hovered = snapshot.Hovered,
                    Held = snapshot.Held, Locked = snapshot.Locked, Format = snapshot.Format,
                }, session, theme, query)).Under(read, write).Rows,
            Template = Template,
            Args = outer => read(outer).Map(Args).IfNone([]),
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
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [new Group<TState>(Whole(shape, []))],
        };

    private static Seq<Row<TState>> Whole(StateShape shape, Seq<Type> path)
        => shape switch {
            StateShape.Record => Expanded(shape, path),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping
                or StateShape.Maybe => Rowed(Row.Of<TState, TState>(static state => state), shape, path),
        };

    private static Seq<Row<TState>> Expanded(StateShape shape, Seq<Type> path) => path.Exists(static seen => seen == typeof(TState)) ? [] : Spread(shape, path.Add(typeof(TState)));

    private static Seq<Row<TState>> Spread(StateShape shape, Seq<Type> path)
        => shape switch {
            StateShape.Record { Members: var members } => members.Bind(Membered(path)),
            StateShape.Cases { Variants: var cases } => cases.Bind(held => held.Shape.Read(new Opening.Case(held.Name, held.Shape, path))),
            StateShape.Maybe { Inner: var inner } => inner.Read(new Opening.Inner(inner, path)),
            StateShape.Mapping {
                Index: StateShape.Choice { Items: var keys } chosen, Element: var element,
                Indexed: var indexed,
            } => chosen.Read(new Opening.Keyed(indexed, element, keys)),
            StateShape.Value or StateShape.Choice or StateShape.Sequence or StateShape.Mapping => [],
        };

    private static Func<StateMember, Seq<Row<TState>>> Membered(Seq<Type> path) => member => member.Shape.Read(new Opening.Member(member.Key, member.Shape, path));

    private static Seq<Row<TState>> Rowed<T>(Field<TState, T> field, StateShape shape, Seq<Type> path) where T : notnull
        => shape switch {
            StateShape.Record { Lead: { IsSome: true } lead, Members: var members }
                => lead.ToSeq().Bind(held => held.Shape.Read(new Opening.Led(field.Member.Key, held.Key, members.Filter(member => member.Key != held.Key), path))),
            StateShape.Record => [Nested(field, shape, path) with { Name = field.Member.Name, Help = field.Member.Help }],
            StateShape.Sequence { Element: var element } => element.Read(new Opening.Listed(field.Member)) switch {
                { IsEmpty: true } => [field, .. Nested(field, shape, path).Rows],
                var items => items,
            },
            StateShape.Value or StateShape.Choice => [field],
            StateShape.Cases or StateShape.Mapping or StateShape.Maybe => [field, .. Nested(field, shape, path).Rows],
        };

    private static Group<TState> Nested<T>(Field<TState, T> field, StateShape shape, Seq<Type> path) where T : notnull
        => new Group<T>(Group<T>.Expanded(shape, path)).Under(field.Member.Read, field.Member.Write.IfNone(() => (_, _) => Fault.Of(PresentationReason.Derived, field.Member.Key)));

    // --- [OPENINGS]

    private abstract record Opening : IShapeReader<Seq<Row<TState>>> {
        public abstract Seq<Row<TState>> Read<T>() where T : notnull;

        internal sealed record Member(Key Key, StateShape Shape, Seq<Type> Path) : Opening {
            public override Seq<Row<TState>> Read<T>() => Rowed(new Field<TState, T>(Property.Of<TState, T>(Key)), Shape, Path);
        }

        internal sealed record Led(Key Outer, Key Lead, Seq<StateMember> Rest, Seq<Type> Path) : Opening {
            public override Seq<Row<TState>> Read<T>()
                => [new Field<TState, T>(Property.Of<TState, T>(Outer, Lead)) {
                    Folded = Some(new Group<TState>(Rest.Bind(member => member.Shape.Read(new Member(member.Key.Under(Outer), member.Shape, Path)))))
                        .Filter(static group => !group.Rows.IsEmpty),
                }];
        }

        internal sealed record Listed(Property<TState> Source) : Opening {
            public override Seq<Row<TState>> Read<T>()
                => Source switch {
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
                            TState made => made,
                            _ => Fault.Of(PresentationReason.Derived, typeof(TState)),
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
                        (TState made, _) => made,
                        (_, TState made) => made,
                        _ => Fault.Of(PresentationReason.Derived, typeof(TState)),
                    }).Rows;
        }

        internal sealed record Keyed(Indexed Indexed, StateShape Value, Seq<(string Name, string Identifier, object Item)> Items) : Opening {
            public override Seq<Row<TState>> Read<T>() => Value.Read(new Entries<T>(Indexed, Items.Choose(static item => item.Item is T key ? Some((item.Name, Key: key)) : None)));
        }

        internal sealed record Entries<TKey>(Indexed Indexed, Seq<(string Name, TKey Key)> Keys) : Opening where TKey : notnull {
            public override Seq<Row<TState>> Read<T>()
                => Indexed is DictionaryForm<TState, TKey, T> typed
                    ? Keys.Map(Row<TState> (entry) => new Field<TState, T>(new Property<TState, T>(new Key.Named(entry.Name), entry.Name, state => typed.Find(state, entry.Key)) {
                        Write = typed.Put.Map<Func<TState, T, Fin<TState>>>(put => (state, value) => put(state, entry.Key, value)),
                    }))
                    : [];
        }
    }
}

[SmartEnum]
public sealed partial class Emphasis {
    public static readonly Emphasis Standard = new();
    public static readonly Emphasis Primary = new();
    public static readonly Emphasis Destructive = new();
}

public closed record Arrangement {
    public sealed record Form : Arrangement;

    public sealed record Line : Arrangement;

    public sealed record Icons : Arrangement;

    public sealed record List : Arrangement {
        public Sizing Height { get; init; } = Sizing.Content;
        public Sizing RowHeight { get; init; } = Sizing.Content;
        public bool Compact { get; init; }
        public bool ScrollChosenIntoView { get; init; }
        public bool ExpandSelection { get; init; }
        public Option<BoxSizing> Thumbnail { get; init; }
        public bool Separators { get; init; }
    }

    public sealed record Outline : Arrangement;

    public sealed record Table : Arrangement;

    public sealed record Frames : Arrangement {
        public Sizing Height { get; init; } = Sizing.Content;
        public Sizing Rest { get; init; } = Sizing.Content;
        public bool PreserveWidths { get; init; }
        public Option<Metric> Chosen { get; init; }
        public Option<Metric> Hovered { get; init; }
        public Seq<Metric> Neighbours { get; init; }
        public Option<Metric> Magnified { get; init; }
        public Option<Metric> Spacing { get; init; }
        public Option<Metric> DenseGap { get; init; }
        public Option<Metric> CaptionMin { get; init; }
        public UnitPoint CaptionAlignment { get; init; } = UnitPoint.Bottom;
        public Option<(Metric BelowWidth, Metric BelowHeight, Frames Compact)> Compact { get; init; }
        public FootprintPolicy Footprint { get; init; } = new FootprintPolicy.Exact();

        public SKSize Envelope(SolvedTheme theme, SKSize available, int count, float overshoot = 1f) {
            Frames effective = Compact.Filter(rule =>
                    (available.Width > 0f && available.Width < theme.Points(rule.BelowWidth))
                    || (available.Height > 0f && available.Height < theme.Points(rule.BelowHeight)))
                .Map(static rule => rule.Compact)
                .IfNone(this);

            int items = int.Max(1, count);
            float gap = effective.Spacing.Map(theme.Points).IfNone(() => theme.Points(Gap.Row));
            float totalGaps = gap * int.Max(0, items - 1);
            float usableWidth = float.Max(0f, available.Width - totalGaps);
            float height = effective.Height.Based(available.Height, available.Height, theme);
            float equalWidth = usableWidth > 0f ? usableWidth / items : 0f;
            float restWidth = effective.Rest.Based(equalWidth, usableWidth, theme);
            float chosenWidth = effective.Chosen.Map(theme.Points).IfNone(restWidth);
            float hoveredWidth = effective.Hovered.Map(theme.Points).IfNone(chosenWidth);
            float magnifiedWidth = effective.Magnified.Map(theme.Points).IfNone(hoveredWidth);
            float neighbourMax = effective.Neighbours.Map(theme.Points).Max(0f);

            float maxEndpoint = float.Max(float.Max(restWidth, chosenWidth), float.Max(float.Max(hoveredWidth, magnifiedWidth), neighbourMax));
            float factor = float.IsFinite(overshoot) && overshoot > 1f ? overshoot : 1f;
            float settledWidth = maxEndpoint * factor;
            if (effective.PreserveWidths && usableWidth > 0f)
                settledWidth = float.Min(settledWidth, usableWidth);
            else if (available.Width > 0f)
                settledWidth = float.Min(settledWidth, available.Width);

            return new SKSize(float.Max(0f, settledWidth), float.Max(0f, height));
        }
    }

    public sealed record Sheets(SKMatrix Tilt, Metric Width, Factor Aspect, Limits Pitch) : Arrangement {
        public Fraction WidthShare { get; init; } = Fraction.MaxValue;
        public Option<Metric> Rise { get; init; }
        public Option<Side> Callout { get; init; }
    }

    public sealed record Sentence : Arrangement {
        public Option<string> Separator { get; init; }
        public Option<string> End { get; init; }
        public Option<TypeRole> Role { get; init; }
    }

    public sealed record Gallery : Arrangement {
        public bool FillOdd { get; init; } = true;
        public Sizing Tile { get; init; } = Sizing.Content;
        public Option<Func<int, Metric>> RowHeight { get; init; }
        public Option<Metric> Spacing { get; init; }
        public Option<(Metric Height, Factor Aspect, Metric Caption)> Fit { get; init; }
        public FootprintPolicy Footprint { get; init; } = new FootprintPolicy.Exact();

        public SKSize Envelope(SolvedTheme theme, SKSize available, int count, bool hero = false) {
            float gap = Spacing.Map(theme.Points).IfNone(() => theme.Points(Gap.Cell));
            float width = float.Max(0f, available.Width);
            float tileTarget = Fit.Map(rule => theme.Points(rule.Height) * (float)rule.Aspect)
                .IfNone(() => Tile.Based(width, width, theme));
            int columns = hero || tileTarget <= 0f || width <= 0f
                ? 1
                : int.Clamp((int)MathF.Floor((width + gap) / (tileTarget + gap)), 1, int.Max(1, count));
            float cellWidth = hero
                ? width
                : float.Max(0f, (width - gap * int.Max(0, columns - 1)) / columns);
            float cellHeight = RowHeight.Map(fn => theme.Points(fn(columns)))
                .IfNone(() => Fit.Map(rule => hero && (float)rule.Aspect > 0f
                        ? cellWidth / (float)rule.Aspect
                        : theme.Points(rule.Height))
                    .IfNone(() => float.Max(0f, available.Height)));
            return new SKSize(cellWidth, cellHeight);
        }
    }

    public sealed record Tabs : Arrangement;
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

public sealed record Item<T>(string Name) where T : notnull {
    internal Option<T> Formatted { get; init; }
    public Option<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>> Presentation { get; init; }
    public Seq<string> Terms { get; init; }
    public bool Pinned { get; init; }
    public bool Omitted { get; init; }
    public Option<string> Section { get; init; }
    public Option<Icon> Icon { get; init; }
    public Option<ItemPicture> Picture { get; init; }
    public Option<string> Note { get; init; }
    public Option<string> Reading { get; init; }
    public Option<Progress> Progress { get; init; }
    public Option<Field<T, bool>> On { get; init; }
    public Option<Field<T>> Value { get; init; }
    public Seq<Group<T>> Body { get; init; }
    public Seq<Command<T>> Actions { get; init; }

    public Item<T> In(CultureInfo culture) => Formatted.Map(value => this with { Name = string.Create(culture, $"{value}"), Formatted = None }).IfNone(this);
}

public closed record ItemPicture {
    public sealed record Still(ImageSource Source) : ItemPicture;

    public sealed record Drawn(View View) : ItemPicture {
        public Option<SKSize> Footprint { get; init; }
        public FootprintPolicy FootprintPolicy { get; init; } = new FootprintPolicy.Exact();
    }

    public sealed record Live(object Identity, Func<SKSizeI, IO<ImageSource>> Render) : ItemPicture {
        public static Live Of(object identity, Func<SKSizeI, IO<SKImage>> render) => new(identity, size => render(size).Map(static image => (ImageSource)new ImageSource.Still(image)));
    }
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Row {
    public static Field<TState, T> Of<TState, T>(Expression<Func<TState, T>> member) where TState : notnull where T : notnull => new(Property.Of(member));

    public static Field<TState, T> Of<TState, TInner, T>(Expression<Func<TState, Option<TInner>>> outer, Expression<Func<TInner, T>> member)
        where TState : notnull where TInner : notnull where T : notnull => new(Property.Of(outer, member));

    public static Items<TState, T> Each<TState, T>(Expression<Func<TState, Seq<T>>> member) where TState : notnull where T : notnull => new(Property.Of(member));

    public static Update<TState> Change<TState>(string name, Func<TState, Fin<TState>> change) where TState : notnull => new(change) { Name = name };

    public static Operation<TState> Run<TState>(string name, Func<TState, Fin<IO<Unit>>> run) where TState : notnull => new(run) { Name = name };

    public static Offer<TState, T> Choose<TState, T>(string name, Func<TState, Seq<T>> offered, Func<TState, T, Fin<TState>> change) where TState : notnull where T : notnull
        => new(offered, change) { Name = name };

    public static Display<TState> At<TState, T>(string name, Func<TState, Spot, Option<T>> reading, Option<Scale> scale = default) where TState : notnull where T : notnull
        => new((state, spot) => spot.Map(View (at) => new Reading<T>(scale.Fold(
            new Bound<T>(new Key.Named(name), name, reading(state, at), _ => IO.fail<Unit>(Fault.Of(PresentationReason.Derived, name))),
            static (bound, held) => bound with { Domain = new Domain<T>.Measured(held) })))) { Name = name };

    public static Display<TState> Show<TState>(string name, Func<TState, View> view) where TState : notnull => new((state, _) => Some(view(state))) { Name = name };
}

public static class Group {
    public static Seq<Group<TState>> Derived<TState>() where TState : notnull => Group<TState>.s_shaped.Value;
}

public static class Item {
    public static Item<T> Named<TState, T>(TState _, T value) where T : notnull
        => StateShape.Of<T>().Named(value).Match(Some: static name => new Item<T>(name), None: () =>
            new Item<T>(string.Create(CultureInfo.InvariantCulture, $"{value}")) { Formatted = value });
}
