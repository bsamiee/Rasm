using System.ComponentModel;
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

[Description("Work a host does once. A host leaves out what its system lacks")]
public closed record HostRequest {
    public sealed record Drag(Key Pane, DataTransfer Transfer, SKPoint At) : HostRequest {
        public Option<Painting> Preview { get; init; }
        public Option<Func<EditPhase, IO<bool>>> Outside { get; init; }
    }

    public sealed record Copy(DataTransfer Transfer) : HostRequest;

    public sealed record Paste : HostRequest {
        internal uint Number { get; init; }
        [Description("Takes what the clipboard holds, now or once it has arrived")]
        public Func<DataTransfer, IO<Unit>> Answer { get; init; } = static _ => unitIO;
    }

    public sealed record Browse(Key Pane, FileRules Rules, Option<string> Current, SKRect Beside) : HostRequest {
        internal Option<Key> Field { get; init; }
        [Description("Takes the path a person chose, and stays uncalled where they chose none")]
        public Func<string, IO<Unit>> Answer { get; init; } = static _ => unitIO;
    }

    public sealed record Announce(Key Element, string Text, LiveRegion Live) : HostRequest;

    [Description("The pointer reached a stop, one things align at or the end of a range")]
    public sealed record Haptic(bool AtLimit) : HostRequest;
}

[Description("What a host tells: input, the stage, how the system looks, the time the next frame shows, and where the pointer is over what the panes cover")]
public readonly union HostSignal(InputEvent, Stage, HostAppearance, NodaTime.Duration, Option<Spot>);

public interface IPaneHost : IDisposable {
    public IO<Stage> Stage { get; }
    public IO<HostAppearance> Appearance { get; }

    [Description("The answer tells whether the panes took an input, which the host otherwise passes on")]
    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer);

    [Description("Shows a whole state, which the host compares with what it shows")]
    public IO<Unit> Present(Presentation next);

    [Description("Runs work on the thread that owns the windows")]
    public IO<T> Invoke<T>(IO<T> work);

    public IO<Unit> Request(HostRequest request) => unitIO;

    public IO<Unit> Dispatch(object owner, IO<Unit> actions) => actions;
}

[Description("A host that also floats panes over views of the application")]
public interface IOverlayHost : IPaneHost {
    public IO<Unit> Cover(Seq<CoveredView> views);

    [Description("Takes the picture over, and disposes it once another stands in its place")]
    public IO<Unit> Beneath(Key view, Underlay underlay);
}
