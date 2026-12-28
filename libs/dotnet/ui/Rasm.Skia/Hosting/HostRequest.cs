using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Interactions;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record HostRequest {
    public sealed record Drag(Key Pane, Transfer Transfer, SKPoint At) : HostRequest {
        public Option<Painting> Preview { get; init; }
    }

    public sealed record Copy(Transfer Transfer) : HostRequest;

    public sealed record Paste(Key Pane, uint Request) : HostRequest;

    public sealed record Browse(Key Pane, Key Field, FileRules Rules, Option<string> Current, SKRect Beside) : HostRequest;

    public sealed record Announce(Key Element, string Text, AccessLive Live) : HostRequest;

    public sealed record Haptic(DetentKind Kind) : HostRequest;
}
