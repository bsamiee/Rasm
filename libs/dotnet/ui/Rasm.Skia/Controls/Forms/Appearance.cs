using System.ComponentModel;
using System.Reflection;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Media;
using Wacton.Unicolour;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public sealed partial class ControlKind {
    private static readonly Func<StateShape, bool> s_flag = static shape => shape is StateShape.Maybe || (shape is StateShape.Value && Holds<bool>(shape));
    private static readonly Func<StateShape, bool> s_series = static shape => Measured(shape) || (shape is StateShape.Sequence { Element: var element } && Measured(element));
    private static readonly Func<StateShape, bool> s_point = static shape => Numbers(shape, 2, 3) || Holds<UnitPoint>(shape);
    private static readonly Func<StateShape, bool> s_offered = static shape => shape is StateShape.Choice or StateShape.Cases or StateShape.Value or StateShape.Record
        or StateShape.Maybe or StateShape.Sequence { Element: StateShape.Choice };
    private static readonly Func<StateShape, bool> s_color = Holds<Unicolour>;
    private static readonly Func<StateShape, bool> s_text = Holds<string>;

    public static readonly ControlKind ToggleSwitch = new(s_flag);
    public static readonly ControlKind Check = new(s_flag);
    public static readonly ControlKind Momentary = new(s_flag);
    public static readonly ControlKind Button = new(s_flag);
    public static readonly ControlKind Bar = new(static shape => CalendarField(shape) || s_series(shape) || Numbers(shape, 2, int.MaxValue)
        || s_color(shape) || Holds<ColorRamp>(shape) || Holds<ResponseCurve>(shape));
    public static readonly ControlKind Scrub = new(static shape => CalendarField(shape) || Measured(shape));
    public static readonly ControlKind Stepper = new(Measured);
    public static readonly ControlKind Dial = new(Measured);
    public static readonly ControlKind Meter = new(Measured);
    public static readonly ControlKind Gauge = new(Measured);
    public static readonly ControlKind Pad = new(static shape => s_point(shape) || Holds<UnitLine>(shape) || Holds<UnitRect>(shape) || Holds<ResponseCurve>(shape));
    public static readonly ControlKind Sphere = new(s_point);
    public static readonly ControlKind Menu = new(s_offered);
    public static readonly ControlKind Radio = new(s_offered);
    public static readonly ControlKind Radial = new(s_offered);
    public static readonly ControlKind Wheel = new(s_color);
    public static readonly ControlKind Swatches = new(s_color);
    public static readonly ControlKind Text = new(static shape => CalendarField(shape) || s_offered(shape));
    public static readonly ControlKind Paragraph = new(s_text);
    public static readonly ControlKind Search = new(s_text);
    public static readonly ControlKind Secret = new(s_text);
    public static readonly ControlKind Code = new(s_text);
    public static readonly ControlKind Tokens = new(static shape => shape is StateShape.Sequence { Element: var element } && (element is StateShape.Choice || s_text(element)));
    public static readonly ControlKind Path = new(static shape =>
        (shape is StateShape.Value { Notation.IsNone: true } && !Holds<bool>(shape)) || shape.Type.IsAssignableTo(typeof(FileSystemInfo)));
    public static readonly ControlKind Stat = new(Measured);
    public static readonly ControlKind Spark = new(s_series);
    public static readonly ControlKind Summary = new(static shape => shape is StateShape.Record);

    public Func<StateShape, bool> Takes { get; }

    private static bool Holds<T>(StateShape shape) => shape.Type == typeof(T);

    private static bool CalendarField(StateShape shape)
        => Holds<YearMonth>(shape) || Holds<LocalDate>(shape) || Holds<LocalDateTime>(shape) || Holds<LocalTime>(shape) || Holds<DateInterval>(shape);

    private static bool Measured(StateShape shape) => shape is StateShape.Value { Notation.IsSome: true };

    private static bool Numbers(StateShape shape, int least, int most)
        => shape is StateShape.Record { Members: var members } && members.Count >= least && members.Count <= most && members.ForAll(static member => Measured(member.Shape));
}

public abstract record IconAppearance : Appearance {
    public Option<Option<Icon>> Icon { get; init; }
}

public sealed record RowAppearance : IconAppearance {
    public Option<Shortcut> Keys { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Option<FieldControl> Control { get; init; }
    public Option<FieldSamples> Samples { get; init; }
    [Description("What a button of the row shows, in place of its icon and name")]
    public Option<RowFace> Face { get; init; }
    [Description("Changes to the row a form makes for this field, after those of the form's own style")]
    public Seq<Func<FieldRow, FieldRow>> Rows { get; init; }
    [Description("Changes to the list a row of items shows, each taking the list the one before it left")]
    public Seq<ListChange> Lists { get; init; }

    public static RowAppearance Of(Row row)
        => row.Appearance.Map(static held => held switch {
            RowAppearance own => own,
            IconAppearance { Icon: var icon } => new RowAppearance { Icon = icon },
            _ => new RowAppearance(),
        }).IfNone(static () => new RowAppearance());

    public override RowAppearance Under<TOuter, TState>(StateScope<TOuter, TState> scope)
        => this with { Samples = Samples.Map(held => held.Under(scope)), Face = Face.Map(held => held.Under(scope)), Lists = Lists.Map(held => held.Under(scope)).Strict() };
}

public sealed record ItemAppearance : IconAppearance {
    public Option<ItemPicture> Picture { get; init; }
    public Option<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>> Presentation { get; init; }

    public static ItemAppearance Of<T>(Item<T> item) where T : notnull
        => item.Appearance.Map(static held => held switch {
            ItemAppearance own => own,
            IconAppearance { Icon: var icon } => new ItemAppearance { Icon = icon },
            _ => new ItemAppearance(),
        }).IfNone(static () => new ItemAppearance());
}

public abstract record FieldControl {
    private protected FieldControl() { }
}

public sealed record StandardControl(ControlKind Kind) : FieldControl;

public sealed record DrawnControl<T>(Func<Bound<T>, View> Draw) : FieldControl where T : notnull;

public abstract record FieldSamples {
    public int Count { get; }

    private protected FieldSamples(int count) => Count = count;

    internal abstract FieldSamples Under<TOuter, TInner>(StateScope<TOuter, TInner> scope) where TOuter : notnull where TInner : notnull;
}

public abstract record RowFace {
    private protected RowFace() { }

    internal abstract RowFace Under<TOuter, TInner>(StateScope<TOuter, TInner> scope) where TOuter : notnull where TInner : notnull;
}

public sealed record RowFace<TState>(Func<TState, View> Draw) : RowFace where TState : notnull {
    internal override RowFace Under<TOuter, TInner>(StateScope<TOuter, TInner> scope)
        => scope is StateScope<TOuter, TState> held ? new RowFace<TOuter>(outer => held.Read(outer).Map(Draw).IfNone(View.Empty)) : this;
}

public sealed record FieldSamples<TState>(int Count, Func<TState, Option<ItemPicture>> Picture) : FieldSamples(Count) where TState : notnull {
    internal override FieldSamples Under<TOuter, TInner>(StateScope<TOuter, TInner> scope)
        => scope is StateScope<TOuter, TState> held ? new FieldSamples<TOuter>(Count, outer => held.Read(outer).Bind(Picture)) : this;
}

public abstract record ListChange {
    private protected ListChange() { }

    internal abstract ListChange Under<TOuter, TInner>(StateScope<TOuter, TInner> scope) where TOuter : notnull where TInner : notnull;
}

public sealed record ListChange<TState, T>(Func<TState, CollectionView<T>, CollectionView<T>> Change) : ListChange where TState : notnull where T : notnull {
    internal override ListChange Under<TOuter, TInner>(StateScope<TOuter, TInner> scope)
        => scope is StateScope<TOuter, TState> held ? new ListChange<TOuter, T>((outer, list) => held.Read(outer).Fold(list, (made, state) => Change(state, made))) : this;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Appearances {
    private static readonly ConditionalWeakTable<Assembly, ICache<string, Option<Icon>>> s_icons = [];

    internal static Option<Icon> Embedded(Assembly assembly, string name)
        => s_icons.GetValue(assembly, static _ => new ConcurrentLruBuilder<string, Option<Icon>>()
            .WithKeyComparer(StringComparer.Ordinal).WithAtomicGetOrAdd().Build())
            .GetOrAdd(name, static (icon, source) => Icon.Embedded(source, icon).ToOption(), assembly);

    // --- [ROWS]

    extension(Row row) {
        public Option<Icon> Icon
            => row.Appearance.Bind(static held => held is IconAppearance { Icon: var icon } ? icon : None)
                .IfNone(() => row.Resource.Bind(static held => Embedded(held.Assembly, held.Name)));

        public Option<Shortcut> Keys => RowAppearance.Of(row).Keys;
        public Option<Arrangement> Arrangement => RowAppearance.Of(row).Arrangement;
        public Option<ControlKind> Kind => RowAppearance.Of(row).Control.Bind(static control => control is StandardControl { Kind: var kind } ? Some(kind) : None);
        internal Option<FieldSamples> Samples => RowAppearance.Of(row).Samples;
    }

    extension<TRow>(TRow styled) where TRow : Row {
        public TRow Styled(Option<Icon> icon = default, Option<Shortcut> keys = default, Option<Arrangement> arrangement = default, Option<ControlKind> control = default,
            Func<FieldRow, FieldRow>? row = null) {
            RowAppearance held = RowAppearance.Of(styled);
            return styled with {
                Appearance = held with {
                    Icon = icon.IsSome ? Some(icon) : held.Icon,
                    Keys = keys || held.Keys,
                    Arrangement = arrangement || held.Arrangement,
                    Control = control.Map<FieldControl>(static kind => new StandardControl(kind)) || held.Control,
                    Rows = held.Rows + Optional(row).ToSeq(),
                },
            };
        }
    }

    extension<TState, T>(Field<TState, T> row) where TState : notnull where T : notnull {
        internal Option<Func<Bound<T>, View>> Drawing
            => RowAppearance.Of(row).Control.Bind(static control => control is DrawnControl<T> { Draw: var draw } ? Some(draw) : None);

        public Field<TState, T> Drawn(Func<Bound<T>, View> draw)
            => row with { Appearance = RowAppearance.Of(row) with { Control = Some<FieldControl>(new DrawnControl<T>(draw)) } };
    }

    extension<TRow, TState>(TRow row) where TRow : Field<TState> where TState : notnull {
        public TRow Sampled(Option<(int Count, Func<TState, Option<ItemPicture>> Picture)> samples)
            => row with {
                Appearance = RowAppearance.Of(row) with { Samples = samples.Map<FieldSamples>(static held => new FieldSamples<TState>(held.Count, held.Picture)) },
            };
    }

    extension<TRow, TState>(TRow row) where TRow : Row<TState> where TState : notnull {
        public TRow Faced(Func<TState, View> face)
            => row with { Appearance = RowAppearance.Of(row) with { Face = Some<RowFace>(new RowFace<TState>(face)) } };
    }

    extension<TState, T>(Items<TState, T> row) where TState : notnull where T : notnull {
        [Description("Changes the list the row shows, as the space its tiles cover, what it hands to a drag and what it takes from one")]
        public Items<TState, T> Styled(Func<TState, CollectionView<T>, CollectionView<T>> list) {
            RowAppearance held = RowAppearance.Of(row);
            return row with { Appearance = held with { Lists = held.Lists.Add(new ListChange<TState, T>(list)) } };
        }
    }

    // --- [ITEMS]

    extension<T>(Item<T> item) where T : notnull {
        public Option<Icon> Icon => ItemAppearance.Of(item).Icon.Flatten();
        public Option<ItemPicture> Picture => ItemAppearance.Of(item).Picture;
        public Option<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>> Presentation => ItemAppearance.Of(item).Presentation;

        public Item<T> Styled(Option<Icon> icon = default, Option<ItemPicture> picture = default,
            Option<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>> presentation = default) {
            ItemAppearance held = ItemAppearance.Of(item);
            return item with {
                Appearance = held with {
                    Icon = icon.IsSome ? Some(icon) : held.Icon,
                    Picture = picture || held.Picture,
                    Presentation = presentation || held.Presentation,
                },
            };
        }
    }

    // --- [DISPLAYS]

    extension(Row) {
        public static Display<TState, View> Show<TState>(string name, Func<TState, View> view) where TState : notnull
            => new((state, _) => Some(view(state))) { Name = name };

        public static Display<TState, View> At<TState, T>(string name, Func<TState, Spot, Option<T>> reading, Option<Scale> scale = default) where TState : notnull where T : notnull
            => new((state, spot) => spot.Map(View (at) => new Readout<T>(scale.Fold(
                Bound.Reading(new Key.Named(name), name, reading(state, at)),
                static (bound, held) => bound with { Domain = new Domain<T>.Measured(held) })))) { Name = name };
    }

    extension<TState>(Display<TState> display) where TState : notnull {
        internal Option<View> View(TState state, Option<Spot> spot) => display is Display<TState, View> drawn ? drawn.Content(state, spot) : None;
    }
}
