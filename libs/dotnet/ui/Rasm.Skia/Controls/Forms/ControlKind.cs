using NodaTime;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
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
    public static readonly ControlKind Text = new(static shape => CalendarField(shape) || Measured(shape) || s_text(shape));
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
