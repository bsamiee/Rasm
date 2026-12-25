using System.Text.Json;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GuideRole {
    public static readonly GuideRole Depth = new(nameof(Depth), static (plane, extent, meters) =>
        meters.Fold(plane, (distances, scale) => new PixelPass.Generated(extent, new ProceduralField.DepthMeters(distances, scale))));
    public static readonly GuideRole Normal = new(nameof(Normal), static (plane, extent, _) => new PixelPass.Generated(extent, new ProceduralField.UnitNormals(plane)));
    public static readonly GuideRole Albedo = new(nameof(Albedo), Unchanged, isColor: true);
    public static readonly GuideRole ObjectId = new(nameof(ObjectId), Unchanged);
    public static readonly GuideRole MaterialId = new(nameof(MaterialId), Unchanged);

    public bool IsColor { get; }

    private GuideRole(string name, Func<PixelPass, PixelExtent, Option<float>, PixelPass> measured, bool isColor = false)
        : this(JsonNamingPolicy.KebabCaseLower.ConvertName(name), isColor, measured) { }

    private static PixelPass Unchanged(PixelPass plane, PixelExtent extent, Option<float> meters) => plane;

    [UseDelegateFromConstructor]
    public partial PixelPass Measured(PixelPass plane, PixelExtent extent, Option<float> meters);
}
