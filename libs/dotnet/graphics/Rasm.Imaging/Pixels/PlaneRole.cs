using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Color;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<string>]
[ValidationError<Fault<ImagingReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class PlaneRole {
    public static readonly PlaneRole Beauty = Create(nameof(Beauty));
    public static readonly PlaneRole Raw = Create(nameof(Raw));
    public static readonly PlaneRole Depth = Create(nameof(Depth));
    public static readonly PlaneRole InverseDepth = Create(nameof(InverseDepth));
    public static readonly PlaneRole Normal = Create(nameof(Normal));
    public static readonly PlaneRole Albedo = Create(nameof(Albedo));
    public static readonly PlaneRole DiffuseAlbedo = Create(nameof(DiffuseAlbedo));
    public static readonly PlaneRole SpecularAlbedo = Create(nameof(SpecularAlbedo));
    public static readonly PlaneRole Roughness = Create(nameof(Roughness));
    public static readonly PlaneRole Motion = Create(nameof(Motion));
    public static readonly PlaneRole Position = Create(nameof(Position));
    public static readonly PlaneRole ObjectId = Create(nameof(ObjectId));
    public static readonly PlaneRole MaterialId = Create(nameof(MaterialId));
    public static readonly PlaneRole Alpha = Create(nameof(Alpha));
    public static readonly PlaneRole Mask = Create(nameof(Mask));
    public static readonly PlaneRole Reactive = Create(nameof(Reactive));
    public static readonly PlaneRole Exposure = Create(nameof(Exposure));
    public static readonly PlaneRole SpecularHitDistance = Create(nameof(SpecularHitDistance));
    public static readonly PlaneRole DenoiseStrength = Create(nameof(DenoiseStrength));
    public static readonly PlaneRole TransparencyOverlay = Create(nameof(TransparencyOverlay));
    public static readonly PlaneRole GainMap = Create(nameof(GainMap));

    private static readonly Seq<(PlaneRole Role, Seq<string> Aliases)> s_colors = [
        (Beauty, ["rgba", "color", "combined"]), (Raw, []), (Albedo, []), (DiffuseAlbedo, ["diffuse", "diffcol"]), (SpecularAlbedo, ["specular"]), (TransparencyOverlay, []),
    ];

    private static readonly Seq<(PlaneRole Role, Seq<string> Aliases)> s_values = [
        (Depth, ["z", "distance", "zdepth"]), (InverseDepth, []), (Normal, ["normals", "n", "normalxyz", "nworld", "ncamera"]), (Roughness, []),
        (Motion, ["velocity", "mv", "vector"]), (Position, ["p", "worldposition", "pworld", "pcamera"]), (ObjectId, ["indexob"]), (MaterialId, ["indexma"]),
        (Alpha, ["a"]), (Mask, ["matte"]), (Reactive, []), (Exposure, []), (SpecularHitDistance, []), (DenoiseStrength, []), (GainMap, []),
    ];

    private static readonly FrozenDictionary<string, PlaneRole> s_names = (s_colors + s_values)
        .Bind(static row => Letters(row.Role._value).Cons(row.Aliases).Map(name => (Name: name, row.Role)))
        .ToFrozenDictionary(static row => row.Name, static row => row.Role, StringComparer.OrdinalIgnoreCase);

    public static Seq<PlaneRole> Known { get; } = (s_colors + s_values).Map(static row => row.Role).Strict();

    public bool IsColor => s_colors.Exists(row => row.Role == this);

    public static Option<PlaneRole> Find(string name)
        => string.IsNullOrWhiteSpace(name) ? Beauty : s_names.TryGetValue(Letters(name), out PlaneRole? role) ? role : Option<PlaneRole>.None;

    public Picture Measured(Picture plane, PixelExtent extent, Option<float> meters)
        => this == Normal ? new Picture.Generated(extent, new UnitNormals(plane))
            : meters.Fold(plane, (source, scale) => this switch {
                _ when this == Depth || this == SpecularHitDistance => new Picture.Generated(extent, new DepthMeters(source, scale)),
                _ when this == InverseDepth || this == Position => new Picture.Transformed(source, new ColorTransform.Affine(Matrix4x4.CreateScale(this == Position ? scale : 1f / scale))),
                _ => source,
            });

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref string value)
        => (validationError, value) = JsonNamingPolicy.KebabCaseLower.ConvertName(value.Trim()) switch {
            "" => (Fault.Of(ImagingReason.Missing, nameof(PlaneRole)), value),
            var name => (null, name),
        };

    private static string Letters(string name) => string.Concat(name.Where(char.IsLetterOrDigit));
}

public sealed record DepthMeters(Picture Distances, float Meters) : PictureGenerator;
public sealed record UnitNormals(Picture Sums) : PictureGenerator;
