#include "graphics/imaging/relief/exposure.h"
#include "graphics/materials/composition.h"
#include "graphics/materials/program.h"
#include "graphics/shading/color.h"
#include "graphics/shading/projections.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Field_level {
    Dual<2> level;
    float4 lanes;

    Field_level(const Dual<2> seen)
        : Field_level(seen, float4(seen.value)) {}

    Field_level(const Dual<2> seen, const float4 each)
        : level(seen), lanes(each) {}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto placed(const Surface_location at, const material_placement placement) -> Surface_location {
    return {rotated(placement.turn, at.point) + float3(placement.origin), rotated(placement.turn, at.dx), rotated(placement.turn, at.dy)};
}

auto planar(const float3 point, const float width) -> Surface_location { return {point, float3(width, 0.0F, 0.0F), float3(0.0F, width, 0.0F)}; }

auto extent_of(const constant Material_region& region) -> uint2 { return uint2(region.extent.x, region.extent.y); }

// --- [FIELDS]

auto sampled_field(const device material_field& field, const Surface_state held, const constant Material_region& region, const uint2 pixel) -> Field_level {
    const auto image = field.image;
    const bool metric = field.scale > 0.0F;
    const float2 extent = float2(texture_extent(image));
    const float density = metric ? extent.x / field.scale : 0.0F;
    const float2 share = extent / float2(extent_of(region));
    const auto wrap = [&](const metal_wrap_mode_code edge) { return metric || edge == metal_wrap_mode_code_periodic ? metal_wrap_mode_code_periodic : metal_wrap_mode_code_clamp; };
    const float2 point = metric ? (held.site.point.xy - float3(field.offset).xy) * density : shading::sample_position(pixel) * share;
    const auto steps = metric ? density * metal::float2x2(held.site.dx.xy, held.site.dy.xy) : metal::float2x2(float2(share.x, 0.0F), float2(0.0F, share.y));
    const float span = metric ? density * held.site.footprint() : metal::max(share.x, share.y);
    const uint level = metal::min(uint(metal::rint(span_level(span))), image.get_num_mip_levels() - 1U);
    const auto lanes = image_duals(image, Relief_domain{float2(1.0F), wrap(region.domain.across), wrap(region.domain.down)}, point, level);
    const uint lane = field.lane;
    const bool each_lane = lane == material_field_lane_each;
    const float4 shares = lane == material_field_lane_luminance ? float4(rec709_luma_weights, 0.0F) : float4(uint4(0U, 1U, 2U, 3U) == (each_lane ? 0U : lane));
    const Dual<2> seen = lanes[0] * shares.x + lanes[1] * shares.y + lanes[2] * shares.z + lanes[3] * shares.w;
    return {{seen.value, seen.slope * steps}, each_lane ? float4(lanes[0].value, lanes[1].value, lanes[2].value, lanes[3].value) : float4(seen.value)};
}

auto noise_field(const device material_field& field, const Surface_state held) -> Dual<2> {
    const auto noise = fbm(field.seed, {.detail = float(field.octaves) - 1.0F, .roughness = 0.5F, .lacunarity = 2.0F}).shifted(-float3(field.offset)).scaled(float3(1.0F / field.scale));
    return along(noise(placed(held.site)), held.site);
}

auto property_field(const device material_field& field, const device Surface_state& state, const Surface_state held) -> Dual<2> {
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
    switch (uint(field.property)) {
    case material_property_height:
        return held.height;
    case material_property_coat_height:
        return held.coat;
    case material_property_edge_distance:
        return held.edge;
    }
    return measured();
}

auto field_share(const device material_field& field, const device Surface_state& state, const Surface_state held, const constant Material_region& region, const uint2 pixel) -> Field_level {
    const auto read = [&]() -> Field_level {
        switch (field.kind) {
        case material_field_kind_noise:
            return Field_level(noise_field(field, held));
        case material_field_kind_property:
            return Field_level(property_field(field, state, held));
        case material_field_kind_image:
        case material_field_kind_cavity:
        case material_field_kind_curvature:
            return metal::is_null_texture(field.image) ? Field_level(field.least) : sampled_field(field, held, region, pixel);
        }
    };
    const Field_level found = read();
    const float scale = 1.0F / (field.most - field.least);
    const Dual<2> level = saturate((found.level - field.least) * scale);
    const float4 lanes = metal::saturate((found.lanes - field.least) * scale);
    const material_curve curve = field.curve;
    const float3 bent = curve(level.value);
    return {level.mapped(bent.x, bent.y, bent.z), float4(curve(lanes.x).x, curve(lanes.y).x, curve(lanes.z).x, curve(lanes.w).x)};
}

// --- [TILES]

auto cut_place(const constant Material_region& region, const uint2 pixel) -> uint2 { return region.axis == 0U ? pixel : pixel.yx; }

auto own_share(const device float* const cuts, const constant Material_region& region, const uint2 pixel) -> Dual<2> {
    const uint2 place = cut_place(region, pixel);
    const uint last = region.cut.y - 1U;
    const uint along = metal::min(place.y, last);
    const uint2 ends(metal::max(along, 1U) - 1U, metal::min(along + 1U, last));
    const float2 slope(1.0F, -safe_div(cuts[ends.y] - cuts[ends.x], float(ends.y - ends.x)));
    const auto crossed = [&] { return saturate(Dual<2>(float(place.x) + 0.5F - cuts[along], region.axis == 0U ? slope : slope.yx) * (1.0F / region.feather) + 0.5F); };
    return place.x < region.cut.x ? crossed() : Dual<2>(1.0F);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_placed(metal::texture2d<float, metal::access::read> positions [[texture(0)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(1)]],
    metal::texture2d<float, metal::access::read> relief [[texture(2)]],
    metal::texture2d<float, metal::access::read> distances [[texture(3)]],
    metal::texture2d<uint, metal::access::read> units [[texture(4)]],
    metal::texture2d<float, metal::access::read> cuts [[texture(5)]],
    metal::texture2d<float, metal::access::read> lifts [[texture(6)]],
    constant Material_region& region [[buffer(2)]],
    device Surface_state* after [[buffer(4)]]) {
    const Texel texel{region};
    const material_placement placement = region.placement;
    const uint2 extent = extent_of(region);
    const float2 period = placement.texel * metal::select(float2(0.0F), float2(extent), wraps(region.domain, metal_wrap_mode_code_periodic));
    const auto stated = [&] {
        return region.footprint > 0.0F ? planar(positions.read(texel.pixel).xyz, region.footprint)
                                       : surface_steps(positions, texel.pixel, positions.read(texel.pixel), same_chart(charts, texel.pixel));
    };
    const auto flat = [&] { return planar(float3(shading::sample_position(texel.pixel + extent * uint2(region.continued.x, region.continued.y)) * placement.texel, 0.0F), placement.texel); };
    const auto rise = [&] { return image_duals(relief, region.domain, shading::sample_position(texel.pixel))[0]; };
    const Surface_state bare = unformed(placed(metal::is_null_texture(positions) ? flat() : stated(), placement), {.sky = float4(0.0F, 0.0F, 1.0F, 1.0F)}, period);
    const Surface_state risen = metal::is_null_texture(relief) ? bare : bare.raised(rise());
    const auto drawn = [&] {
        const float2 texel_size(region.domain.texel_size);
        const float4 edge = distances.read(texel.pixel);
        const uint unit = units.read(texel.pixel).y;
        const float4 lift = lifts.read(texel.pixel);
        const auto laid = [&] {
            const auto cut = surface_steps(cuts, texel.pixel, cuts.read(texel.pixel), same_chart(units, texel.pixel));
            return risen.with<&Surface_state::stock, &Surface_state::element>(placed(cut, placement), unit).raised(Dual<2>(lift.x, lift.yz * texel_size));
        };
        return (unit != 0U ? laid() : risen).with<&Surface_state::edge>(Dual<2>(metal::clamp(edge.x, -FLT_MAX, FLT_MAX), edge.yz * texel_size));
    };
    after[texel.index] = metal::is_null_texture(distances) ? risen : drawn();
}

[[kernel]] void material_varied(constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    const device material_varying& control [[buffer(4)]],
    device uint* values [[buffer(5)]],
    device Dual<2>* shares [[buffer(6)]]) {
    const Texel texel{region};
    const Field_level share = field_share(control.field, before[texel.index], before[texel.index], region, texel.pixel);
    const float4 value = metal::mix(float4(control.least), float4(control.most), share.lanes);
    const uint4 stored = control.scalar == material_scalar_float32 ? as_type<uint4>(value) : as_type<uint4>(int4(metal::rint(value)));
    each(Steps<4U>(control.lanes), [&](const uint lane) { values[texel.index * region.words + region.word + lane] = stored[lane]; });
    region.led != 0U ? void(shares[texel.index] = share.level * (control.most.x - control.least.x) + control.least.x) : void();
}

[[kernel]] void material_surrounded(metal::texture2d<float, metal::access::read> sky [[texture(0)]],
    metal::texture2d<float, metal::access::read> curvature [[texture(1)]],
    metal::texture2d<float, metal::access::read> ground [[texture(2)]],
    metal::texture2d<float, metal::access::sample> runoff [[texture(3)]],
    metal::texture2d<uint, metal::access::read> regions [[texture(4)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(5)]],
    metal::texture2d<float, metal::access::read> washed [[texture(6)]],
    constant Material_region& region [[buffer(2)]],
    device Surface_state* states [[buffer(4)]]) {
    const Texel texel{region};
    const float2 at = shading::sample_position(texel.pixel);
    const auto read = [&](const auto image, const auto absent) { return metal::is_null_texture(image) ? absent : image.read(texel.pixel); };
    const metal::array<Surface_shape, material_shape_scales> stated{{{float2(0.0F), read(curvature, float4(0.0F)).xy}}};
    const auto measured = [&] {
        return fold(Steps<material_shape_scales>(), stated, [&](const uint scale, metal::array<Surface_shape, material_shape_scales> shapes) {
            const Dual<2> relief = relief_dual(heights, region.domain, at, metal::ldexp(region.finest, int(material_shape_octaves * scale)));
            shapes[scale] = {safe_div(relief.slope, float2(region.domain.texel_size)), principal_curvature(relief, region.domain.texel_size).convexity};
            return shapes;
        });
    };
    const auto flowing = [&] { return domain_sample(runoff, region.domain, at * float2(texture_extent(runoff)) / float2(extent_of(region)), 0.0F).xy; };
    const auto surrounded = [&](const Dual<2> loose, const Dual<2> water, const Dual<2> worn) -> Surface_surroundings {
        return {
            .sky = read(sky, float4(0.0F, 0.0F, 1.0F, 1.0F)),
            .shapes = metal::is_null_texture(curvature) && region.finest > 0.0F ? measured() : stated,
            .finest = metal::is_null_texture(curvature) ? region.finest : 0.0F,
            .runoff = metal::is_null_texture(runoff) ? float2(0.0F) : flowing(),
            .loose = loose,
            .water = water,
            .worn = worn,
            .washed = read(washed, float4(0.0F))[region.lane & 3U],
            .region = read(regions, uint4(0U)).x
        };
    };
    const auto weathered = [&] {
        const auto levels = image_duals(ground, region.domain, at);
        return surrounded(max(levels[1], 0.0F), max(levels[2], 0.0F), image_duals(heights, region.domain, at)[0] - levels[0]);
    };
    const Surface_surroundings found = metal::is_null_texture(ground) ? surrounded(0.0F, 0.0F, 0.0F) : weathered();
    states[texel.index] = states[texel.index].with<&Surface_state::surroundings>(found).raised(-found.worn);
}

[[kernel]] void material_closed(
    const device float* cuts [[buffer(0)]], constant Material_region& region [[buffer(2)]], device Surface_state* own [[buffer(4)]], const device Surface_state* continuation [[buffer(5)]]) {
    const Texel texel{region};
    const Dual<2> share = own_share(cuts, region, texel.pixel + extent_of(region) * uint2(region.continued.x, region.continued.y));
    const auto continued = [&]() -> Surface_state { return share.value > 0.0F ? blended(continuation[texel.index], own[texel.index], share) : continuation[texel.index]; };
    share.value < 1.0F ? void(own[texel.index] = continued()) : void();
}

[[kernel]] void material_rows(metal::texture2d_array<float, metal::access::write> rows [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]]) {
    const Texel texel{region};
    const float coverage = metal::is_null_texture(positions) ? 1.0F : positions.read(texel.pixel).a;
    const material_texel held = coverage > 0.0F ? texel_of(state[texel.index], coverage) : material_texel{};
    each_row(held, [&](const uint row, const float4 value) {
        (region.rows >> row & 1U) != 0U ? rows.write(value, texel.stored, material_row_slice(region.rows, row)) : void();
        return 0;
    });
}

static auto exported(const float4 value, const constant Material_region& region, const float4) -> float4 {
    return metal::select(float4(0.0F, 0.0F, 0.0F, 1.0F), value * region.scale + region.bias, uint4(0U, 1U, 2U, 3U) < region.lanes);
}

static auto exported(const float4 value, const constant Material_region& region, const uint4) -> uint4 {
    return uint4(uint(value.x) | (region.property == material_property_element ? uint(value.y) << 16U : 0U), 0U, 0U, 1U);
}

template <typename Channel>
[[kernel]] void material_export(
    metal::texture2d<Channel, metal::access::write> output [[texture(0)]], metal::texture2d_array<float, metal::access::read> rows [[texture(1)]], constant Material_region& region [[buffer(2)]]) {
    const Texel texel{region};
    const float4 value = property_value([&](const uint row) { return rows.read(texel.stored, material_row_slice(region.rows, row)); }, region.property);
    output.write(exported(value, region, metal::vec<Channel, 4>(0)), texel.pixel);
}

INSTANTIATE_KERNEL("material_export", material_export, float);
INSTANTIATE_KERNEL("material_export_counts", material_export, uint);

// --- [TILES]

[[kernel]] void material_difference(
    constant Material_region& region [[buffer(2)]], const device Surface_state* own [[buffer(3)]], const device Surface_state* continuation [[buffer(4)]], device float* costs [[buffer(5)]]) {
    const Texel texel{region};
    const uint2 place = cut_place(region, texel.pixel);
    const material_texel a = texel_of(own[texel.index], 1.0F);
    const material_texel b = texel_of(continuation[texel.index], 1.0F);
    const auto squared = [](const auto difference) { return metal::length_squared(float4(difference)); };
    const float step = (a.coat_height - b.coat_height) / (region.feather * region.placement.texel);
    costs[place.y * region.cut.x + place.x] = squared(a.surface.base * a.surface.base.a - b.surface.base * b.surface.base.a) + squared(a.surface.conductor - b.surface.conductor)
                                              + squared(float4(float2(a.coat_slope) - float2(b.coat_slope), step, a.surface.roughness - b.surface.roughness));
}

[[kernel, max_total_threads_per_threadgroup(material_cut_columns)]] void material_cut(constant Material_region& region [[buffer(2)]],
    device float* totals [[buffer(3)]],
    device uchar* moves [[buffer(4)]],
    const device float* costs [[buffer(5)]],
    const uint column [[thread_position_in_threadgroup]]) {
    const uint width = region.cut.x;
    const uint last = region.cut.y - 1U;
    const uint middle = width / 2U;
    const auto place = [&](const uint row, const uint across) { return (row & 1U) * width + across; };
    each(Steps<material_cut_rows>(region.extent.y), [&](const uint index) {
        const uint row = metal::min(region.first.y + index, last);
        const auto before = [&](const uint across) { return row == 0U ? 0.0F : totals[place(row + 1U, across)]; };
        const float3 near(before(metal::max(column, 1U) - 1U), before(column), before(metal::min(column + 1U, width - 1U)));
        const float least = metal::min3(near.x, near.y, near.z);
        const uint reach = metal::min3(row, last - row, middle - region.margin);
        const float total = metal::absdiff(column, middle) > reach ? FLT_MAX : least + costs[row * width + column];
        totals[place(row, column)] = total;
        moves[row * width + column] = near.y == least ? 1U : near.x == least ? 0U : 2U;
        metal::threadgroup_barrier(metal::mem_flags::mem_device);
    });
}

[[kernel]] void material_cut_traced(device float* cuts [[buffer(0)]], constant Material_region& region [[buffer(2)]], device uint& place [[buffer(3)]], const device uchar* moves [[buffer(4)]]) {
    const uint width = region.cut.x;
    const uint last = region.cut.y - 1U;
    place = fold(Steps<material_cut_rows>(region.extent.y), region.first.y == 0U ? width / 2U : place, [&](const uint index, const uint across) {
        const uint row = last - metal::min(region.first.y + index, last);
        cuts[row] = float(across) + 0.5F;
        return metal::min(across + moves[row * width + across] - 1U, width - 1U);
    });
}
