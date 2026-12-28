using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Cameras;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Glare {
    public static Picture Bright(Picture input, float threshold, float knee, Seq<Mask> from) {
        Picture light = new Picture.Positional(input, new PositionalOperation.BrightPass(threshold, knee));
        return from.IsEmpty ? light : BlendingMode.Normal.Composite(light, light.Opaque, 1f, from, AlphaComposition.DestIn);
    }

    public static Picture Dirt(Picture light, Picture texture, float gain)
        => BlendingMode.Multiply.Composite(
            light.Opaque, new Picture.Point(texture.Opaque, new ColorTransform.Affine(Matrix4x4.CreateScale(gain) with { Translation = Vector3.One })), 1f, []);
}
