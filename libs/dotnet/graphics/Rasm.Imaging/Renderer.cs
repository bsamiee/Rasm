using System.ComponentModel;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IRenderer {
    [Description("Largest picture it draws at once")]
    public PixelExtent Largest { get; }

    public IO<PixelFrame> Rendered(Picture picture, FramePixels frame);

    [Description("Takes every measurement of the reading in one pass")]
    public IO<T> Measured<T>(Reading<T> reading);
}

public sealed record FramePixels(PixelExtent Extent) {
    public Option<PixelFrame> Frame { get; init; }
    public HashMap<GuideRole, PixelFrame> Guides { get; init; }

    public static implicit operator FramePixels(PixelExtent extent) => new(extent);

    public static implicit operator FramePixels(PixelFrame frame) => new(frame.Extent) { Frame = frame };
}
