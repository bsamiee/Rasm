using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CoveredView(Key Key, nint View) {
    public Option<SKRect> Part { get; init; }
    public Seq<SKRect> Occupied { get; init; }
    public Seq<SKRect> Subjects { get; init; }
}

public sealed record Underlay {
    public Option<ToneField> Tones { get; init; }
    public Option<(ImageSource Source, SKRect Frame)> Picture { get; init; }
}

public interface IOverlayHost : IPaneHost {
    public IO<Unit> Cover(Seq<CoveredView> views);
    public IO<Unit> Beneath(Key view, Underlay underlay);
}
