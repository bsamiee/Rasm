using System.Text.Json;
using Rasm.Imaging.Procedural;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GuideRole {
    public static readonly GuideRole Depth = new(nameof(Depth), static (plane, extent, meters) =>
        meters.Fold(plane, (distances, scale) => new Picture.Generated(extent, new ProceduralField.DepthMeters(distances, scale))));
    public static readonly GuideRole Normal = new(nameof(Normal), static (plane, extent, _) => new Picture.Generated(extent, new ProceduralField.UnitNormals(plane)));
    public static readonly GuideRole Albedo = new(nameof(Albedo), Unchanged, isColor: true);
    public static readonly GuideRole ObjectId = new(nameof(ObjectId), Unchanged);
    public static readonly GuideRole MaterialId = new(nameof(MaterialId), Unchanged);

    public bool IsColor { get; }

    private GuideRole(string name, Func<Picture, PixelExtent, Option<float>, Picture> measured, bool isColor = false)
        : this(JsonNamingPolicy.KebabCaseLower.ConvertName(name), isColor, measured) { }

    private static Picture Unchanged(Picture plane, PixelExtent extent, Option<float> meters) => plane;

    [UseDelegateFromConstructor]
    public partial Picture Measured(Picture plane, PixelExtent extent, Option<float> meters);
}
