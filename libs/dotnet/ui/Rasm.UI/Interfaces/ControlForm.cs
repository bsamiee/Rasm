using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Wacton.Unicolour;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ControlForm {
    private static readonly Func<StateShape, bool> s_flag = static shape => shape is StateShape.Optional || (shape is StateShape.Value && shape.Type == typeof(bool));
    private static readonly Func<StateShape, bool> s_series = static shape => Measured(shape) || (shape is StateShape.Sequence { Element: var element } && Measured(element));
    private static readonly Func<StateShape, bool> s_point = static shape => Numbers(shape, 2, 3) || shape.Type == typeof(UnitPoint);
    private static readonly Func<StateShape, bool> s_offered = static shape => shape is StateShape.Choice or StateShape.Cases or StateShape.Value or StateShape.Record
        || shape is StateShape.Sequence { Element: StateShape.Choice };
    private static readonly Func<StateShape, bool> s_color = static shape => shape.Type == typeof(Unicolour);
    private static readonly Func<StateShape, bool> s_text = static shape => shape.Type == typeof(string);

    public static readonly ControlForm Switch = new(s_flag);
    public static readonly ControlForm Check = new(s_flag);
    public static readonly ControlForm Button = new(s_flag);
    public static readonly ControlForm Bar = new(static shape => s_series(shape) || Numbers(shape, 2, int.MaxValue));
    public static readonly ControlForm Scrub = new(Measured);
    public static readonly ControlForm Stepper = new(Measured);
    public static readonly ControlForm Dial = new(Measured);
    public static readonly ControlForm Meter = new(Measured);
    public static readonly ControlForm Gauge = new(Measured);
    public static readonly ControlForm Pad = new(static shape => s_point(shape) || shape.Type == typeof(UnitLine) || shape.Type == typeof(UnitRect) || shape.Type == typeof(ToneCurve));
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
    public static readonly ControlForm Tokens = new(static shape => shape is StateShape.Sequence { Element: var element } && (element is StateShape.Choice || element.Type == typeof(string)));
    public static readonly ControlForm Path = new(static shape => (shape is StateShape.Value { Quantity.IsNone: true } && shape.Type != typeof(bool)) || shape.Type.IsAssignableTo(typeof(FileSystemInfo)));
    public static readonly ControlForm Stat = new(Measured);
    public static readonly ControlForm Spark = new(s_series);
    public static readonly ControlForm Summary = new(static shape => shape is StateShape.Record);

    public Func<StateShape, bool> Takes { get; }

    private static bool Measured(StateShape shape) => shape is StateShape.Value { Quantity.IsSome: true };

    private static bool Numbers(StateShape shape, int least, int most)
        => shape is StateShape.Record { Members: var members } && members.Count >= least && members.Count <= most && members.ForAll(static member => Measured(member.Shape));
}
