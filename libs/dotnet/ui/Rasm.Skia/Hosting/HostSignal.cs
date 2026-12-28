using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record HostSignal {
    public sealed record Received(InputEvent Event) : HostSignal {
        public Option<Key> Pane { get; init; }
    }

    public sealed record Staged(Stage Stage) : HostSignal;

    public sealed record Appeared(HostAppearance Appearance) : HostSignal;

    public sealed record Pointed(Option<Spot> Spot) : HostSignal;

    public sealed record Ticked(NodaTime.Duration Target) : HostSignal;

    public sealed record Closed(Key Pane) : HostSignal;
}
