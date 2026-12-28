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

[Description("What this package shows of a row or an item, which hands it on when a choice makes rows of its items")]
internal sealed record DrawnAppearance : RowAppearance {
    public Option<Option<Icon>> Icon { get; init; }
    public Option<ItemPicture> Picture { get; init; }
    public Option<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>> Presentation { get; init; }
    public Option<Shortcut> Keys { get; init; }
    public Option<Arrangement> Arrangement { get; init; }
    public Option<FieldControl> Control { get; init; }
    public Option<(int Count, StateProjection<ItemPicture> Picture)> Samples { get; init; }
    [Description("What a button of the row shows, in place of its icon and name")]
    public Option<StateProjection<View>> Face { get; init; }
    [Description("Changes to the row a form makes for this field, after those of the form's own style")]
    public Seq<Func<FieldRow, FieldRow>> Rows { get; init; }
    [Description("Changes to the list a row of items shows, each taking the list the one before it left")]
    public Seq<StateProjection<Delegate>> Lists { get; init; }

    internal static DrawnAppearance Of(Option<RowAppearance> stated)
        => stated.Bind(static held => held is DrawnAppearance own ? Some(own) : None).IfNone(static () => new DrawnAppearance());

    public override DrawnAppearance Under<TOuter, TState>(StateScope<TOuter, TState> scope)
        => this with {
            Samples = Samples.Map(held => (held.Count, held.Picture.Under(scope))),
            Face = Face.Map(held => held.Under(scope)),
            Lists = Lists.Map(held => held.Under(scope)).Strict(),
        };
}

internal abstract record FieldControl {
    private protected FieldControl() { }
}

internal sealed record StandardControl(ControlKind Kind) : FieldControl;

internal sealed record DrawnControl<T>(Func<Bound<T>, View> Draw) : FieldControl where T : notnull;

[Description("What a row draws from its state, followed into the state its row is placed in")]
internal abstract record StateProjection<TResult> where TResult : notnull {
    private protected StateProjection() { }

    internal abstract StateProjection<TResult> Under<TOuter, TInner>(StateScope<TOuter, TInner> scope) where TOuter : notnull where TInner : notnull;
}

internal sealed record StateProjection<TState, TResult>(Func<TState, Option<TResult>> Read) : StateProjection<TResult> where TState : notnull where TResult : notnull {
    internal override StateProjection<TResult> Under<TOuter, TInner>(StateScope<TOuter, TInner> scope)
        => scope is StateScope<TOuter, TState> held ? new StateProjection<TOuter, TResult>(outer => held.Read(outer).Bind(Read)) : this;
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
            => DrawnAppearance.Of(row.Appearance).Icon.IfNone(() => row.Resource.Bind(static held => Embedded(held.Assembly, held.Name)));

        public Option<Shortcut> Keys => DrawnAppearance.Of(row.Appearance).Keys;
        public Option<Arrangement> Arrangement => DrawnAppearance.Of(row.Appearance).Arrangement;
        public Option<ControlKind> Kind => DrawnAppearance.Of(row.Appearance).Control.Bind(static control => control is StandardControl { Kind: var kind } ? Some(kind) : None);
        internal Option<ItemPicture> Picture => DrawnAppearance.Of(row.Appearance).Picture;
        internal Option<(int Count, StateProjection<ItemPicture> Picture)> Samples => DrawnAppearance.Of(row.Appearance).Samples;
    }

    extension<TRow>(TRow styled) where TRow : Row {
        public TRow Styled(Option<Icon> icon = default, Option<Shortcut> keys = default, Option<Arrangement> arrangement = default, Option<ControlKind> control = default,
            Func<FieldRow, FieldRow>? row = null) {
            DrawnAppearance held = DrawnAppearance.Of(styled.Appearance);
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
            => DrawnAppearance.Of(row.Appearance).Control.Bind(static control => control is DrawnControl<T> { Draw: var draw } ? Some(draw) : None);

        public Field<TState, T> Drawn(Func<Bound<T>, View> draw)
            => row with { Appearance = DrawnAppearance.Of(row.Appearance) with { Control = Some<FieldControl>(new DrawnControl<T>(draw)) } };
    }

    extension<TRow, TState>(TRow row) where TRow : Field<TState> where TState : notnull {
        public TRow Sampled(Option<(int Count, Func<TState, Option<ItemPicture>> Picture)> samples)
            => row with {
                Appearance = DrawnAppearance.Of(row.Appearance) with {
                    Samples = samples.Map<(int Count, StateProjection<ItemPicture> Picture)>(static held => (held.Count, new StateProjection<TState, ItemPicture>(held.Picture))),
                },
            };
    }

    extension<TRow, TState>(TRow row) where TRow : Row<TState> where TState : notnull {
        public TRow Faced(Func<TState, View> face)
            => row with { Appearance = DrawnAppearance.Of(row.Appearance) with { Face = Some<StateProjection<View>>(new StateProjection<TState, View>(state => Some(face(state)))) } };
    }

    extension<TState, T>(Items<TState, T> row) where TState : notnull where T : notnull {
        [Description("Changes the list the row shows, as the space its tiles cover, what it hands to a drag and what it takes from one")]
        public Items<TState, T> Styled(Func<TState, CollectionView<T>, CollectionView<T>> list) {
            DrawnAppearance held = DrawnAppearance.Of(row.Appearance);
            return row with {
                Appearance = held with {
                    Lists = held.Lists.Add(new StateProjection<TState, Delegate>(state => Some<Delegate>((CollectionView<T> made) => list(state, made)))),
                },
            };
        }
    }

    // --- [ITEMS]

    extension<T>(Item<T> item) where T : notnull {
        public Option<Icon> Icon => DrawnAppearance.Of(item.Appearance).Icon.Flatten();
        public Option<ItemPicture> Picture => DrawnAppearance.Of(item.Appearance).Picture;
        public Option<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>> Presentation => DrawnAppearance.Of(item.Appearance).Presentation;

        public Item<T> Styled(Option<Icon> icon = default, Option<ItemPicture> picture = default,
            Option<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>> presentation = default) {
            DrawnAppearance held = DrawnAppearance.Of(item.Appearance);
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
