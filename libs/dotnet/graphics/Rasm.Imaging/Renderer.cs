using System.ComponentModel;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IRenderer {
    [Description("Largest picture it draws at once")]
    public PixelExtent Largest { get; }

    public IO<PixelFrame> Rendered(Picture picture, FramePixels frame);

    public IO<MeasuredValue> Measured(Picture picture, Measurement measurement);
}

public sealed record FramePixels(PixelExtent Extent) {
    public Option<PixelFrame> Frame { get; init; }
    public HashMap<GuideRole, PixelFrame> Guides { get; init; }

    public static implicit operator FramePixels(PixelExtent extent) => new(extent);

    public static implicit operator FramePixels(PixelFrame frame) => new(frame.Extent) { Frame = frame };
}
