using System.ComponentModel;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IRenderer {
    [Description("Largest picture it draws at once")]
    public PixelExtent Largest { get; }

    public IO<PixelFrame> Rendered(Picture picture, FramePixels frame);

    [Description("Takes every measurement of the reading in one pass")]
    public IO<T> Measured<T>(Reading<T> reading);

    [Description("How far a step over a picture of a size reads around a pixel, for drawing it in windows. One whose result all of the picture decides is refused, and so is one that states no reach. A repair answers once it knows its widest hole, and noise reduction by a known profile")]
    public Fin<EffectReach> Reach(PictureStep step, PixelExtent whole);

    [Description("How far the denoiser it draws with reads around a pixel, for cleaning a picture in windows that share one input scale")]
    public Fin<EffectReach> Reach(GuidePrefilter prefilter);
}

public sealed record FramePixels(PixelExtent Extent) {
    public Option<PixelFrame> Frame { get; init; }
    public HashMap<PlaneRole, PixelFrame> Guides { get; init; }

    public static implicit operator FramePixels(PixelExtent extent) => new(extent);

    public static implicit operator FramePixels(PixelFrame frame) => new(frame.Extent) { Frame = frame };
}
