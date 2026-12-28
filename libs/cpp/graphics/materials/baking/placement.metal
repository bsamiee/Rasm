#include "graphics/imaging/relief/domain.h"
#include "graphics/materials/program.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "placement.h"
#include "region.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_placed(metal::texture2d<float, metal::access::read> positions [[texture(0)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(1)]],
    metal::texture2d<float, metal::access::read> relief [[texture(2)]],
    metal::texture2d<float, metal::access::read> distances [[texture(3)]],
    metal::texture2d<uint, metal::access::read> units [[texture(4)]],
    metal::texture2d<float, metal::access::read> cuts [[texture(5)]],
    metal::texture2d<float, metal::access::read> lifts [[texture(6)]],
    metal::texture2d<float, metal::access::read> mesh [[texture(7)]],
    constant Material_region& region [[buffer(2)]],
    device Surface_state* after [[buffer(4)]]) {
    const Bake_pixel texel{region};
    const material_placement placement = region.placement;
    const uint2 extent = extent_of(region);
    const uint2 raster = texel.pixel % extent;
    const float2 period = placement.texel * metal::select(float2(0.0F), float2(extent), wraps(region.domain, metal_wrap_mode_code_periodic));
    const auto stated = [&] {
        return region.footprint > 0.0F ? planar(positions.read(texel.pixel).xyz, region.footprint)
                                       : surface_steps(positions, texel.pixel, positions.read(texel.pixel), same_chart(charts, texel.pixel));
    };
    const auto flat = [&] { return planar(float3(shading::sample_position(continued_pixel(region, texel.pixel)) * placement.texel, 0.0F), placement.texel); };
    const auto rise = [&] { return image_duals(relief, region.domain, shading::sample_position(raster))[0]; };
    const float3 shape = read_or(mesh, raster, float4(0.0F, 0.0F, 1.0F, 0.0F)).xyz;
    const Surface_surroundings around{.sky = float3(0.0F, 0.0F, 1.0F), .visibility = Dual<2>(shape.z), .shapes = {{{float2(0.0F), shape.xy}}}};
    const Surface_state bare = unformed(placed(metal::is_null_texture(positions) ? flat() : stated(), placement), around, period);
    const Surface_state risen = metal::is_null_texture(relief) ? bare : bare.raised(rise());
    const auto drawn = [&] {
        const float2 texel_size(region.domain.texel_size);
        const float4 edge = distances.read(raster);
        const uint unit = units.read(raster).y;
        const float4 lift = lifts.read(raster);
        const auto laid = [&] {
            const auto cut = surface_steps(cuts, raster, cuts.read(raster), same_chart(units, raster));
            return risen.with<&Surface_state::stock, &Surface_state::element>(placed(cut, placement), unit).raised(Dual<2>(lift.x, lift.yz * texel_size));
        };
        return (unit != 0U ? laid() : risen).with<&Surface_state::edge>(Dual<2>(metal::clamp(edge.x, -FLT_MAX, FLT_MAX), edge.yz * texel_size));
    };
    after[texel.index] = metal::is_null_texture(distances) ? risen : drawn();
}
