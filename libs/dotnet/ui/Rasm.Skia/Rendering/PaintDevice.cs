using SkiaSharp;

namespace Rasm.Skia.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PaintDevice {
    public sealed record Raster : PaintDevice;

    public sealed record Ganesh(GRRecordingContext Context) : PaintDevice;

    public sealed record Graphite(SKGraphiteRecorder Recorder) : PaintDevice;
}
