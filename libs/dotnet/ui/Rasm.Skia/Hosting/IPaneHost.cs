using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IPaneHost : IDisposable {
    public IO<Stage> Stage { get; }
    public IO<HostAppearance> Appearance { get; }

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer);
    public IO<Unit> Apply(Seq<PaneChange> changes);
    public IO<Unit> Run(bool frames);

    public IO<Unit> Dispatch(object owner, IO<Unit> actions) => actions;
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PaneApplyRestored(IPaneHost Host, Error Cause) : Expected(Cause.Message, Cause.Code, Cause);

public closed record HostSignal {
    public sealed record Received(Key Pane, InputEvent Event) : HostSignal;

    public sealed record Staged(Stage Stage) : HostSignal;

    public sealed record Appeared(HostAppearance Appearance) : HostSignal;

    public sealed record Pointed(Option<Spot> Spot) : HostSignal;

    public sealed record Ticked(NodaTime.Duration Target) : HostSignal;

    public sealed record Closed(Key Pane) : HostSignal;

    public sealed record Animating(Key Pane, HashSet<Key> Nodes) : HostSignal;
}

[SmartEnum]
public sealed partial class DisplayChoice {
    public static readonly DisplayChoice MoreContrast = new();
    public static readonly DisplayChoice LessTransparency = new();
    public static readonly DisplayChoice LessMotion = new();
    public static readonly DisplayChoice WithoutColor = new();
}

public sealed record HostAppearance(Palette Palette, TextFace Face, float TextSize, float ControlHeight, float CornerShare, NodaTime.Duration Repeat, QuantityFormat Format, Shaping Shaping) {
    public HashSet<DisplayChoice> Choices { get; init; }
    public float Headroom { get; init; } = 1f;
    public TextFace CodeFace { get; init; } = TextFace.Tabular;
    public ModifierConvention Modifiers { get; init; } = ModifierConvention.Current;
}
