#include "graphics/imaging/relief/domain.h"
#include "graphics/materials/program.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "placement.h"
#include "region.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Material_field_sample {
    Dual<2> level;
    float4 lanes;

    Material_field_sample(const Dual<2> seen)
        : Material_field_sample(seen, float4(seen.value)) {}

    Material_field_sample(const Dual<2> seen, const float4 each)
        : level(seen), lanes(each) {}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sample_image_field(const device material_field& field, const Surface_state held, const constant Material_region& region, const uint2 pixel) -> Material_field_sample {
    const auto image = field.image;
    const bool measured = field.kind != material_field_kind_image && region.windowed != 0U;
    const bool metric = field.kind == material_field_kind_image && field.space != material_field_space_raster && field.scale > 0.0F;
    const auto location = field.space == material_field_space_stock ? held.stock : held.site;
    const float2 extent = float2(texture_extent(image));
    const float density = metric ? extent.x / field.scale : 0.0F;
    const float2 share = measured ? float2(1.0F) : extent / float2(extent_of(region));
    const Relief_domain domain = measured ? region.measured : region.domain;
    const auto wrap = [&](const metal_wrap_mode_code edge) { return metric || edge == metal_wrap_mode_code_periodic ? metal_wrap_mode_code_periodic : metal_wrap_mode_code_clamp; };
    const float2 point = metric ? (location.point.xy - float3(field.offset).xy) * density : shading::sample_position(measured ? mapped_pixel(region, pixel) : pixel) * share;
    const auto steps = metric ? density * metal::float2x2(location.dx.xy, location.dy.xy) : metal::float2x2(float2(share.x, 0.0F), float2(0.0F, share.y));
    const float span = metric ? density * location.footprint() : metal::max(share.x, share.y);
    const uint level = metal::min(uint(metal::rint(span_level(span))), image.get_num_mip_levels() - 1U);
    const auto lanes = image_duals(image, Relief_domain{float2(1.0F), wrap(domain.across), wrap(domain.down)}, point, level);
    const uint lane = field.lane;
    const bool each_lane = lane == material_field_lane_each;
    const float4 shares = lane == material_field_lane_luminance ? float4(rec709_luma_weights, 0.0F) : float4(uint4(0U, 1U, 2U, 3U) == (each_lane ? 0U : lane));
    const Dual<2> seen = lanes[0] * shares.x + lanes[1] * shares.y + lanes[2] * shares.z + lanes[3] * shares.w;
    return {{seen.value, seen.slope * steps}, each_lane ? float4(lanes[0].value, lanes[1].value, lanes[2].value, lanes[3].value) : float4(seen.value)};
}

auto sample_noise_field(const device material_field& field, const Surface_state held) -> Dual<2> {
    const auto location = field.space == material_field_space_stock ? held.stock : held.site;
    const auto noise = fbm(field.seed, {.detail = float(field.octaves) - 1.0F, .roughness = 0.5F, .lacunarity = 2.0F}).shifted(-float3(field.offset)).scaled(float3(1.0F / field.scale));
    return along(noise(placed(location)), location);
}

auto sample_property_field(const device material_field& field, const device Surface_state& state, const Surface_state held) -> Dual<2> {
    const auto measured = [&]() -> Dual<2> {
        const auto surface = [&](const uint wanted) { return reinterpret_cast<const device float4*>(&state.surface)[wanted]; };
        const auto whole = [&] {
            const material_texel texel = texel_of(held, 1.0F);
            const auto row = [&](const uint wanted) { return each_row(texel, [&](const uint index, const float4 stored) { return metal::select(float4(0.0F), stored, index == wanted); }); };
            return property_value(row, field.property);
        };
        const float4 value = field.property < material_property_height ? property_value(surface, field.property) : whole();
        return metal::dot(metal::select(float4(0.0F), value, uint4(0U, 1U, 2U, 3U) == field.lane), float4(1.0F));
    };
    const auto identity = [&](const uint key) -> Dual<2> { return field.kind == material_field_kind_identity ? Dual<2>(unit_draws(pcg(uint3(key, field.seed, uint(field.property)))).x) : measured(); };
    switch (uint(field.property)) {
    case material_property_height:
        return held.height;
    case material_property_coat_height:
        return held.coat;
    case material_property_edge_distance:
        return held.edge;
    case material_property_hardness:
        return held.hardness;
    case material_property_pores:
        return held.pores;
    case material_property_pore_depth:
        return held.pore_depth;
    case material_property_loose:
        return held.surroundings.loose;
    case material_property_water:
        return held.surroundings.water;
    case material_property_worn:
        return held.surroundings.worn;
    case material_property_region:
        return identity(held.surroundings.region);
    case material_property_part:
        return identity(held.part);
    case material_property_constituent:
        return identity(held.constituent);
    case material_property_element:
        return identity(held.element);
    case material_property_piece:
        return identity(held.pieces.finest().key);
    case material_property_object:
        return identity(held.object.object);
    case material_property_instance:
        return identity(held.object.instance);
    case material_property_face:
        return identity(held.object.face);
    case material_property_lot:
        return identity(held.lot);
    }
    return measured();
}

auto evaluate_field(const device material_field& field, const device Surface_state& state, const Surface_state held, const constant Material_region& region, const uint2 pixel)
    -> Material_field_sample {
    const auto read = [&]() -> Material_field_sample {
        switch (field.kind) {
        case material_field_kind_noise:
            return Material_field_sample(sample_noise_field(field, held));
        case material_field_kind_property:
        case material_field_kind_identity:
            return Material_field_sample(sample_property_field(field, state, held));
        case material_field_kind_image:
        case material_field_kind_cavity:
        case material_field_kind_curvature:
            return metal::is_null_texture(field.image) ? Material_field_sample(field.least) : sample_image_field(field, held, region, pixel);
        }
    };
    const Material_field_sample found = read();
    const float scale = 1.0F / (field.most - field.least);
    const Dual<2> level = saturate((found.level - field.least) * scale);
    const float4 lanes = metal::saturate((found.lanes - field.least) * scale);
    const material_curve curve = field.curve;
    const float3 bent = curve(level.value);
    return {level.mapped(bent.x, bent.y, bent.z), float4(curve(lanes.x).x, curve(lanes.y).x, curve(lanes.z).x, curve(lanes.w).x)};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_varied(constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    const device material_varying& control [[buffer(4)]],
    device uint* values [[buffer(5)]],
    device Dual<2>* shares [[buffer(6)]]) {
    const Bake_pixel texel{region};
    const Material_field_sample share = evaluate_field(control.field, before[texel.index], before[texel.index], region, texel.pixel);
    const float4 value = metal::mix(float4(control.least), float4(control.most), share.lanes);
    const auto stored = [&]() -> uint4 {
        switch (control.scalar) {
        case material_scalar_float32:
            return as_type<uint4>(value);
        case material_scalar_int32:
            return as_type<uint4>(int4(metal::rint(value)));
        case material_scalar_uint32:
        case material_scalar_uint16:
        case material_scalar_uint8:
            return uint4(metal::rint(value));
        }
    }();
    each(Steps<4U>(control.lanes), [&](const uint lane) { values[texel.index * region.words + region.word + lane] = stored[lane]; });
    region.led != 0U ? void(shares[texel.index] = share.level * (control.most.x - control.least.x) + control.least.x) : void();
}
