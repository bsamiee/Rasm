using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Effects.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FieldPlacement(UnitPoint Center, Angle Rotation) {
    public static FieldPlacement Default { get; } = new(UnitPoint.Center, Angle.Zero);

    public Matrix3x2 Frame(PixelExtent extent) => DistanceField.Frame(extent, extent.Point(Center.Vector), Rotation);
}

public sealed record GeneratedLayer(BlendingMode Mode, float Exposure) {
    public static GeneratedLayer Default { get; } = new(BlendingMode.Normal, 0f);
    public static GeneratedLayer Added { get; } = Default with { Mode = BlendingMode.Add };

    public PixelPass Over(PixelPass input, PixelPass layer, float opacity = 1f) => Mode.Layered(input, layer.Exposed(Exposure), opacity);
}

public sealed record Resampling(Sampling Sampling, WrapMode Wrap) {
    public static Resampling Default { get; } = new(Sampling.Linear, WrapMode.Black);

    public (WrapMode Across, WrapMode Down) Edges => (Wrap, Wrap);

    public PixelPass Displaced(PixelPass input, Displacement field, Vector2 center) => input.Through(new CoordinateMap.Displacement(field, center, Sampling, Edges));
}
