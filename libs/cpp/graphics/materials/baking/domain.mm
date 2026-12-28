#include "domain.hpp"

#include <simd/simd.h>

#include <bit>
#include <cmath>
#include <functional>
#include <map>
#include <ranges>
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "delivery.h"
#include "graphics/materials/layouts/drawn.h"
#include "graphics/materials/layouts/unit_list.h"
#include "graphics/materials/library.hpp"
#include "graphics/vector/paths.h"
#include "steps.hpp"

using graphics::scheduling::Range;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto texels_per_region = 16UZ;
constexpr Relief_relaxation usual_relaxation{.relaxation = 0.8F, .passes = 8U};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

auto remainder_of(std::int64_t value, std::int64_t divisor) -> std::int64_t { return (value % divisor + divisor) % divisor; }

auto segments_of(std::int64_t first, std::int64_t size, std::int64_t length, std::int64_t step) -> std::vector<std::pair<std::int64_t, std::int64_t>> {
    const auto start = floor_of(first, length);
    return std::views::indices(static_cast<std::size_t>((first + size - start + length - 1) / length))
           | std::views::transform([=](std::size_t repeat) {
                 const auto near = std::max(first, start + static_cast<std::int64_t>(repeat) * length);
                 const auto far = std::min(first + size, start + (static_cast<std::int64_t>(repeat) + 1) * length);
                 return std::views::indices(static_cast<std::size_t>((far - near + step - 1) / step)) | std::views::transform([=](std::size_t index) {
                     const auto from = near + static_cast<std::int64_t>(index) * step;
                     return std::pair{from, std::min(step, far - from)};
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

// --- [START]

auto map_mask(Recorder& recorder, const material_outline& outline) -> Placement_maps {
    const auto raster = recorder.domain.raster;
    const auto level = outline.level > 0.0F ? outline.level : 0.5F;
    const auto& bounds = recorder.domain.bounds;
    const MTLTextureSwizzleChannels channels{.red = static_cast<MTLTextureSwizzle>(MTLTextureSwizzleRed + outline.channel)};
    const id<MTLTexture> mask = recorder.storing.kept([&] { return scheduling::required(levels_of(borrowed(outline.mask), 0U, 1U, channels), "the mask has no view of its channel"); });
    const id<MTLBuffer> _Nullable continuations = recorder.domain.continuations;
    const imaging_outline drawn{.domain = recorder.domain.relief, .boundary = {.level = level}, .continuations = recorder.domain.continued()};
    const auto edges = recorder.run<imaging_outline_plan>(drawn,
        raster,
        {{imaging_outline_role_mask, mask},
            {imaging_outline_role_coverage, borrowed(bounds.positions)},
            {imaging_outline_role_charts, borrowed(bounds.charts)},
            {imaging_outline_role_continuations, continuations}},
        {{imaging_outline_role_distance, nil}});
    const auto search = region_search(recorder.domain, {.low = level, .high = INFINITY, .diagonal = outline.diagonal, .capacity = outline.capacity});
    const auto found = recorder.run<imaging_regions_plan>(search,
        raster,
        {{imaging_region_role_values, mask},
            {imaging_region_role_charts, borrowed(bounds.charts)},
            {imaging_region_role_positions, borrowed(bounds.positions)},
            {imaging_region_role_continuations, continuations}},
        {{imaging_region_role_numbers, nil}, {imaging_region_role_regions, nil}});
    const id<MTLBuffer> regions = found.buffer(imaging_region_role_regions);
    const auto capacity = regions.length / sizeof(Region);
    const id<MTLBuffer> rows = recorder.storing.room<material_set_unit>(capacity);
    recorder.dispatch("material_region_units", MTLSizeMake(capacity, 1U, 1U), {}, {{.slot = 0U, .value = Range{.buffer = regions}}, {.slot = 3U, .value = Range{.buffer = rows}}});
    return {
        .distances = edges.texture(imaging_outline_role_distance),
        .units = found.texture(imaging_region_role_numbers),
        .rows = rows,
        .stock = recorder.storing.copy(std::span{&outline.stock, 1UZ}),
    };
}

auto heights_from(Recorder& recorder, id<MTLTexture> normals, const Relief_relaxation& relaxation) -> id<MTLTexture> {
    const auto& [texel, across, down] = recorder.domain.relief;
    const simd_float2 extent{static_cast<float>(normals.width), static_cast<float>(normals.height)};
    const imaging_relief asked{.domain = {.texel_size = recorder.domain.size() / extent, .across = across, .down = down}, .relaxation = relaxation};
    return recorder.run<imaging_relief_plan>(asked, MTLSizeMake(normals.width, normals.height, 1U), {{imaging_relief_role_normals, normals}}, {{imaging_relief_role_heights, nil}})
        .texture(imaging_relief_role_heights);
}

// --- [SUPPLIES]

#define KNOWN_ROW(name, ...) property == material_property_##name ||
#define UNKNOWN_ROW(...)

auto can_start(material_property property) -> bool {
    constexpr std::array measured{material_property_sky, material_property_visibility, material_property_convexity, material_property_coat_height};
    return MATERIAL_SURFACE(KNOWN_ROW) MATERIAL_PROPERTIES(KNOWN_ROW, KNOWN_ROW, UNKNOWN_ROW) std::ranges::contains(measured, property);
}

auto holds(const material_supply& supply, material_property property) -> bool { return std::ranges::contains(lanes_of(supply.lanes, supply.lane_count, 1U), property, &material_lane::property); }

auto is_whole(const material_supply& supply) -> bool { return holds(supply, material_property_region) || holds(supply, material_property_geometry_normal); }

auto rows_of(const material_supply& supply) -> std::vector<Material_supply> {
    const auto unformed = std::bit_cast<std::array<float, material_texel_lanes>>(material_texel_unformed());
    const auto handle = std::bit_cast<std::uint64_t>(borrowed(supply.texture).gpuResourceID);
    std::map<material_property, Material_supply> rows{};
    std::ranges::for_each(std::views::enumerate(lanes_of(supply.lanes, supply.lane_count, material_property_lanes(std::span{supply.lanes}.front().property))), [&](const auto& entry) {
        const auto& [channel, lane] = entry;
        const auto [place, fresh] = rows.try_emplace(
            lane.property, Material_supply{.map = {.handle = handle}, .property = lane.property, .finished = supply.basis == material_supply_basis_finished ? 1U : 0U, .radius = supply.radius});
        auto& row = place->second;
        std::ranges::copy(std::span{unformed}.subspan(lane.property, fresh ? material_property_lanes(lane.property) : 0U), std::span{row.bias}.begin());
        const bool ranged = std::is_neq(lane.least <=> lane.most);
        std::span{row.scale}[lane.lane] = ranged ? lane.most - lane.least : 1.0F;
        std::span{row.bias}[lane.lane] = ranged ? lane.least : 0.0F;
        row.channels |= static_cast<std::uint32_t>(channel) << (8U * lane.lane);
    });
    return rows | std::views::values | std::ranges::to<std::vector>();
}

}

// --- [WINDOWS]

auto floor_of(std::int64_t value, std::int64_t step) -> std::int64_t { return value - remainder_of(value, step); }

auto tiles_in(const Window& window, Texels extent, std::int64_t step) -> std::vector<Tile> {
    const auto columns = segments_of(window.first.x, window.size.x, extent.x, step);
    const auto rows = segments_of(window.first.y, window.size.y, extent.y, step);
    return std::views::indices(columns.size() * rows.size()) | std::views::transform([&](std::size_t index) {
        const auto [left, width] = columns[index % columns.size()];
        const auto [top, height] = rows[index / columns.size()];
        return Tile{
            .first = {.x = static_cast<std::uint32_t>(remainder_of(left, extent.x)), .y = static_cast<std::uint32_t>(remainder_of(top, extent.y))},
            .width = static_cast<std::uint32_t>(width),
            .height = static_cast<std::uint32_t>(height),
            .lattice = {.x = left, .y = top}
        };
    }) | std::ranges::to<std::vector>();
}

auto parts_of(const Window& window, Texels side) -> std::vector<Window> {
    const auto columns = segments_of(0, window.size.x, window.size.x, side.x);
    const auto rows = segments_of(0, window.size.y, window.size.y, side.y);
    return std::views::indices(columns.size() * rows.size()) | std::views::transform([&](std::size_t index) {
        const auto [left, width] = columns[index % columns.size()];
        const auto [top, height] = rows[index / columns.size()];
        return Window{.first = window.first + Texels{.x = left, .y = top}, .size = {.x = width, .y = height}};
    }) | std::ranges::to<std::vector>();
}

// --- [DOMAIN]

auto Domain::hold(scheduling::Storing& storing) -> void {
    const auto rows = data::outcomes::borrowed(std::exchange(bounds.continuations, nullptr), bounds.continuation_count);
    continuations = rows.empty() ? continuations : storing.copy(rows);
}

auto Domain::at_pitch(float pitch) const -> Domain {
    const auto whole = size();
    const auto texels = [=](float length) { return std::max(1U, static_cast<std::uint32_t>(std::ceil(length / pitch - 1.0e-3F))); };
    auto over = bounds;
    over.width = texels(whole.x);
    over.height = texels(whole.y);
    const simd_float2 step = whole / simd_float2{static_cast<float>(over.width), static_cast<float>(over.height)};
    over.placement.texel = simd_reduce_max(step);
    return {.bounds = over, .owner = owner, .relief = {.texel_size = step, .across = bounds.across, .down = bounds.down}};
}

auto Domain::over(const Window& window) const -> Relief_domain {
    const auto wrap = [&](int axis, metal_wrap_mode_code stated) { return window.spans(axis, extent) || stated != metal_wrap_mode_code_periodic ? stated : metal_wrap_mode_code_clamp; };
    return {.texel_size = relief.texel_size, .across = wrap(0, relief.across), .down = wrap(1, relief.down)};
}

auto Domain::origin_of(const Window& window) const -> metal_grid_origin {
    return {.x = static_cast<std::uint32_t>(remainder_of(window.first.x, extent.x)), .y = static_cast<std::uint32_t>(remainder_of(window.first.y, extent.y))};
}

auto Domain::interior(const Window& over, const Window& need) const -> Interior {
    const auto axis = [&](int at) {
        const bool whole = over.spans(at, extent);
        return std::pair{static_cast<std::size_t>(whole ? 0 : need.first[at] - over.first[at]), static_cast<std::size_t>(whole ? extent[at] : need.size[at])};
    };
    const auto [left, width] = axis(0);
    const auto [top, height] = axis(1);
    return {.origin = MTLSizeMake(left, top, 0U), .grid = MTLSizeMake(width, height, 1U)};
}

auto Domain::region(const Tile& tile, std::uint32_t stride, metal_grid_origin continued) const -> Material_region {
    const auto& place = bounds.placement;
    const auto& turn = place.turn;
    return {
        .turn = simd_length_squared(simd_float4{turn.x, turn.y, turn.z, turn.w}) > 0.0F ? turn : metal_packed_quaternion{0.0F, 0.0F, 0.0F, 1.0F},
        .origin = place.origin,
        .domain = relief,
        .extent = {.x = bounds.width, .y = bounds.height},
        .first = tile.first,
        .continued = continued,
        .stride = stride,
        .stretch = bounds.stretch,
        .slot = bounds.slot,
        .object = owner.object,
        .instance = owner.instance,
        .face = owner.face,
        .mapped = tile.first,
        .measured = relief,
    };
}

// --- [START]

auto lanes_of(std::span<const material_lane> lanes, std::uint32_t count, std::uint32_t whole) -> std::vector<material_lane> {
    const auto& first = lanes.front();
    return count > 0U ? lanes.first(count) | std::ranges::to<std::vector>() : std::views::indices(whole) | std::views::transform([&](std::uint32_t lane) {
        return material_lane{.property = first.property, .lane = lane, .least = first.least, .most = first.most};
    }) | std::ranges::to<std::vector>();
}

auto states_supply(const Library& library, const material_supply& supply) -> bool {
    const auto held = supply.lane_count <= material_plane_lanes ? lanes_of(supply.lanes, supply.lane_count, 1U) : std::vector<material_lane>{};
    const auto states = [&](const material_lane& lane) { return can_start(lane.property) && states_lane(library, lane); };
    const auto as_stored = [&](const auto& entry) {
        const auto& [channel, lane] = entry;
        return lane.property == held.front().property && std::cmp_equal(lane.lane, channel) && std::is_eq(lane.least <=> lane.most);
    };
    return !held.empty() && std::isfinite(supply.radius) && supply.radius >= 0.0F
           && library.accepts(borrowed(supply.texture), MTLTextureUsageShaderRead, holds(supply, material_property_region) ? MTLDataTypeUInt : MTLDataTypeFloat)
           && (is_whole(supply) ? std::ranges::all_of(std::views::enumerate(held), as_stored) : std::ranges::all_of(held, states));
}

Environment::Environment(const material_environment& stated)
    : supplies{std::from_range, data::outcomes::borrowed(stated.supplies, stated.supply_count)},
      relaxation{data::outcomes::borrowed(stated.passes.relaxation)},
      exposure{data::outcomes::borrowed(stated.passes.exposure)},
      weathering{data::outcomes::borrowed(stated.passes.weathering)},
      wash{data::outcomes::borrowed(stated.passes.wash)},
      grouping{data::outcomes::borrowed(stated.passes.grouping)},
      outline{data::outcomes::borrowed(stated.passes.outline)},
      ground{borrowed(stated.passes.ground)},
      runoff{borrowed(stated.passes.runoff)},
      rainfall{borrowed(stated.passes.rainfall)},
      hardness{borrowed(stated.passes.hardness)},
      finest{stated.passes.finest} {
    std::ranges::stable_sort(supplies, {}, &material_supply::radius);
}

auto Environment::supplied(material_property property) const -> id<MTLTexture> _Nullable {
    const auto found = std::ranges::find_if(supplies, [=](const material_supply& supply) { return holds(supply, property); });
    return found != supplies.end() ? borrowed(found->texture) : nil;
}

auto Environment::finishes(material_property property) const -> bool {
    return std::ranges::any_of(supplies, [=](const material_supply& supply) { return supply.basis == material_supply_basis_finished && holds(supply, property); });
}

auto Environment::maps() const -> std::vector<id<MTLTexture>> {
    auto held = supplies | std::views::transform([](const material_supply& supply) static { return borrowed(supply.texture); }) | std::ranges::to<std::vector<id<MTLTexture>>>();
    held.append_range(std::array{ground, runoff, rainfall, hardness} | std::views::filter([](id<MTLTexture> _Nullable map) static { return map != nil; }));
    return held;
}

auto Environment::supply(scheduling::Pass pass) const -> scheduling::Pass {
    auto rows = supplies | std::views::filter(std::not_fn(is_whole)) | std::views::transform(rows_of) | std::views::join | std::ranges::to<std::vector>();
    std::ranges::stable_sort(rows, {}, &Material_supply::property);
    std::ranges::for_each(data::outcomes::borrowed(rows.empty() ? nullptr : &rows), [&](const std::vector<Material_supply>& known) {
        pass.kernel.constants.push_back({.index = material_supplies_constant, .value = static_cast<std::uint32_t>(known.size()), .type = scheduling_constant_type_uint});
        pass.arguments.push_back({.slot = material_supplies_buffer, .value = std::as_bytes(std::span{known}) | std::ranges::to<std::vector>()});
        pass.reached.append_range(maps());
    });
    return pass;
}

auto Environment::hold(scheduling::Storing& storing) -> void {
    std::ranges::for_each(data::outcomes::borrowed(outline ? std::exchange(outline->drawing, nullptr) : nullptr), [&](const material_drawing& drawing) {
        const auto count = drawing.paths->path_count;
        std::vector<vector_area> areas(count);
        scheduling_refusal refusal{};
        const auto size = vector_paths_areas(drawing.paths, drawing.rule, drawing.flatness, areas.data(), nullptr, 0U, &refusal);
        storing.outcome = storing.outcome.and_then([&] { return size > 0U ? std::expected<void, scheduling::Failure>{} : std::expected<void, scheduling::Failure>{scheduling::refused(refusal)}; });
        outlines = storing.room<std::byte>(size, MTLResourceStorageModeShared);
        vector_paths_areas(drawing.paths, drawing.rule, drawing.flatness, nullptr, outlines.contents, outlines != nil ? size : 0U, nullptr);
        const auto stated = data::outcomes::borrowed(drawing.units, count);
        units = storing.copy(std::views::indices(count) | std::views::transform([&](std::size_t path) {
            const auto& area = areas[path];
            auto unit = stated.empty() ? material_set_unit{.element = static_cast<std::uint32_t>(path) + 1U} : stated[path];
            const bool sized = unit.size.x > 0.0F && unit.size.y > 0.0F;
            unit.middle = sized ? unit.middle : area.middle;
            unit.along = sized ? unit.along : area.along;
            unit.size = sized ? unit.size : area.size;
            return unit;
        }) | std::ranges::to<std::vector>());
    });
}

auto place(Recorder& recorder, const Environment& environment) -> Placement_maps {
    const auto drawn = [&](const material_outline& outline) {
        return environment.outlines == nil ? map_mask(recorder, outline)
                                           : Placement_maps{.rows = environment.units, .stock = recorder.storing.copy(std::span{&outline.stock, 1UZ}), .outlines = environment.outlines};
    };
    auto maps = environment.outline.transform(drawn).value_or(Placement_maps{});
    const auto normals = environment.normals();
    maps.relief = normals != nil ? heights_from(recorder, normals, environment.relaxation.value_or(usual_relaxation)) : environment.raised;
    return maps;
}

auto placement_bytes(const Domain& domain, const Environment& environment) -> Held_bytes {
    constexpr auto pyramid_share = 4.0 / 3.0;
    constexpr auto drawn = sizeof(simd_float4) + sizeof(simd_uint4);
    constexpr auto integrating = pyramid_share * (sizeof(simd_float2) + sizeof(float)) + sizeof(float);
    constexpr auto labeling = 5.0 * sizeof(std::uint32_t);
    const auto texels = domain.all().texels();
    const bool pictured = environment.outline && environment.outlines == nil;
    const bool raised = environment.normals() != nil;
    return {
        .kept = texels * ((pictured ? drawn + region_bytes() : 0.0) + (raised ? sizeof(float) : 0.0)) + static_cast<double>(environment.outlines.length + environment.units.length),
        .working = texels * std::max(pictured ? labeling + domain.nearest_bytes() : 0.0, raised ? integrating : 0.0)
    };
}

// --- [REGIONS]

auto region_search(const Domain& domain, Region_rule rule) -> imaging_region_search {
    rule.step = rule.step > 0.0F ? rule.step : INFINITY;
    rule.capacity = rule.capacity > 0U ? std::min(rule.capacity, domain.bounds.width * domain.bounds.height) + 1U : 0U;
    return {.domain = domain.relief, .rule = rule, .stock = {}, .continuations = domain.continued()};
}

auto region_bytes() -> double { return static_cast<double>(sizeof(Region_piece) + sizeof(Region)) / static_cast<double>(texels_per_region); }

}
