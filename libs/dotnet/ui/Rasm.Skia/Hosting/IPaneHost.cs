using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record HostAppearance(ColorScheme ColorScheme, TextStyle TextStyle, float TextSize, float ControlHeight, float CornerShare, NodaTime.Duration Repeat, QuantityFormat Format, FontCollection Fonts) {
    public HashSet<DisplayChoice> Choices { get; init; }
    public float Headroom { get; init; } = 1f;
    public TextStyle CodeStyle { get; init; } = TextStyle.Tabular;
    public ModifierConvention Modifiers { get; init; } = ModifierConvention.Current;
    public Waits Waits { get; init; } = new();

    public Fin<SolvedTheme> Solved() => Theme.Of(this).Solved(this);

    [Description("Theme of the host with the changes of the caller")]
    public Fin<SolvedTheme> Solved(Func<Theme, Theme> styled) => styled(Theme.Of(this)).Solved(this);
}

public sealed record Waits {
    public NodaTime.Duration Rest { get; init; } = NodaTime.Duration.FromMilliseconds(700);
    public NodaTime.Duration Chord { get; init; } = NodaTime.Duration.FromSeconds(2);
    public NodaTime.Duration Held { get; init; } = NodaTime.Duration.FromMilliseconds(500);
    public (NodaTime.Duration Least, NodaTime.Duration Each) Reading { get; init; } = (NodaTime.Duration.FromSeconds(3), NodaTime.Duration.FromMilliseconds(60));
}

[SmartEnum]
public sealed partial class DetentKind {
    public static readonly DetentKind Alignment = new();
    public static readonly DetentKind Limit = new();
}

public closed record HostRequest {
    public sealed record Drag(Key Pane, DataTransfer Transfer, SKPoint At) : HostRequest {
        public Option<Painting> Preview { get; init; }
        public Option<Func<EditPhase, IO<bool>>> Outside { get; init; }
    }

    public sealed record Copy(DataTransfer Transfer) : HostRequest;

    public sealed record Paste(Key Pane, uint Request) : HostRequest;

    public sealed record Browse(Key Pane, Key Field, FileRules Rules, Option<string> Current, SKRect Beside) : HostRequest;

    public sealed record Announce(Key Element, string Text, LiveRegion Live) : HostRequest;

    public sealed record Haptic(DetentKind Kind) : HostRequest;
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

public interface IPaneHost : IDisposable {
    public IO<Stage> Stage { get; }
    public IO<HostAppearance> Appearance { get; }

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer);
    public IO<Unit> Present(Presentation next);
    public IO<Unit> Request(HostRequest request);

    public IO<T> Invoke<T>(IO<T> work);

    public IO<Unit> Dispatch(object owner, IO<Unit> actions) => actions;
}

public interface IOverlayHost : IPaneHost {
    public IO<Unit> Cover(Seq<CoveredView> views);
    public IO<Unit> Beneath(Key view, Underlay underlay);
}
