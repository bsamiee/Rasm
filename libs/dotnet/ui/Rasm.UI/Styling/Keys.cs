namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class StyleState {
    public static readonly StyleState Compact = new(inherited: true);
    public static readonly StyleState Glass = new(inherited: true);
    public static readonly StyleState Neutral = new(inherited: true);
    public static readonly StyleState Drawn = new(inherited: true);
    public static readonly StyleState Borderless = new(inherited: true);
    public static readonly StyleState IncreaseContrast = new(inherited: false);
    public static readonly StyleState DifferentiateWithoutColor = new(inherited: false);
    public static readonly StyleState ReduceTransparency = new(inherited: false);
    public static readonly StyleState ReduceMotion = new(inherited: false);
    public static readonly StyleState Dark = new(inherited: false);
    public static readonly StyleState Default = new(inherited: false);
    public static readonly StyleState Destructive = new(inherited: false);
    public static readonly StyleState Selected = new(inherited: false);
    public static readonly StyleState Highlighted = new(inherited: false);
    public static readonly StyleState Descending = new(inherited: false);
    public static readonly StyleState Modified = new(inherited: false);
    public static readonly StyleState Pending = new(inherited: false);
    public static readonly StyleState Mixed = new(inherited: false);
    public static readonly StyleState Busy = new(inherited: false);
    public static readonly StyleState Success = new(inherited: false);
    public static readonly StyleState Warning = new(inherited: false);
    public static readonly StyleState Faulted = new(inherited: false);
    public static readonly StyleState Disabled = new(inherited: true);

    internal bool Inherited { get; }
}

[SmartEnum]
public sealed partial class Interaction {
    public static readonly Interaction Hover = new(emphasis: new Fraction(0.16f));
    public static readonly Interaction Pressed = new(emphasis: new Fraction(0.24f));
    public static readonly Interaction Focused = new(emphasis: None);

    internal Option<Fraction> Emphasis { get; }
}

[SmartEnum]
public sealed partial class Channel {
    public static readonly Channel Fill = new(inherited: false);
    public static readonly Channel Stroke = new(inherited: false);
    public static readonly Channel Text = new(inherited: true);

    internal bool Inherited { get; }
}

[SmartEnum]
public sealed partial class Metric {
    public static readonly Metric Extent = new(0f, inherited: false, Dense);
    public static readonly Metric Measure = new(float.PositiveInfinity, inherited: false, Dense);
    public static readonly Metric Reach = new(0f, inherited: false, Dense);
    public static readonly Metric Inset = new(0f, inherited: false, Dense);
    public static readonly Metric Gap = new(0f, inherited: false, Dense);
    public static readonly Metric Radius = new(0f, inherited: false, Rounded);
    public static readonly Metric Smoothing = new(0f, inherited: false, Unscaled);
    public static readonly Metric Stroke = new(1f, inherited: false, Unscaled);
    public static readonly Metric Icon = new(16f, inherited: true, Dense);
    public static readonly Metric Turn = new(0f, inherited: false, Unscaled);
    public static readonly Metric FontSize = new(1f, inherited: false, Unscaled);
    public static readonly Metric Spacing = new(32f, inherited: false, Dense);
    public static readonly Metric Slop = new(3f, inherited: false, Dense);
    public static readonly Metric Fine = new(0.1f, inherited: false, Unscaled);
    public static readonly Metric Notch = new(1.2f, inherited: false, Unscaled);
    public static readonly Metric EdgeFade = new(0f, inherited: false, Dense);

    public float Default { get; }
    internal bool Inherited { get; }

    [UseDelegateFromConstructor]
    internal partial float Scale(Theme theme, float compact);

    private static float Dense(Theme theme, float compact) => theme.Density * compact;

    private static float Rounded(Theme theme, float compact) => theme.Rounding * compact;

    private static float Unscaled(Theme _, float __) => 1f;
}
