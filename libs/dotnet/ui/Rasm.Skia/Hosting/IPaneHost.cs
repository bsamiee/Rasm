using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record HostRequest {
    public sealed record Drag(Key Pane, DataTransfer Transfer, SKPoint At) : HostRequest {
        public Option<Painting> Preview { get; init; }
        public Option<Func<EditPhase, IO<bool>>> Outside { get; init; }
    }

    public sealed record Copy(DataTransfer Transfer) : HostRequest;

    public sealed record Paste : HostRequest {
        internal uint Number { get; init; }
        public Func<DataTransfer, IO<Unit>> Answer { get; init; } = static _ => unitIO;
    }

    public sealed record Browse(Key Pane, FileRules Rules, Option<string> Current, SKRect Beside) : HostRequest {
        internal Option<Key> Field { get; init; }
        public Func<string, IO<Unit>> Answer { get; init; } = static _ => unitIO;
    }

    public sealed record Announce(Key Element, string Text, LiveRegion Live) : HostRequest;

    public sealed record Haptic(bool AtLimit) : HostRequest;
}

public readonly union HostSignal(InputEvent, Stage, HostAppearance, NodaTime.Duration, Option<Spot>);

public interface IPaneHost : IDisposable {
    public IO<Stage> Stage { get; }
    public IO<HostAppearance> Appearance { get; }

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer);

    public IO<Unit> Present(Presentation next);

    public IO<T> Invoke<T>(IO<T> work);

    public IO<Unit> Request(HostRequest request) => unitIO;

    public IO<Unit> Dispatch(object owner, IO<Unit> actions) => actions;
}
