using System.Text.Json;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class PlaneRole {
    public static readonly PlaneRole Beauty = new(nameof(Beauty), ["rgba", "color", "combined"], isColor: true);
    public static readonly PlaneRole Raw = new(nameof(Raw), [], isColor: true);
    public static readonly PlaneRole Depth = new(nameof(Depth), ["z", "distance", "zdepth"]);
    public static readonly PlaneRole InverseDepth = new(nameof(InverseDepth), []);
    public static readonly PlaneRole Normal = new(nameof(Normal), ["normals", "n", "normalxyz", "nworld", "ncamera"]);
    public static readonly PlaneRole Albedo = new(nameof(Albedo), [], isColor: true);
    public static readonly PlaneRole DiffuseAlbedo = new(nameof(DiffuseAlbedo), ["diffuse", "diffcol"], isColor: true);
    public static readonly PlaneRole SpecularAlbedo = new(nameof(SpecularAlbedo), ["specular"], isColor: true);
    public static readonly PlaneRole Roughness = new(nameof(Roughness), []);
    public static readonly PlaneRole Motion = new(nameof(Motion), ["velocity", "mv", "vector"]);
    public static readonly PlaneRole Position = new(nameof(Position), ["p", "world-position", "world_position", "pworld", "pcamera"]);
    public static readonly PlaneRole ObjectId = new(nameof(ObjectId), ["indexob"]);
    public static readonly PlaneRole MaterialId = new(nameof(MaterialId), ["indexma"]);
    public static readonly PlaneRole Alpha = new(nameof(Alpha), ["a"]);
    public static readonly PlaneRole Mask = new(nameof(Mask), ["matte"]);
    public static readonly PlaneRole Reactive = new(nameof(Reactive), []);
    public static readonly PlaneRole Exposure = new(nameof(Exposure), []);
    public static readonly PlaneRole SpecularHitDistance = new(nameof(SpecularHitDistance), []);
    public static readonly PlaneRole TransparencyOverlay = new(nameof(TransparencyOverlay), [], isColor: true);
    public static readonly PlaneRole GainMap = new(nameof(GainMap), []);

    private static readonly Lazy<FrozenDictionary<string, PlaneRole>> s_names = new(static () => Items
        .SelectMany(static role => (role._aliases + Seq(role.Key, role.Key.Replace('-', '_'), role.Key.Replace("-", "", StringComparison.Ordinal))).Distinct()
            .Map(name => (Name: name, Role: role)))
        .ToFrozenDictionary(static row => row.Name, static row => row.Role, StringComparer.OrdinalIgnoreCase));

    public bool IsColor { get; }

    private readonly Seq<string> _aliases;

    private PlaneRole(string name, Seq<string> aliases, bool isColor = false) : this(JsonNamingPolicy.KebabCaseLower.ConvertName(name), isColor, aliases) { }

    public static Option<PlaneRole> Find(string name)
        => string.IsNullOrWhiteSpace(name) ? Beauty : s_names.Value.TryGetValue(name.Trim(), out PlaneRole? role) ? role : Option<PlaneRole>.None;
}
