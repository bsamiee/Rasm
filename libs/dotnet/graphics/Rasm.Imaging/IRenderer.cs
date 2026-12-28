using Rasm.Imaging.Analysis;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IRenderer {
    public PixelExtent Largest { get; }

    public IO<PixelFrame> Rendered(Picture picture, FramePixels frame);

    public IO<T> Measured<T>(Reading<T> reading);

    public Fin<EffectReach> Reach(PictureStep step, PixelExtent whole);

    public Fin<EffectReach> Reach(GuidePrefilter prefilter);
}

public sealed record FramePixels(PixelExtent Extent) {
    public Option<PixelFrame> Frame { get; init; }
    public HashMap<PlaneRole, PixelFrame> Guides { get; init; }

    public static implicit operator FramePixels(PixelExtent extent) => new(extent);

    public static implicit operator FramePixels(PixelFrame frame) => new(frame.Extent) { Frame = frame };
}
