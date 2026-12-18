using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.IO.Hashing;
using Rasm.Imaging.Color;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PlaneKind {
    Beauty = 0,
    Raw = 1,
    Depth = 2,
    InverseDepth = 3,
    Normal = 4,
    Albedo = 5,
    DiffuseAlbedo = 6,
    SpecularAlbedo = 7,
    Roughness = 8,
    Motion = 9,
    Position = 10,
    ObjectId = 11,
    MaterialId = 12,
    Alpha = 13,
    Mask = 14,
    Reactive = 15,
    Exposure = 16,
    SpecularHitDistance = 17,
    TransparencyOverlay = 18,
    GainMap = 19,
    Custom = 20,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PlaneRole : IComparable<PlaneRole> {
    private PlaneRole(PlaneKind kind, string name, PixelFormat defaultFormat, bool isColor)
        => (Kind, Name, DefaultFormat, IsColor) = (kind, name, defaultFormat, isColor);

    public PlaneKind Kind { get; }
    public string Name { get; }
    public PixelFormat DefaultFormat { get; }
    public bool IsColor { get; }

    public static PlaneRole Beauty { get; } = new(PlaneKind.Beauty, "beauty", PixelFormat.Rgba16F, isColor: true);
    public static PlaneRole Raw { get; } = new(PlaneKind.Raw, "raw", PixelFormat.Rgba16F, isColor: true);
    public static PlaneRole Depth { get; } = new(PlaneKind.Depth, "depth", PixelFormat.R32F, isColor: false);
    public static PlaneRole InverseDepth { get; } = new(PlaneKind.InverseDepth, "inverse-depth", PixelFormat.R32F, isColor: false);
    public static PlaneRole Normal { get; } = new(PlaneKind.Normal, "normal", PixelFormat.Rgba16F, isColor: false);
    public static PlaneRole Albedo { get; } = new(PlaneKind.Albedo, "albedo", PixelFormat.Rgba16F, isColor: true);
    public static PlaneRole DiffuseAlbedo { get; } = new(PlaneKind.DiffuseAlbedo, "diffuse-albedo", PixelFormat.Rgba16F, isColor: true);
    public static PlaneRole SpecularAlbedo { get; } = new(PlaneKind.SpecularAlbedo, "specular-albedo", PixelFormat.Rgba16F, isColor: true);
    public static PlaneRole Roughness { get; } = new(PlaneKind.Roughness, "roughness", PixelFormat.R16F, isColor: false);
    public static PlaneRole Motion { get; } = new(PlaneKind.Motion, "motion", PixelFormat.Rg16F, isColor: false);
    public static PlaneRole Position { get; } = new(PlaneKind.Position, "position", PixelFormat.Rgba32F, isColor: false);
    public static PlaneRole ObjectId { get; } = new(PlaneKind.ObjectId, "object-id", PixelFormat.R32U, isColor: false);
    public static PlaneRole MaterialId { get; } = new(PlaneKind.MaterialId, "material-id", PixelFormat.R32U, isColor: false);
    public static PlaneRole Alpha { get; } = new(PlaneKind.Alpha, "alpha", PixelFormat.R16F, isColor: false);
    public static PlaneRole Mask { get; } = new(PlaneKind.Mask, "mask", PixelFormat.R16F, isColor: false);
    public static PlaneRole Reactive { get; } = new(PlaneKind.Reactive, "reactive", PixelFormat.R16F, isColor: false);
    public static PlaneRole Exposure { get; } = new(PlaneKind.Exposure, "exposure", PixelFormat.R16F, isColor: false);
    public static PlaneRole SpecularHitDistance { get; } = new(PlaneKind.SpecularHitDistance, "specular-hit-distance", PixelFormat.R32F, isColor: false);
    public static PlaneRole TransparencyOverlay { get; } = new(PlaneKind.TransparencyOverlay, "transparency-overlay", PixelFormat.Rgba16F, isColor: true);
    public static PlaneRole GainMap { get; } = new(PlaneKind.GainMap, "gain-map", PixelFormat.R16F, isColor: false);

    public static Seq<PlaneRole> Standard { get; } = [
        Beauty, Raw, Depth, InverseDepth, Normal, Albedo, DiffuseAlbedo, SpecularAlbedo, Roughness, Motion,
        Position, ObjectId, MaterialId, Alpha, Mask, Reactive, Exposure, SpecularHitDistance, TransparencyOverlay, GainMap,
    ];

    private static readonly FrozenDictionary<string, PlaneRole> s_aliases = new (string Alias, PlaneRole Role)[] {
        ("beauty", Beauty), ("rgba", Beauty), ("color", Beauty), ("combined", Beauty),
        ("raw", Raw),
        ("depth", Depth), ("z", Depth), ("distance", Depth),
        ("inverse-depth", InverseDepth), ("inversedepth", InverseDepth), ("inverse_depth", InverseDepth),
        ("normal", Normal), ("normals", Normal), ("n", Normal),
        ("albedo", Albedo),
        ("diffuse-albedo", DiffuseAlbedo), ("diffusealbedo", DiffuseAlbedo), ("diffuse_albedo", DiffuseAlbedo), ("diffuse", DiffuseAlbedo),
        ("specular-albedo", SpecularAlbedo), ("specularalbedo", SpecularAlbedo), ("specular_albedo", SpecularAlbedo), ("specular", SpecularAlbedo),
        ("roughness", Roughness),
        ("motion", Motion), ("velocity", Motion), ("mv", Motion), ("vector", Motion),
        ("position", Position), ("p", Position), ("world-position", Position), ("world_position", Position),
        ("object-id", ObjectId), ("objectid", ObjectId), ("object_id", ObjectId),
        ("material-id", MaterialId), ("materialid", MaterialId), ("material_id", MaterialId),
        ("alpha", Alpha), ("a", Alpha),
        ("mask", Mask), ("matte", Mask),
        ("reactive", Reactive),
        ("exposure", Exposure),
        ("specular-hit-distance", SpecularHitDistance), ("specularhitdistance", SpecularHitDistance), ("specular_hit_distance", SpecularHitDistance),
        ("transparency-overlay", TransparencyOverlay), ("transparencyoverlay", TransparencyOverlay), ("transparency_overlay", TransparencyOverlay),
        ("gain-map", GainMap), ("gainmap", GainMap), ("gain_map", GainMap),
    }.ToFrozenDictionary(static row => row.Alias, static row => row.Role, StringComparer.OrdinalIgnoreCase);

    public static PlaneRole Custom(string name, PixelFormat? defaultFormat = null, bool isColor = false) {
        ArgumentException.ThrowIfNullOrWhiteSpace(name);
        return new(PlaneKind.Custom, name, defaultFormat ?? PixelFormat.Rgba32F, isColor);
    }

    public static PlaneRole Parse(string name)
        => string.IsNullOrWhiteSpace(name)
            ? Beauty
            : s_aliases.TryGetValue(name.Trim(), out PlaneRole? known) ? known : Custom(name.Trim());

    public static PlaneRole FromGuide(GuideRole role)
        => role.Map(depth: Depth, normal: Normal, albedo: Albedo, objectId: ObjectId, materialId: MaterialId);

    public Option<GuideRole> ToGuide()
        => Kind switch {
            PlaneKind.Depth => GuideRole.Depth,
            PlaneKind.Normal => GuideRole.Normal,
            PlaneKind.Albedo => GuideRole.Albedo,
            PlaneKind.ObjectId => GuideRole.ObjectId,
            PlaneKind.MaterialId => GuideRole.MaterialId,
            PlaneKind.Beauty or PlaneKind.Raw or PlaneKind.InverseDepth or PlaneKind.DiffuseAlbedo or PlaneKind.SpecularAlbedo
                or PlaneKind.Roughness or PlaneKind.Motion or PlaneKind.Position or PlaneKind.Alpha or PlaneKind.Mask
                or PlaneKind.Reactive or PlaneKind.Exposure or PlaneKind.SpecularHitDistance or PlaneKind.TransparencyOverlay
                or PlaneKind.GainMap or PlaneKind.Custom => None,
        };

    public bool Equals([NotNullWhen(true)] PlaneRole? other)
        => other is not null && (ReferenceEquals(this, other) || (Kind == other.Kind && string.Equals(Name, other.Name, StringComparison.Ordinal)));

    public override int GetHashCode() => HashCode.Combine(Kind, StringComparer.Ordinal.GetHashCode(Name));

    public int CompareTo(PlaneRole? other)
        => other is null ? 1
        : ReferenceEquals(this, other) ? 0
        : Kind.CompareTo(other.Kind) is var kind and not 0 ? kind
        : StringComparer.Ordinal.Compare(Name, other.Name);

    public void AppendDigest(XxHash128 hash) {
        hash.EnumValue(Kind);
        if (Kind is PlaneKind.Custom) hash.Text(Name);
    }

    public static bool operator <(PlaneRole? left, PlaneRole? right) => Comparer<PlaneRole>.Default.Compare(left, right) < 0;

    public static bool operator <=(PlaneRole? left, PlaneRole? right) => Comparer<PlaneRole>.Default.Compare(left, right) <= 0;

    public static bool operator >(PlaneRole? left, PlaneRole? right) => Comparer<PlaneRole>.Default.Compare(left, right) > 0;

    public static bool operator >=(PlaneRole? left, PlaneRole? right) => Comparer<PlaneRole>.Default.Compare(left, right) >= 0;
}

public sealed class FrameSet : IDisposable {
    private int _disposed;

    private FrameSet(PixelExtent extent, Map<PlaneRole, ImageBuffer> planes, ColorMetadata color, FrameRevision revision)
        => (Extent, Planes, Color, Revision) = (extent, planes, color, revision);

    public PixelExtent Extent { get; }
    public Map<PlaneRole, ImageBuffer> Planes { get; }
    public ColorMetadata Color { get; }
    public FrameRevision Revision { get; }
    public bool IsDisposed => Volatile.Read(ref _disposed) is not 0;

    public static Fin<FrameSet> Create(PixelExtent extent, Map<PlaneRole, ImageBuffer> planes, ColorMetadata color, FrameRevision? revision = null)
        => from nonEmpty in Fault.Unless(!planes.IsEmpty, ImagingReason.NoSamples, extent)
           from valid in planes.ToSeq().Traverse(entry => Fault.Unless(
               !entry.Value.IsDisposed && entry.Value.Extent == extent, ImagingReason.Mismatch, (entry.Key, entry.Value.Extent, extent))).As()
           select new FrameSet(extent, planes, color, revision ?? FrameRevision.Next());

    public static Fin<FrameSet> Single(PlaneRole role, ImageBuffer buffer, ColorMetadata color, FrameRevision? revision = null)
        => Create(buffer.Extent, Map((role, buffer)), color, revision);

    public Option<ImageBuffer> Plane(PlaneRole role) {
        ObjectDisposedException.ThrowIf(IsDisposed, this);
        return Planes.Find(role);
    }

    public Fin<ImageBuffer> Required(PlaneRole role) => Plane(role).ToFin(Fault.Of(ImagingReason.Missing, role));

    public bool Contains(PlaneRole role) => Plane(role).IsSome;

    public Fin<FrameSet> Clone() {
        ObjectDisposedException.ThrowIf(IsDisposed, this);
        return Planes.ToSeq().FoldWhile(Fin.Succ(Map<PlaneRole, ImageBuffer>()), static (held, item) => held.Bind(copied =>
            item.Value.Clone().Match<Fin<Map<PlaneRole, ImageBuffer>>>(
                Succ: copy => copied.Add(item.Key, copy),
                Fail: error => {
                    Release(copied);
                    return error;
                })), static step => step.State.IsSucc).Map(planes => new FrameSet(Extent, planes, Color, FrameRevision.Next()));
    }

    public void Dispose() {
        if (Interlocked.Exchange(ref _disposed, 1) is not 0) return;

        Release(Planes);
    }

    private static void Release(Map<PlaneRole, ImageBuffer> planes) => toSeq(planes.Values).Iter(static plane => plane.Dispose());
}
