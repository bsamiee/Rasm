using Rhino;
using Rhino.FileIO;
using Rhino.UI;

namespace Rasm.RhinoCommon.Documents.Units;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<Rhino.DocObjects.ActiveSpace>(SkipIComparable = true)]
public sealed partial class Space {
    public static readonly Space Model = new(
        Rhino.DocObjects.ActiveSpace.ModelSpace,
        static doc => Held(doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance,
            doc.ModelAngleToleranceRadians, doc.ModelDistanceDisplayMode, doc.ModelDistanceDisplayPrecision),
        static settings => Held(settings.ModelUnits, settings.ModelAbsoluteTolerance, settings.ModelRelativeTolerance,
            settings.ModelAngleToleranceRadians, settings.ModelDistanceDisplayMode, settings.ModelDistanceDisplayPrecision));

    public static readonly Space Page = new(
        Rhino.DocObjects.ActiveSpace.PageSpace,
        static doc => Held(doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance,
            doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision),
        static settings => Held(settings.PageUnits, settings.PageAbsoluteTolerance, settings.PageRelativeTolerance,
            settings.PageAngleToleranceRadians, settings.PageDistanceDisplayMode, settings.PageDistanceDisplayPrecision));

    [UseDelegateFromConstructor]
    public partial Fin<(LengthUnit Unit, Tolerances Tolerances, DistanceDisplayMode Display, int Precision)> Read(RhinoDoc doc);

    [UseDelegateFromConstructor]
    public partial Fin<(LengthUnit Unit, Tolerances Tolerances, DistanceDisplayMode Display, int Precision)> Stored(File3dmSettings settings);

    private static Fin<(LengthUnit Unit, Tolerances Tolerances, DistanceDisplayMode Display, int Precision)> Held(
        LengthUnit unit, double absolute, double relative, double angle, DistanceDisplayMode display, int precision)
        => Tolerances.Validated(absolute, relative, angle).Map(tolerances => (unit, tolerances, display, precision));
}
