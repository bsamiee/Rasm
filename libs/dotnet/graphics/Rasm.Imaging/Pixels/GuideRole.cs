using System.Text.Json;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GuideRole {
    public static readonly GuideRole Depth = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Depth)), static (plane, extent, meters) =>
        meters.Fold(plane, (distances, scale) => new PixelPass.Generated(extent, new ProceduralField.DepthMeters(distances, scale))));
    public static readonly GuideRole Normal = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Normal)),
        static (plane, extent, _) => new PixelPass.Generated(extent, new ProceduralField.UnitNormals(plane)));
    public static readonly GuideRole Albedo = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Albedo)), Unchanged);
    public static readonly GuideRole ObjectId = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(ObjectId)), Unchanged);
    public static readonly GuideRole MaterialId = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(MaterialId)), Unchanged);

    private static PixelPass Unchanged(PixelPass plane, PixelExtent extent, Option<float> meters) => plane;

    [UseDelegateFromConstructor]
    public partial PixelPass Measured(PixelPass plane, PixelExtent extent, Option<float> meters);
}
