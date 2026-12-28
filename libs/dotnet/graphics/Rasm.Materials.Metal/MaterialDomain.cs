using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Relief;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct MaterialPlane(material_property Property, IMTLTexture Texture, float Least = 0f, float Most = 0f);

public sealed record MaterialAtlas(IMTLTexture Positions, UnitsNet.Length Pitch, Option<IMTLTexture> Charts = default) {
    public uint Gutter { get; init; } = 8u;
}

public sealed record MaterialGiven {
    public Option<IMTLTexture> Relief { get; init; }
    public Option<IMTLTexture> Normals { get; init; }
    public Option<IMTLTexture> Sky { get; init; }
    public Option<IMTLTexture> Curvature { get; init; }
    public Option<IMTLTexture> Ground { get; init; }
    public Option<IMTLTexture> Runoff { get; init; }
    public Option<IMTLTexture> Regions { get; init; }
    public Option<IMTLTexture> Hardness { get; init; }
    public Option<IMTLTexture> Supply { get; init; }
    public Option<IMTLTexture> Mesh { get; init; }
}

public sealed record MaterialPasses {
    public Option<Relief_relaxation> Relaxation { get; init; }
    public Option<Relief_exposure> Exposure { get; init; }
    public Option<Relief_weathering> Weathering { get; init; }
    public Option<material_wash> Wash { get; init; }
    public Option<material_grouping> Grouping { get; init; }
    public Option<(material_outline Outline, IMTLTexture Mask)> Outline { get; init; }
    public UnitsNet.Length Finest { get; init; }
}

public sealed record MaterialBaking(material_placement Placement) {
    public Option<PixelExtent> Source { get; init; }
    public metal_grid_origin First { get; init; }
    public uint Reduction { get; init; } = 1u;
    public Seq<MaterialPlane> Planes { get; init; }
    public Option<(IMTLTexture Texture, uint Mask)> Rows { get; init; }
    public Option<MaterialAtlas> Atlas { get; init; }
    public (WrapMode Across, WrapMode Down) Edges { get; init; } = (WrapMode.Clamp, WrapMode.Clamp);
    public UnitsNet.Length Pitch => Atlas.Map(static atlas => atlas.Pitch).IfNone(() => UnitsNet.Length.FromMeters(Placement.texel));
    public UnitsNet.Length Overlap { get; init; }
    public UnitsNet.Length Feather { get; init; }
    public MaterialGiven Given { get; init; } = new();
    public MaterialPasses Passes { get; init; } = new();
    public GpuPace Pace { get; init; } = GpuPace.Default;
}
