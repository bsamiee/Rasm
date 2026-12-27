#include "graphics/imaging/relief/exposure.h"
#include "graphics/materials/composition.h"
#include "graphics/materials/program.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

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

// --- [SURFACE]

auto placed(const Surface_location at, const material_placement placement) -> Surface_location {
    return {rotated(placement.turn, at.point) + float3(placement.origin), rotated(placement.turn, at.dx), rotated(placement.turn, at.dy)};
}

auto planar(const float3 point, const float width) -> Surface_location { return {point, float3(width, 0.0F, 0.0F), float3(0.0F, width, 0.0F)}; }

auto extent_of(const constant Material_region& region) -> uint2 { return uint2(region.extent.x, region.extent.y); }

auto combine_curvatures(const float2 relief, const float2 mesh) -> float2 {
    const float2 spans(relief.x - relief.y, mesh.x - mesh.y);
    const float narrowing = safe_div(spans.x * spans.y, spans.x + spans.y + metal::length(spans));
    return relief + mesh + float2(-narrowing, narrowing);
}

// --- [FIELDS]

auto sample_image_field(const device material_field& field, const Surface_state held, const constant Material_region& region, const uint2 pixel) -> Material_field_sample {
    const auto image = field.image;
    const bool metric = field.kind == material_field_kind_image && field.space != material_field_space_raster && field.scale > 0.0F;
    const auto location = field.space == material_field_space_stock ? held.stock : held.site;
    const float2 extent = float2(texture_extent(image));
    const float density = metric ? extent.x / field.scale : 0.0F;
    const float2 share = extent / float2(extent_of(region));
    const auto wrap = [&](const metal_wrap_mode_code edge) { return metric || edge == metal_wrap_mode_code_periodic ? metal_wrap_mode_code_periodic : metal_wrap_mode_code_clamp; };
    const float2 point = metric ? (location.point.xy - float3(field.offset).xy) * density : shading::sample_position(pixel) * share;
    const auto steps = metric ? density * metal::float2x2(location.dx.xy, location.dy.xy) : metal::float2x2(float2(share.x, 0.0F), float2(0.0F, share.y));
    const float span = metric ? density * location.footprint() : metal::max(share.x, share.y);
    const uint level = metal::min(uint(metal::rint(span_level(span))), image.get_num_mip_levels() - 1U);
    const auto lanes = image_duals(image, Relief_domain{float2(1.0F), wrap(region.domain.across), wrap(region.domain.down)}, point, level);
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
    case material_property_region:
        return identity(held.surroundings.region);
    case material_property_part:
        return identity(held.part);
    case material_property_constituent:
        return identity(held.constituent);
    case material_property_element:
        return identity(held.element);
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

// --- [TILES]

auto stock_pixel(const constant Material_region& region, const uint2 pixel, const bool2 paired) -> uint2 {
    const uint2 extent = extent_of(region);
    const uint2 copy(region.continued.x, region.continued.y);
    const uint2 reflected = extent - 1U - pixel;
    const float2 distance = shading::sample_position(metal::select(pixel, reflected, copy != 0U));
    return metal::select(pixel, reflected, paired & (distance < 0.5F * region.feather)) + extent * copy;
}

auto seam_coordinates(const constant Material_region& region, const uint2 pixel) -> uint2 { return region.axis == 0U ? pixel : pixel.yx; }

auto seam_weight(const device float* const cuts, const constant Material_region& region, const uint2 pixel) -> Dual<2> {
    const bool2 paired(false, region.axis == 0U && region.cut.y > region.extent.y);
    const uint2 place = seam_coordinates(region, stock_pixel(region, pixel, paired));
    const uint last = region.cut.y - 1U;
    const uint along = metal::min(place.y, last);
    const uint2 ends(metal::max(along, 1U) - 1U, metal::min(along + 1U, last));
    const float2 slope(1.0F, -safe_div(cuts[ends.y] - cuts[ends.x], float(ends.y - ends.x)));
    const auto crossed = [&] { return saturate(Dual<2>(float(place.x) + 0.5F - cuts[along], region.axis == 0U ? slope : slope.yx) * (1.0F / region.feather) + 0.5F); };
    return place.x < region.cut.x ? crossed() : Dual<2>(1.0F);
}

// --- [EXPORT]

[[gnu::always_inline]] auto adding(const Material_area& held, const thread material_texel& next) -> Material_area {
    const auto& mean = held.mean;
    const float covered = mean.coverage + next.coverage;
    const float retained = mean.coverage * mean.surface.opacity;
    const float visible = next.coverage * next.surface.opacity;
    const auto alone = [&] {
        const auto& shown = retained > 0.0F ? mean : next;
        const auto surface = with<&metal_surface_properties::opacity>(shown.surface, (retained + visible) / covered);
        return with<&material_texel::surface, &material_texel::coverage>(shown, surface, covered);
    };
    const auto together = [&]() -> material_texel {
        const float area = next.coverage / covered;
        const float share = safe_div(visible, retained + visible, area);
        const auto average = [&](const auto a, const auto b) { return metal::mix(a, b, share); };
        const auto spread = [&](const float2 d) { return share * (1.0F - share) * float3(metal::dot(d, d), d.x * d.x - d.y * d.y, 2.0F * d.x * d.y); };
        const float3 base = spread(float2(next.slope) - float2(mean.slope));
        const float3 coat = spread(float2(next.coat_slope) - float2(mean.coat_slope));
        const auto& a = mean.surface;
        const auto& b = next.surface;
        const auto fourth = [](const float r) { return r * r * (r * r); };
        const float power = average(fourth(a.roughness), fourth(b.roughness));
        const float2 moment = average(fourth(a.roughness) * a.anisotropy, fourth(b.roughness) * b.anisotropy);
        const float density = average(mean.glint_density, next.glint_density);
        const auto glints = [](const auto& at) { return at.glint_density * at.glint_roughness * at.glint_roughness; };
        const auto& identity = visible > held.largest ? next : mean;
        const float haze = average(a.haze, b.haze);
        const float hazy = safe_div(share * b.haze, haze, share);
        return {
            .surface = with<&metal_surface_properties::roughness,
                &metal_surface_properties::anisotropy,
                &metal_surface_properties::haze,
                &metal_surface_properties::haze_spread,
                &metal_surface_properties::haze_crossing>(phase_mixed(a, b, area),
                metal::sqrt(metal::sqrt(power)),
                safe_div(moment, float2(power)),
                haze,
                metal::mix(a.haze_spread, b.haze_spread, hazy),
                metal::mix(a.haze_crossing, b.haze_crossing, hazy)),
            .height = average(mean.height, next.height),
            .slope = average(float2(mean.slope), float2(next.slope)),
            .slope_variance = average(mean.slope_variance, next.slope_variance) + base.x,
            .coat_height = average(mean.coat_height, next.coat_height),
            .coat_slope = average(float2(mean.coat_slope), float2(next.coat_slope)),
            .coat_slope_variance = average(mean.coat_slope_variance, next.coat_slope_variance) + coat.x,
            .pores = average(mean.pores, next.pores),
            .moisture = average(mean.moisture, next.moisture),
            .oxide = average(mean.oxide, next.oxide),
            .deposit = average(mean.deposit, next.deposit),
            .wear = average(mean.wear, next.wear),
            .edge_distance = average(mean.edge_distance, next.edge_distance),
            .worn = average(mean.worn, next.worn),
            .coverage = covered,
            .sky = average(float3(mean.sky), float3(next.sky)),
            .visibility = average(mean.visibility, next.visibility),
            .convexity = average(float2(mean.convexity), float2(next.convexity)),
            .loose = average(mean.loose, next.loose),
            .water = average(mean.water, next.water),
            .element = identity.element,
            .constituent = identity.constituent,
            .region = identity.region,
            .runoff = average(float2(mean.runoff), float2(next.runoff)),
            .washed = average(mean.washed, next.washed),
            .part = identity.part,
            .glint_density = density,
            .glint_roughness = metal::sqrt(safe_div(average(glints(mean), glints(next)), density)),
            .spread_slope = average(float2(mean.spread_slope), float2(next.spread_slope)),
            .slope_covariance = average(float2(mean.slope_covariance), float2(next.slope_covariance)) + base.yz,
            .coat_slope_covariance = average(float2(mean.coat_slope_covariance), float2(next.coat_slope_covariance)) + coat.yz,
        };
    };
    return {mean.coverage == 0.0F ? next : (retained > 0.0F) == (visible > 0.0F) ? together() : alone(), metal::max(held.largest, visible)};
}

auto coverage_at(metal::texture2d<float, metal::access::read> positions, const constant Material_region& region, const uint2 local) -> float {
    return metal::is_null_texture(positions) ? 1.0F : positions.read(uint2(region.continued.x, region.continued.y) + local).a;
}

auto write_rows(metal::texture2d_array<float, metal::access::write> rows, const constant Material_region& region, const Bake_pixel texel, const thread material_texel& held) -> void {
    each_row(held, [&](const uint row, const float4 value) {
        (region.rows >> row & 1U) != 0U ? rows.write(value, texel.stored, material_row_slice(region.rows, row)) : void();
        return 0;
    });
}

auto encode_channels(const float4 value, const constant Material_region& region, const float4) -> float4 {
    return metal::select(float4(0.0F, 0.0F, 0.0F, 1.0F), value * region.scale + region.bias, uint4(0U, 1U, 2U, 3U) < region.lanes);
}

auto encode_channels(const float4 value, const constant Material_region& region, const uint4) -> uint4 {
    const uint4 counts = uint4(metal::clamp(encode_channels(value, region, float4(0.0F)), 0.0F, 0x1.FFFFFEp+31F));
    return region.property == material_property_element ? uint4(counts.x | (counts.y << 16U), 0U, 0U, 1U) : counts;
}

auto encode_channels(const float4 value, const constant Material_region& region, const int4) -> int4 {
    const int4 counts = int4(metal::clamp(encode_channels(value, region, float4(0.0F)), -0x1p+31F, 0x1.FFFFFEp+30F));
    return region.property == material_property_element ? as_type<int4>(encode_channels(value, region, uint4(0U))) : counts;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SURFACE]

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
    const auto flat = [&] {
        const uint2 pixel = stock_pixel(region, texel.pixel, uint2(region.cut.x, region.cut.y) != 0U);
        return planar(float3(shading::sample_position(pixel) * placement.texel, 0.0F), placement.texel);
    };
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

[[kernel]] void material_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    metal::texture2d<float, metal::access::read> mesh [[texture(2)]],
    constant Relief_exposure& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float4 sky = sky_exposure(heights, domain, settings, pixel);
    output.write(float4(sky.xyz, sky.w * mesh.read(pixel).z), pixel);
}

[[kernel]] void material_curvature(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    metal::texture2d<float, metal::access::read> mesh [[texture(2)]],
    constant Relief_curvature& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const auto [convexity, axis] = principal_curvature(relief_dual(heights, domain, shading::sample_position(pixel), settings.radius), domain.texel_size);
    output.write(float4(combine_curvatures(convexity, mesh.read(pixel).xy), axis), pixel);
}

[[kernel]] void material_surrounded(metal::texture2d<float, metal::access::sample> sky [[texture(0)]],
    metal::texture2d<float, metal::access::read> curvature [[texture(1)]],
    metal::texture2d<float, metal::access::read> ground [[texture(2)]],
    metal::texture2d<float, metal::access::sample> runoff [[texture(3)]],
    metal::texture2d<uint, metal::access::read> regions [[texture(4)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(5)]],
    metal::texture2d<float, metal::access::read> washed [[texture(6)]],
    metal::texture2d<float, metal::access::read> mesh [[texture(7)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Surface_state* states [[buffer(4)]]) {
    const Bake_pixel texel{region};
    const Surface_state held = before != nullptr ? before[texel.index] : states[texel.index];
    const float2 at = shading::sample_position(texel.pixel);
    const metal::array<Surface_shape, material_shape_scales> stated{{{float2(0.0F), read_or(curvature, texel.pixel, float4(0.0F)).xy}}};
    const bool has_curvature = !metal::is_null_texture(curvature);
    const bool measure_curvature = !has_curvature && region.finest > 0.0F;
    const auto measured = [&] {
        const float2 base = read_or(mesh, texel.pixel, float4(0.0F)).xy;
        return fold(Steps<material_shape_scales>(), stated, [&](const uint scale, metal::array<Surface_shape, material_shape_scales> shapes) {
            const Dual<2> relief = relief_dual(heights, region.domain, at, metal::ldexp(region.finest, int(material_shape_octaves * scale)));
            const float2 convexity = principal_curvature(relief, region.domain.texel_size).convexity;
            shapes[scale] = {safe_div(relief.slope, float2(region.domain.texel_size)), metal::is_null_texture(mesh) ? convexity : combine_curvatures(convexity, base)};
            return shapes;
        });
    };
    const auto incident = metal::is_null_texture(sky) ? float4(held.surroundings.sky, held.surroundings.visibility.value) : sky.read(texel.pixel);
    const auto gradient_at = [&](const auto image, const float2 scale) {
        const auto sample = [&](const float2 step) { return domain_sample(image, region.domain, (at + step) * scale, 0.0F); };
        const auto change = [&](const float2 step) { return 0.5F * (sample(step) - sample(-step)); };
        return metal::transpose(metal::float2x4(change(float2(1.0F, 0.0F)), change(float2(0.0F, 1.0F))));
    };
    const auto flowing = [&] {
        const float2 scale = float2(texture_extent(runoff)) / float2(extent_of(region));
        const float2 flow = domain_sample(runoff, region.domain, at * scale, 0.0F).xy;
        const auto rates = gradient_at(runoff, scale);
        return metal::array<Differential, 2>{{Dual<2>(flow.x, rates[0]), Dual<2>(flow.y, rates[1])}};
    };
    const auto surrounded = [&](const Dual<2> loose, const Dual<2> water, const Dual<2> worn) -> Surface_surroundings {
        return {
            .sky = incident.xyz,
            .visibility = metal::is_null_texture(sky) ? held.surroundings.visibility : Differential(Dual<2>(incident.w, gradient_at(sky, float2(1.0F))[3])),
            .shapes = has_curvature       ? stated
                      : measure_curvature ? measured()
                                          : held.surroundings.shapes,
            .finest = has_curvature       ? 0.0F
                      : measure_curvature ? region.finest
                                          : held.surroundings.finest,
            .runoff = metal::is_null_texture(runoff) ? held.surroundings.runoff : flowing(),
            .loose = loose,
            .water = water,
            .worn = worn,
            .washed = read_or(washed, texel.pixel, float4(held.surroundings.washed))[region.lane & 3U],
            .region = read_or(regions, texel.pixel, uint4(held.surroundings.region)).x
        };
    };
    const auto weathered = [&] {
        const auto levels = image_duals(ground, region.domain, at);
        return surrounded(max(levels[1], 0.0F), max(levels[2], 0.0F), max(image_duals(heights, region.domain, at)[0] - levels[0], 0.0F));
    };
    const bool has_erosion = !metal::is_null_texture(ground);
    const Surface_surroundings found = has_erosion ? weathered() : surrounded(held.surroundings.loose, held.surroundings.water, held.surroundings.worn);
    states[texel.index] = held.with<&Surface_state::surroundings>(found).raised(has_erosion ? -found.worn : Dual<2>());
}

// --- [TILES]

[[kernel]] void material_closed(
    const device float* cuts [[buffer(0)]], constant Material_region& region [[buffer(2)]], device Surface_state* own [[buffer(4)]], const device Surface_state* continuation [[buffer(5)]]) {
    const Bake_pixel texel{region};
    const float across = float(seam_coordinates(region, texel.pixel).x) + 0.5F;
    const float remaining = float(seam_coordinates(region, extent_of(region)).x) - across;
    const bool first = across < 0.5F * region.feather;
    const bool last = remaining < 0.5F * region.feather;
    const Dual<2> offset = Dual<2>::variable(first ? across : -remaining, int(region.axis));
    const Dual<2> share = first || last ? 0.5F - offset * (1.0F / region.feather) : seam_weight(cuts, region, texel.pixel);
    const auto mixed = [&]() __attribute__((always_inline)) {
        const Surface_state a = continuation[texel.index];
        const Surface_state b = own[texel.index];
        const Surface_state combined = blended(a, b, share);
        const auto boundary = [&]() __attribute__((always_inline)) {
            const auto turn = Dual<2>::diagonal(1.0F - 2.0F * offset.slope);
            const auto& near = first ? a : b;
            const auto& far = first ? b : a;
            const Dual<2> weight = first ? share : 1.0F - share;
            const auto relief = [&](const Dual<2>& here, const Dual<2>& there) __attribute__((always_inline)) {
                const float step = here.value - there.value;
                const float direction = metal::sign(step);
                const Dual<2> span = offset * (2.0F * direction);
                const Dual<2> from(here.slope[region.axis], here.curvature[int(region.axis)]);
                const Dual<2> to(there.slope[region.axis], there.curvature[int(region.axis)] * turn);
                const Dual<2> rise = max(0.0F, max(from * span, to * span));
                return rise.value >= metal::abs(step) ? here : mix(here, there.pulled_back(turn) + rise * direction, weight);
            };
            return combined.with<&Surface_state::height, &Surface_state::coat>(relief(near.height, far.height), relief(near.coat, far.coat));
        };
        return first || last ? boundary() : combined;
    };
    const auto continued = [&]() -> Surface_state { return share.value > 0.0F ? mixed() : continuation[texel.index]; };
    share.value < 1.0F ? void(own[texel.index] = continued()) : void();
}

[[kernel]] void material_difference(
    constant Material_region& region [[buffer(2)]], const device Surface_state* own [[buffer(3)]], const device Surface_state* continuation [[buffer(4)]], device float* costs [[buffer(5)]]) {
    const Bake_pixel texel{region};
    const uint2 place = seam_coordinates(region, texel.pixel);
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

// --- [EXPORT]

[[kernel]] void material_rows_compared(device material_survey& survey [[buffer(0)]], constant Material_region& region [[buffer(2)]], const device Surface_state* state [[buffer(3)]]) {
    const Bake_pixel texel{region};
    const material_texel held = texel_of(state[texel.index], 1.0F);
    const material_texel reference = region.first.x == 0U && region.first.y == 0U ? texel_of(state[0], 1.0F) : survey.texel;
    const uint differs = each_row(held, [&](const uint row, const float4 value) { return uint(metal::any(value != reinterpret_cast<const thread float4*>(&reference)[row])) << row; });
    const uint varying = metal::simd_or(differs & region.rows);
    metal::all(texel.pixel == 0U) ? void(survey.texel = held) : void();
    varying != 0U && metal::simd_is_first() ? void(metal::atomic_fetch_or_explicit(reinterpret_cast<device metal::atomic_uint*>(&survey.varying), varying, metal::memory_order_relaxed)) : void();
}

[[kernel]] void material_rows(metal::texture2d_array<float, metal::access::write> rows [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]]) {
    const Bake_pixel texel{region};
    const float coverage = coverage_at(positions, region, texel.pixel - uint2(region.first.x, region.first.y));
    const material_texel held = coverage > 0.0F ? texel_of(state[texel.index], coverage) : material_texel{};
    write_rows(rows, region, texel, held);
}

[[kernel]] void material_reduce(metal::texture2d_array<float, metal::access::write> rows [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* state [[buffer(3)]],
    device Material_area* partials [[buffer(4)]]) {
    const Bake_pixel texel{region};
    const uint factor = region.words;
    const uint samples = factor * factor;
    const uint remaining = samples - region.word;
    const uint2 output = texel.pixel - uint2(region.first.x, region.first.y);
    const uint slot = output.y * (region.stride / factor) + output.x;
    const Material_area previous = partials != nullptr && region.word != 0U ? partials[slot] : Material_area{};
    const auto area = fold(Steps<material_reduction_texels>(remaining), previous, [&](const uint offset, const Material_area& held) __attribute__((always_inline)) {
        const uint child = region.word + offset;
        const uint2 local = output * factor + uint2(child % factor, child / factor);
        const float coverage = coverage_at(positions, region, local);
        return coverage > 0.0F ? adding(held, texel_of(state[local.y * region.stride + local.x], coverage)) : held;
    });
    remaining > material_reduction_texels ? void(partials[slot] = area) : write_rows(rows, region, texel, with<&material_texel::coverage>(area.mean, area.mean.coverage / float(samples)));
}

template <typename Channel>
[[kernel]] void material_export(
    metal::texture2d<Channel, metal::access::write> output [[texture(0)]], metal::texture2d_array<float, metal::access::read> rows [[texture(1)]], constant Material_region& region [[buffer(2)]]) {
    const Bake_pixel texel{region};
    const float4 value = property_value([&](const uint row) { return rows.read(texel.stored, material_row_slice(region.rows, row)); }, region.property);
    output.write(encode_channels(value, region, metal::vec<Channel, 4>(0)), texel.pixel);
}

INSTANTIATE_KERNEL("material_export", material_export, float);
INSTANTIATE_KERNEL("material_export_integer", material_export, int);
INSTANTIATE_KERNEL("material_export_counts", material_export, uint);
