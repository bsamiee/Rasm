using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Typography;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IPaneHost : IDisposable {
    public IO<Stage> Stage { get; }
    public IO<HostAppearance> Appearance { get; }

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer);
    public IO<Unit> Present(Presentation next);
    public IO<Unit> Request(HostRequest request);

    public IO<T> Invoke<T>(IO<T> work);

    public IO<Unit> Dispatch(object owner, IO<Unit> actions) => actions;
}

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

public sealed record HostAppearance(ColorScheme ColorScheme, TextFace Face, float TextSize, float ControlHeight, float CornerShare, NodaTime.Duration Repeat, QuantityFormat Format, FontCollection Fonts) {
    public HashSet<DisplayChoice> Choices { get; init; }
    public float Headroom { get; init; } = 1f;
    public TextFace CodeFace { get; init; } = TextFace.Tabular;
    public ModifierConvention Modifiers { get; init; } = ModifierConvention.Current;
    public Waits Waits { get; init; } = new();
}

public sealed record Waits {
    public NodaTime.Duration Rest { get; init; } = NodaTime.Duration.FromMilliseconds(700);
    public NodaTime.Duration Chord { get; init; } = NodaTime.Duration.FromSeconds(2);
    public NodaTime.Duration Held { get; init; } = NodaTime.Duration.FromMilliseconds(500);
    public (NodaTime.Duration Least, NodaTime.Duration Each) Reading { get; init; } = (NodaTime.Duration.FromSeconds(3), NodaTime.Duration.FromMilliseconds(60));
}
