using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.IO.Hashing;
using System.Text.Json;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlaneRole : IComparable<PlaneRole> {
    private readonly bool _named;

    public Option<GuideRole> Guide { get; }
    public string Name { get; }
    public PixelFormat DefaultFormat { get; }
    public bool IsColor { get; }

    public static PlaneRole Beauty { get; } = Color(nameof(Beauty));
    public static PlaneRole Raw { get; } = Color(nameof(Raw));
    public static PlaneRole Depth { get; } = Named(nameof(Depth), PixelPrecision.Float32, guide: GuideRole.Depth);
    public static PlaneRole InverseDepth { get; } = Named(nameof(InverseDepth), PixelPrecision.Float32);
    public static PlaneRole Normal { get; } = Named(nameof(Normal), PixelPrecision.Float16, ChannelLayout.Rgba, guide: GuideRole.Normal);
    public static PlaneRole Albedo { get; } = Color(nameof(Albedo), GuideRole.Albedo);
    public static PlaneRole DiffuseAlbedo { get; } = Color(nameof(DiffuseAlbedo));
    public static PlaneRole SpecularAlbedo { get; } = Color(nameof(SpecularAlbedo));
    public static PlaneRole Roughness { get; } = Named(nameof(Roughness));
    public static PlaneRole Motion { get; } = Named(nameof(Motion), PixelPrecision.Float16, ChannelLayout.Rg);
    public static PlaneRole Position { get; } = Named(nameof(Position), PixelPrecision.Float32, ChannelLayout.Rgba);
    public static PlaneRole ObjectId { get; } = Named(nameof(ObjectId), PixelPrecision.UInt32, guide: GuideRole.ObjectId);
    public static PlaneRole MaterialId { get; } = Named(nameof(MaterialId), PixelPrecision.UInt32, guide: GuideRole.MaterialId);
    public static PlaneRole Alpha { get; } = Named(nameof(Alpha));
    public static PlaneRole Mask { get; } = Named(nameof(Mask));
    public static PlaneRole Reactive { get; } = Named(nameof(Reactive));
    public static PlaneRole Exposure { get; } = Named(nameof(Exposure));
    public static PlaneRole SpecularHitDistance { get; } = Named(nameof(SpecularHitDistance), PixelPrecision.Float32);
    public static PlaneRole TransparencyOverlay { get; } = Color(nameof(TransparencyOverlay));
    public static PlaneRole GainMap { get; } = Named(nameof(GainMap));

    public static Seq<PlaneRole> Standard { get; } = [
        Beauty, Raw, Depth, InverseDepth, Normal, Albedo, DiffuseAlbedo, SpecularAlbedo, Roughness, Motion,
        Position, ObjectId, MaterialId, Alpha, Mask, Reactive, Exposure, SpecularHitDistance, TransparencyOverlay, GainMap,
    ];

    private static readonly FrozenDictionary<GuideRole, PlaneRole> s_guides =
        Standard.Choose(static role => role.Guide.Map(guide => (Guide: guide, Role: role))).ToFrozenDictionary(static row => row.Guide, static row => row.Role);
    private static readonly FrozenDictionary<string, int> s_rank =
        Standard.Map(static (role, index) => (role.Name, Index: index)).ToFrozenDictionary(static row => row.Name, static row => row.Index, StringComparer.Ordinal);

    private static readonly (string Alias, PlaneRole Role)[] s_channelAliases = [
        ("rgba", Beauty), ("color", Beauty), ("combined", Beauty),
        ("z", Depth), ("distance", Depth), ("zdepth", Depth),
        ("normals", Normal), ("n", Normal), ("normalxyz", Normal), ("nworld", Normal), ("ncamera", Normal),
        ("diffuse", DiffuseAlbedo), ("diffcol", DiffuseAlbedo), ("specular", SpecularAlbedo),
        ("velocity", Motion), ("mv", Motion), ("vector", Motion),
        ("p", Position), ("world-position", Position), ("world_position", Position), ("pworld", Position), ("pcamera", Position),
        ("indexob", ObjectId), ("indexma", MaterialId),
        ("a", Alpha), ("matte", Mask),
    ];

    private static readonly FrozenDictionary<string, PlaneRole> s_aliases = Standard
        .SelectMany(static role => Spellings(role.Name).Select(alias => (Alias: alias, Role: role)))
        .Concat(s_channelAliases).ToFrozenDictionary(static row => row.Alias, static row => row.Role, StringComparer.OrdinalIgnoreCase);

    private PlaneRole(string name, PixelFormat defaultFormat, bool isColor, bool named, Option<GuideRole> guide)
        => (Name, DefaultFormat, IsColor, _named, Guide) = (name, defaultFormat, isColor, named, guide);

    private static PlaneRole Named(
        string name, PixelPrecision precision = PixelPrecision.Float16, ChannelLayout layout = ChannelLayout.R, Option<GuideRole> guide = default, bool color = false)
        => new(JsonNamingPolicy.KebabCaseLower.ConvertName(name), new PixelFormat(precision, layout), color, named: true, guide);

    private static PlaneRole Color(string name, Option<GuideRole> guide = default) => Named(name, layout: ChannelLayout.Rgba, guide: guide, color: true);

    private static IEnumerable<string> Spellings(string name)
        => name.Contains('-', StringComparison.Ordinal) ? [name, name.Replace('-', '_'), name.Replace("-", "", StringComparison.Ordinal)] : [name];

    public static PlaneRole Custom(string name, PixelFormat? defaultFormat = null, bool isColor = false) {
        ArgumentException.ThrowIfNullOrWhiteSpace(name);
        return new(name, defaultFormat ?? new PixelFormat(PixelPrecision.Float32, ChannelLayout.Rgba), isColor, named: false, None);
    }

    public static PlaneRole Parse(string name)
        => string.IsNullOrWhiteSpace(name)
            ? Beauty
            : s_aliases.TryGetValue(name.Trim(), out PlaneRole? known) ? known : Custom(name.Trim());

    public static PlaneRole FromGuide(GuideRole role) => s_guides[role];

    public bool Equals([NotNullWhen(true)] PlaneRole? other)
        => other is not null && _named == other._named && string.Equals(Name, other.Name, StringComparison.Ordinal);

    public override int GetHashCode() => HashCode.Combine(_named, StringComparer.Ordinal.GetHashCode(Name));

    public int CompareTo(PlaneRole? other)
        => other is null ? 1 : (Rank, other.Rank) switch {
            (var left, var right) when left != right => left.CompareTo(right),
            _ => StringComparer.Ordinal.Compare(Name, other.Name),
        };

    private int Rank => _named ? s_rank[Name] : Standard.Count;

    public void AppendDigest(XxHash128 hash) => _ = _named ? hash.Integer(Rank) : hash.Integer(Rank).Text(Name);

    public static bool operator <(PlaneRole? left, PlaneRole? right) => Comparer<PlaneRole>.Default.Compare(left, right) < 0;

    public static bool operator <=(PlaneRole? left, PlaneRole? right) => Comparer<PlaneRole>.Default.Compare(left, right) <= 0;

    public static bool operator >(PlaneRole? left, PlaneRole? right) => Comparer<PlaneRole>.Default.Compare(left, right) > 0;

    public static bool operator >=(PlaneRole? left, PlaneRole? right) => Comparer<PlaneRole>.Default.Compare(left, right) >= 0;
}
