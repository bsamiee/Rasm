using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PointSpread {
    public sealed record Veiling(double DegreesPerPixel) : PointSpread;
    public sealed record Diffraction(Iris Pupil, double Airy, Gamut Working, float SpectralSpread = 1f) : PointSpread;
    public sealed record Bokeh(Iris Iris, double Fringe, Vector4 Radii) : PointSpread;

    public Fin<Picture> Convolved(Picture light, PixelExtent frame, WrapMode border)
        => (this switch {
            Veiling or Diffraction => PixelExtent.Validated(2 * frame.Width - 1, 2 * frame.Height - 1),
            Bokeh bokeh => ImageFilter.TapsWithin(float.Abs(TensorPrimitives.MaxMagnitude([bokeh.Radii.X, bokeh.Radii.Y, bokeh.Radii.Z, bokeh.Radii.W])) * bokeh.Iris.Reach)
                .Bind(static side => PixelExtent.Validated(side, side)),
        }).Map(Picture (spread) => new Picture.Convolved(light, new Picture.Generated(spread, new ProceduralField.Spread(this)), border));
}
