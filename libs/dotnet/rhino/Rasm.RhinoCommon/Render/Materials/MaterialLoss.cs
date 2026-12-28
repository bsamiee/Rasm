using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Materials;
using Rasm.Materials.Maps;
using Rhino;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialLoss(MaterialChannel Property, bool Reduced) {
    private const int Texels = 128;

    private static readonly FrozenDictionary<material_property, (material_property Property, int Lane)> s_weights = new (material_property Of, (material_property Property, int Lane) By)[] {
        (material_property.edge_tint, (material_property.conductor, 3)),
        (material_property.haze, (material_property.haze, 3)), (material_property.haze_roughness, (material_property.haze, 3)),
        (material_property.haze_anisotropy, (material_property.haze, 3)),
        (material_property.transmission, (material_property.transmission, 3)), (material_property.scattering, (material_property.transmission, 3)),
        (material_property.transmission_scatter_anisotropy, (material_property.transmission, 3)),
        (material_property.transmission_depth, (material_property.transmission, 3)), (material_property.dispersion, (material_property.transmission, 3)),
        (material_property.subsurface, (material_property.subsurface, 3)), (material_property.subsurface_radius, (material_property.subsurface, 3)),
        (material_property.subsurface_scatter_anisotropy, (material_property.subsurface, 3)),
        (material_property.coat, (material_property.coat, 3)), (material_property.coat_roughness, (material_property.coat, 3)),
        (material_property.coat_ior, (material_property.coat, 3)), (material_property.coat_anisotropy, (material_property.coat, 3)),
        (material_property.coat_darkening, (material_property.coat, 3)), (material_property.coat_thickness, (material_property.coat, 3)),
        (material_property.coat_slope_covariance, (material_property.coat, 3)),
        (material_property.fuzz, (material_property.fuzz, 3)), (material_property.fuzz_roughness, (material_property.fuzz, 3)), (material_property.fuzz_lean, (material_property.fuzz, 3)),
        (material_property.thin_film_thickness, (material_property.thin_film_weight, 0)), (material_property.thin_film_ior, (material_property.thin_film_weight, 0)),
        (material_property.emission, (material_property.emission, 3)),
        (material_property.fluorescence, (material_property.fluorescence, 3)), (material_property.fluorescence_band, (material_property.fluorescence, 3)),
        (material_property.glint_roughness, (material_property.glint_density, 0)),
    }.ToFrozenDictionary(static row => row.Of, static row => row.By);

    private static readonly FrozenSet<material_property> s_facets = [
        material_property.glint_density, material_property.glint_roughness, material_property.spread_slope,
        material_property.slope_covariance, material_property.coat_slope_covariance, material_property.displacement,
    ];

    private static readonly Seq<MaterialChannel> s_seen = material_texel.Stored
        .Filter(static channel => (int)channel.Property * sizeof(float) < Unsafe.SizeOf<metal_surface_properties>() || s_facets.Contains(channel.Property)).Strict();

    public static IO<Seq<MaterialLoss>> Of(MaterialFinish finish, Option<RhinoDoc> document = default)
        => from source in finish.Maps(document)
           from maps in MaterialBake.InBackground(source.Read(Texels, s_seen.Map(static channel => channel.Property)))
           select Of(maps);

    public static Seq<MaterialLoss> Of(MaterialMaps maps)
        => s_seen.Filter(channel => s_weights.TryGetValue(channel.Property, out (material_property Property, int Lane) weight) is false
                || maps.Range(weight.Property).Most[weight.Lane] > 0f)
            .Bind(channel => {
                (Vector4 low, Vector4 high) = maps.Range(channel.Property);
                (uint kept, uint reduced) = MaterialSampling.Carried(channel.Property);
                uint used = Enumerable.Range(0, channel.Lanes).Where(lane => low[lane] != channel.Unformed[lane] || high[lane] != channel.Unformed[lane])
                    .Aggregate(0u, static (lanes, lane) => lanes | (1u << lane));
                return ((used & ~kept & ~reduced) is not 0u, (used & ~kept & reduced) is not 0u) switch {
                    (true, _) => Seq(new MaterialLoss(channel, Reduced: false)),
                    (false, true) => Seq(new MaterialLoss(channel, Reduced: true)),
                    (false, false) => Seq<MaterialLoss>(),
                };
            }).Strict();
}
