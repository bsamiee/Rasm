using Rasm.UI.Editing;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Typography;

namespace Rasm.UI.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IPaneHost : IDisposable {
    IO<Stage> Stage { get; }
    IO<HostAppearance> Appearance { get; }
    Shaping Shaping { get; }

    IO<Unit> Listen(Func<HostSignal, IO<bool>> answer);
    IO<Unit> Apply(Seq<PaneChange> changes);
    IO<Unit> Run(bool frames);
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record HostSignal {
    public sealed record Received(Key Pane, InputEvent Event) : HostSignal;

    public sealed record Staged(Stage Stage) : HostSignal;

    public sealed record Appeared(HostAppearance Appearance) : HostSignal;

    public sealed record Pointed(Option<Spot> Spot) : HostSignal;

    public sealed record Ticked(NodaTime.Duration Target) : HostSignal;

    public sealed record Closed(Key Pane) : HostSignal;

    public sealed record Animating(Key Pane, HashSet<Key> Nodes) : HostSignal;
}
