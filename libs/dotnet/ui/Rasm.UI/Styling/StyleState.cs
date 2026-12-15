namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class StyleState {
    public static readonly StyleState Rest = new(tone: true, inherited: false),
        Hovered = new(tone: true, inherited: false),
        Pressed = new(tone: true, inherited: false),
        Dragged = new(tone: true, inherited: false),
        Disabled = new(tone: true, inherited: true);

    public static readonly StyleState Chosen = new(tone: false, inherited: false),
        Changed = new(tone: false, inherited: false),
        Mixed = new(tone: false, inherited: false),
        Busy = new(tone: false, inherited: false),
        Refused = new(tone: false, inherited: false),
        Focused = new(tone: false, inherited: false),
        Inactive = new(tone: false, inherited: false);

    public static readonly StyleState Highlighted = new(tone: false, inherited: false),
        Primary = new(tone: false, inherited: false),
        Destructive = new(tone: false, inherited: false),
        Pending = new(tone: false, inherited: false),
        Descending = new(tone: false, inherited: false),
        Good = new(tone: false, inherited: false),
        Warning = new(tone: false, inherited: false),
        Borderless = new(tone: false, inherited: true),
        Compact = new(tone: false, inherited: true);

    public static readonly StyleState Dark = new(tone: false, inherited: false),
        MoreContrast = new(tone: false, inherited: false),
        LessTransparency = new(tone: false, inherited: false),
        LessMotion = new(tone: false, inherited: false),
        WithoutColor = new(tone: false, inherited: false);

    public bool Tone { get; }
    internal bool Inherited { get; }
}

public readonly record struct Phase(StyleState Tone, HashSet<StyleState> Marks) {
    public static Phase Of(HashSet<StyleState> states)
        => new(toSeq(StyleState.Items).Filter(state => state.Tone && states.Contains(state)).Last.IfNone(StyleState.Rest), states.Filter(static state => !state.Tone));

    public bool Has(StyleState state) => Tone == state || Marks.Contains(state);
}
