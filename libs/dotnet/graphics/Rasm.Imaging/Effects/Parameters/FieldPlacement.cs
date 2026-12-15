using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.UI.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Effects.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FieldPlacement(UnitPoint Center, Angle Rotation) {
    public static FieldPlacement Default { get; } = new(UnitPoint.Center, Angle.Zero);

    public Matrix3x2 Frame(PixelExtent extent) => DistanceField.Frame(extent, extent.Point(Center.Vector), Rotation);
}
