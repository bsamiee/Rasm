#include "domain.hxx"

#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <format>
#include <functional>
#include <initializer_list>
#include <map>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "delivery.h"
#include "graphics/materials/layouts/drawn.h"
#include "graphics/materials/layouts/unit_list.h"
#include "graphics/materials/library.hxx"
#include "graphics/materials/sampling/pages.h"
#include "graphics/vector/paths.h"
#include "steps.hxx"

using graphics::scheduling::Range;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto usual_cycles = 2U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Segment {
    std::int64_t first;
    std::int64_t size;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

auto remainder_of(std::int64_t value, std::int64_t divisor) -> std::int64_t { return (value % divisor + divisor) % divisor; }

auto segments_of(std::int64_t first, std::int64_t size, std::int64_t length, std::int64_t step) -> std::vector<Segment> {
    const auto start = floor_of(first, length);
    return std::views::indices(static_cast<std::size_t>((first + size - start + length - 1) / length))
           | std::views::transform([=](std::size_t repeat) {
                 const auto near = std::max(first, start + static_cast<std::int64_t>(repeat) * length);
                 const auto far = std::min(first + size, start + (static_cast<std::int64_t>(repeat) + 1) * length);
                 return std::views::indices(static_cast<std::size_t>((far - near + step - 1) / step)) | std::views::transform([=](std::size_t index) {
                     const auto from = near + static_cast<std::int64_t>(index) * step;
                     return Segment{.first = from, .size = std::min(step, far - from)};
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto blocks_in(const Window& window, Texels extent, Texels step) -> std::vector<Window> {
    const auto columns = segments_of(window.first.x, window.size.x, extent.x, step.x);
    const auto rows = segments_of(window.first.y, window.size.y, extent.y, step.y);
    return std::views::indices(columns.size() * rows.size()) | std::views::transform([&](std::size_t index) {
        const auto [left, width] = columns[index % columns.size()];
        const auto [top, height] = rows[index / columns.size()];
        return Window{.first = {.x = left, .y = top}, .size = {.x = width, .y = height}};
    }) | std::ranges::to<std::vector>();
}

// --- [START]

auto units_of(const Domain& domain, const material_outline& outline) -> imaging_region_search {
    return region_search(domain, {.low = outline.level > 0.0F ? outline.level : 0.5F, .high = INFINITY, .diagonal = outline.diagonal, .capacity = outline.capacity});
}

auto map_mask(Recorder& recorder, const Domain& domain, const material_outline& outline) -> Placement_maps {
    const MTLTextureSwizzleChannels channels{.red = static_cast<MTLTextureSwizzle>(MTLTextureSwizzleRed + outline.channel)};
    const id<MTLTexture> mask = recorder.storing.kept([&] { return scheduling::required(levels_of(id<MTLTexture>{outline.mask}, 0U, 1U, channels), "the mask has no view of its channel"); });
    auto covered = domain.mesh(imaging_region_role_positions, imaging_region_role_charts, imaging_region_role_continuations);
    covered.emplace(imaging_region_role_values, mask);
    const auto found =
        recorder.run<imaging_regions_plan>(units_of(domain, outline), domain.extent.grid(), covered, {imaging_region_role_numbers, imaging_region_role_regions, imaging_region_role_distances});
    const id<MTLBuffer> regions = found.buffer(imaging_region_role_regions);
    const auto capacity = regions.length / sizeof(imaging_region);
    const id<MTLBuffer> rows = recorder.storing.room<material_set_unit>(capacity);
    const bool rolled = domain.bounds.positions != nullptr;
    recorder.enqueue(
        {.kernel = {.name = "material_region_units"},
            .grid = MTLSizeMake(capacity, 1U, 1U),
            .arguments = {{.slot = 0U, .value = Range{.buffer = regions}}, {.slot = 1U, .value = scheduling::bytes(rolled ? 1U : 0U)}, {.slot = 3U, .value = Range{.buffer = rows}}}});
    return {
        .distances = found.texture(imaging_region_role_distances),
        .units = found.texture(imaging_region_role_numbers),
        .rows = rows,
        .regions = rolled ? regions : nil,
        .stock = recorder.storing.copy(std::span{&outline.stock, 1UZ}),
    };
}

auto same_raster(const Domain& domain, id<MTLTexture> normals) -> bool {
    return normals.width == static_cast<NSUInteger>(domain.extent.x) && normals.height == static_cast<NSUInteger>(domain.extent.y);
}

auto rising(const Domain& domain, id<MTLTexture> normals, const Environment& environment) -> imaging_relief {
    const simd_float2 extent{static_cast<float>(normals.width), static_cast<float>(normals.height)};
    return {
        .domain = {.texel_size = domain.size() / extent, .across = domain.relief.across, .down = domain.relief.down},
        .cycles = environment.cycles.value_or(usual_cycles),
        .complete = domain.bounds.positions == nullptr ? 1U : 0U,
        .continuations = same_raster(domain, normals) && domain.bounds.charts != nullptr ? domain.continued() : 0U
    };
}

auto shaded_by(const Domain& domain, id<MTLTexture> normals) -> std::map<std::uint32_t, id<MTLResource> _Nullable> {
    const bool alike = same_raster(domain, normals);
    return {
        {imaging_relief_role_normals, normals},
        {imaging_relief_role_mesh_charts, alike ? id<MTLTexture>{domain.bounds.charts} : nil},
        {imaging_relief_role_continuations, alike ? domain.continuations : nil}
    };
}

// --- [SUPPLIES]

auto holds(const material_supply& supply, material_property property) -> bool { return std::ranges::contains(lanes_of(supply.lanes, supply.lane_count, 1U), property, &material_lane::property); }

auto lay_lane(material_supply_row& row, std::uint32_t place, std::uint32_t channel, const material_lane& lane) -> void {
    const bool ranged = std::is_neq(lane.least <=> lane.most);
    std::span{row.scale}[place] = ranged ? lane.most - lane.least : 1.0F;
    std::span{row.bias}[place] = ranged ? lane.least : 0.0F;
    row.channels |= channel << (4U * place);
}

auto rows_of(const material_supply& supply, id<MTLTexture> _Nullable relief) -> std::vector<material_supply_row> {
    const auto unformed = std::bit_cast<std::array<float, material_texel_lanes>>(material_texel_unformed());
    const auto first = std::span{supply.lanes}.front().property;
    const bool normals = first == material_property_geometry_normal;
    const auto stated = normals ? std::vector{material_lane{.property = material_property_height}}
                                : lanes_of(supply.lanes, supply.lane_count, material_property_is_identity(first) ? 1U : material_property_lanes(first));
    const id<MTLTexture> map = normals ? relief : id<MTLTexture>{supply.texture};
    const auto handle = map != nil ? std::bit_cast<std::uint64_t>(map.gpuResourceID) : 0U;
    const bool names = material_property_is_identity(first);
    const material_supply_row bare{
        .map = {.handle = names ? 0U : handle}, .names = {.handle = names ? handle : 0U}, .finished = supply.basis == material_supply_basis_finished ? 1U : 0U, .radius = supply.radius
    };
    const auto lanes = std::views::enumerate(stated);
    const auto covers = [](const auto& entry) static { return std::get<1>(entry).property == material_property_coverage; };
    std::map<material_property, material_supply_row> rows{};
    std::ranges::for_each(lanes | std::views::filter(std::not_fn(covers)), [&](const auto& entry) {
        const auto& [channel, lane] = entry;
        const auto [place, fresh] = rows.try_emplace(lane.property, bare);
        auto& row = place->second;
        row.property = lane.property;
        std::ranges::copy(std::span{unformed}.subspan(lane.property, fresh ? material_property_lanes(lane.property) : 0U), std::span{row.bias}.begin());
        std::span{row.bias}.back() = 1.0F;
        lay_lane(row, lane.lane, static_cast<std::uint32_t>(channel), lane);
    });
    std::ranges::for_each(lanes | std::views::filter(covers), [&](const auto& entry) {
        const auto& [channel, lane] = entry;
        std::ranges::for_each(rows | std::views::values, [&](material_supply_row& row) { lay_lane(row, material_supply_lanes - 1U, static_cast<std::uint32_t>(channel), lane); });
    });
    return rows | std::views::values | std::ranges::to<std::vector>();
}

}

// --- [WINDOWS]

auto Tile::placed(scheduling::Pass pass) const -> scheduling::Pass {
    std::ranges::for_each(data::outcomes::borrowed(points.get()), [&](const Point_list& listed) {
        pass.kernel.constants.push_back({.index = material_points_constant, .value = 1U, .type = scheduling_constant_type_bool});
        pass.arguments.append_range(listed.arguments);
    });
    return pass;
}

auto floor_of(std::int64_t value, std::int64_t step) -> std::int64_t { return value - remainder_of(value, step); }

auto tiles_in(const Window& window, Texels extent, std::int64_t step) -> std::vector<Tile> {
    return blocks_in(window, extent, {.x = step, .y = step}) | std::views::transform([&](const Window& block) {
        const auto wrapped = [&](int axis) { return static_cast<std::uint32_t>(remainder_of(block.first[axis], extent[axis])); };
        return Tile{.first = {.x = wrapped(0), .y = wrapped(1)}, .width = static_cast<std::uint32_t>(block.size.x), .height = static_cast<std::uint32_t>(block.size.y), .lattice = block.first};
    }) | std::ranges::to<std::vector>();
}

auto parts_of(const Window& window, Texels side) -> std::vector<Window> {
    return blocks_in({.size = window.size}, window.size, side)
           | std::views::transform([&](const Window& block) { return Window{.first = window.first + block.first, .size = block.size}; })
           | std::ranges::to<std::vector>();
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
    return {.bounds = over, .owner = owner, .spatial = spatial, .relief = {.texel_size = step, .across = bounds.across, .down = bounds.down}};
}

auto Domain::over(const Window& window) const -> imaging_relief_domain {
    const auto wrap = [&](int axis, shading_texture_wrap stated) { return window.spans(axis, extent) || stated != shading_texture_wrap_periodic ? stated : shading_texture_wrap_clamp; };
    return {.texel_size = relief.texel_size, .across = wrap(0, relief.across), .down = wrap(1, relief.down)};
}

auto Domain::inside(const Window& over, const Window& need) const -> shading_sample_region {
    const auto axis = [&](int at) {
        const bool whole = over.spans(at, extent);
        const auto from = whole ? 0 : need.first[at] - over.first[at];
        return std::pair{static_cast<std::int32_t>(from), static_cast<std::int32_t>(from + (whole ? extent[at] : need.size[at]))};
    };
    const auto [left, right] = axis(0);
    const auto [top, bottom] = axis(1);
    return {.left = left, .top = top, .right = right, .bottom = bottom};
}

auto Domain::mesh(std::uint32_t positions, std::uint32_t charts, std::uint32_t onward) const -> std::map<std::uint32_t, id<MTLResource> _Nullable> {
    return {{positions, id<MTLTexture>{bounds.positions}}, {charts, id<MTLTexture>{bounds.charts}}, {onward, continuations}};
}

auto Domain::region(const Tile& tile, std::uint32_t stride, shading_kernel_origin continued) const -> material_region {
    const auto& place = bounds.placement;
    const auto& turn = place.turn;
    return {
        .turn = simd_length_squared(simd_float4{turn.x, turn.y, turn.z, turn.w}) > 0.0F ? turn : packed_quaternion{0.0F, 0.0F, 0.0F, 1.0F},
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
        .solid = bounds.positions != nullptr ? 1U : 0U,
    };
}

// --- [START]

auto lanes_of(std::span<const material_lane> lanes, std::uint32_t count, std::uint32_t whole) -> std::vector<material_lane> {
    const auto& first = lanes.front();
    return count > 0U ? lanes.first(count) | std::ranges::to<std::vector>() : std::views::indices(whole) | std::views::transform([&](std::uint32_t lane) {
        return material_lane{.property = first.property, .lane = lane, .least = first.least, .most = first.most};
    }) | std::ranges::to<std::vector>();
}

auto states_supply(const Library& library, std::size_t index, const material_supply& supply) -> std::expected<void, scheduling::Failure> {
    const auto held = supply.lane_count <= material_plane_lanes ? lanes_of(supply.lanes, supply.lane_count, 1U) : std::vector<material_lane>{};
    const auto names =
        held | std::views::transform([&](const material_lane& lane) { return library.catalog->name(lane.property); }) | std::views::join_with(std::string_view{", "}) | std::ranges::to<std::string>();
    const auto control = std::format("supplies[{}] ({})", index, names);
    const bool named = std::ranges::any_of(held, material_property_is_identity, &material_lane::property);
    const bool normals = std::ranges::contains(held, material_property_geometry_normal, &material_lane::property);
    const auto stated = [](const material_lane& lane) static {
        return material_property_is_stated(lane.property) || lane.property == material_property_coverage || lane.property == material_property_geometry_normal;
    };
    const auto stored = [&](const auto& entry) {
        const auto& [channel, lane] = entry;
        return std::is_eq(lane.least <=> lane.most)
               && (named ? material_property_is_identity(lane.property) && lane.lane == 0U : lane.property == material_property_geometry_normal && std::cmp_equal(lane.lane, channel));
    };
    const auto says = [](const material_lane& lane) static { return lane.property != material_property_coverage; };
    return scheduling::valid(
        {{.holds = std::ranges::any_of(held, says), .reason = "states up to four channels, one of them more than its coverage", .control = control},
            {.holds = std::ranges::all_of(held, stated), .reason = "holds what a surface works out of its other properties", .control = control},
            {.holds = std::ranges::all_of(held, std::bind_front(states_lane, std::cref(library))), .reason = "names a lane its property does not have, or a range without an end", .control = control},
            {.holds = std::isfinite(supply.radius) && supply.radius >= 0.0F, .reason = "was measured within a radius that is no length", .control = control},
            {.holds = !(named || normals) || std::ranges::all_of(std::views::enumerate(held), stored),
                .reason = "takes a whole normal alone, and names beside other names, as they are stored",
                .control = control},
            {.holds = library.accepts(id<MTLTexture>{supply.texture}, MTLTextureUsageShaderRead, named ? MTLDataTypeUInt : MTLDataTypeFloat),
                .reason = named ? "needs a texture of unsigned numbers this device can read" : "needs a texture of numbers this device can read",
                .control = control}});
}

Environment::Environment(const material_environment& stated)
    : supplies{std::from_range, data::outcomes::borrowed(stated.supplies, stated.supply_count)},
      cycles{data::outcomes::borrowed(stated.passes.cycles)},
      exposure{data::outcomes::borrowed(stated.passes.exposure)},
      weathering{data::outcomes::borrowed(stated.passes.weathering)},
      wash{data::outcomes::borrowed(stated.passes.wash)},
      grouping{data::outcomes::borrowed(stated.passes.grouping)},
      outline{data::outcomes::borrowed(stated.passes.outline)},
      finest{stated.passes.finest} {
    std::ranges::stable_sort(supplies, {}, &material_supply::radius);
}

auto Environment::supplied(material_property property) const -> id<MTLTexture> _Nullable {
    const auto found = std::ranges::find_if(supplies, [=](const material_supply& supply) { return holds(supply, property); });
    return found != supplies.end() ? id<MTLTexture>{found->texture} : nil;
}

auto Environment::finishes(material_property property) const -> bool {
    return std::ranges::any_of(
        supplies, [=](const material_supply& supply) { return supply.basis == material_supply_basis_finished && holds(supply, property) && !holds(supply, material_property_coverage); });
}

auto Environment::maps() const -> std::vector<id<MTLTexture>> {
    return supplies | std::views::transform([](const material_supply& supply) static { return id<MTLTexture>{supply.texture}; }) | std::ranges::to<std::vector<id<MTLTexture>>>();
}

auto Environment::known(id<MTLTexture> _Nullable relief) const -> std::vector<material_supply_row> {
    const bool raises = supplied(material_property_height) != nil;
    auto rows = supplies
                | std::views::filter([=](const material_supply& supply) { return !raises || !holds(supply, material_property_geometry_normal); })
                | std::views::transform([=](const material_supply& supply) { return rows_of(supply, relief); })
                | std::views::join
                | std::ranges::to<std::vector>();
    std::ranges::stable_sort(rows, {}, &material_supply_row::property);
    return rows;
}

auto Environment::supply(scheduling::Kernel kernel) const -> scheduling::Kernel {
    const auto count = known(nil).size();
    kernel.constants.insert(kernel.constants.end(), count > 0U ? 1U : 0U, {.index = material_supplies_constant, .value = static_cast<std::uint32_t>(count), .type = scheduling_constant_type_uint});
    return kernel;
}

auto Environment::supply(scheduling::Pass pass, id<MTLTexture> _Nullable relief) const -> scheduling::Pass {
    const auto rows = known(relief);
    pass.kernel = supply(std::move(pass.kernel));
    std::ranges::for_each(std::views::indices(rows.empty() ? 0 : 1), [&](int) {
        pass.arguments.push_back({.slot = material_supplies_buffer, .value = std::as_bytes(std::span{rows}) | std::ranges::to<std::vector>()});
        pass.reached.append_range(maps());
        pass.reached.insert(pass.reached.end(), relief != nil ? 1U : 0U, relief);
    });
    return pass;
}

auto Environment::restates() const -> bool {
    return std::ranges::any_of(known(nil), [](const material_supply_row& row) static { return row.finished != 0U && !material_property_is_measured(row.property); });
}

auto Environment::hold(scheduling::Storing& storing) -> void {
    const auto* const drawn = outline ? std::exchange(outline->drawing, nullptr) : nullptr;
    std::ranges::for_each(data::outcomes::borrowed(drawn), [&](const material_drawing& drawing) {
        const auto count = drawing.paths->path_count;
        std::vector<vector_area> areas(count);
        scheduling_refusal refusal{};
        const auto size = vector_paths_areas(drawing.paths, drawing.rule, drawing.flatness, areas.data(), nullptr, 0U, &refusal);
        storing.outcome = storing.outcome.and_then([&] { return size > 0U ? std::expected<void, scheduling::Failure>{} : std::expected<void, scheduling::Failure>{scheduling::refused(refusal)}; });
        outlines = storing.room<std::byte>(size, MTLResourceStorageModeShared);
        storing.outcome = storing.outcome.and_then([&] {
            const auto written = vector_paths_areas(drawing.paths, drawing.rule, drawing.flatness, nullptr, outlines.contents, size, &refusal);
            return written > 0U ? std::expected<void, scheduling::Failure>{} : std::expected<void, scheduling::Failure>{scheduling::refused(refusal)};
        });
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

auto place(Recorder& recorder, const Domain& domain, const Environment& environment) -> Placement_maps {
    const auto drawn = [&](const material_outline& outline) {
        return environment.outlines == nil ? map_mask(recorder, domain, outline)
                                           : Placement_maps{.rows = environment.units, .stock = recorder.storing.copy(std::span{&outline.stock, 1UZ}), .outlines = environment.outlines};
    };
    const auto risen = [&](id<MTLTexture> normals) {
        return recorder.run<imaging_relief_plan>(rising(domain, normals, environment), MTLSizeMake(normals.width, normals.height, 1U), shaded_by(domain, normals), {imaging_relief_role_heights})
            .texture(imaging_relief_role_heights);
    };
    auto maps = environment.outline.transform(drawn).value_or(Placement_maps{});
    maps.relief = scheduling::filled(environment.normals()).transform(risen).value_or(environment.raised);
    return maps;
}

auto placement_bytes(const Domain& domain, const Environment& environment) -> Held_bytes {
    const auto drawn = [&](const material_outline& outline) {
        const auto found = [&](std::initializer_list<std::uint32_t> wanted) {
            return Recorder::footprint<imaging_regions_plan>(units_of(domain, outline),
                domain.extent.grid(),
                domain.mesh(imaging_region_role_positions, imaging_region_role_charts, imaging_region_role_continuations),
                {imaging_region_role_values},
                wanted);
        };
        const auto maps = found({imaging_region_role_numbers, imaging_region_role_regions, imaging_region_role_distances});
        const auto regions = found({imaging_region_role_regions}).kept;
        const auto rows = regions / static_cast<double>(sizeof(imaging_region)) * static_cast<double>(sizeof(material_set_unit));
        const auto passing = domain.bounds.positions != nullptr ? 0.0 : regions;
        return Held_bytes{.kept = maps.kept + rows - passing, .working = maps.working + passing};
    };
    const auto risen = [&](id<MTLTexture> normals) {
        return Recorder::footprint<imaging_relief_plan>(
            rising(domain, normals, environment), MTLSizeMake(normals.width, normals.height, 1U), shaded_by(domain, normals), {}, {imaging_relief_role_heights});
    };
    const Held_bytes given{.kept = environment.borrows ? 0.0 : static_cast<double>(environment.outlines.length + environment.units.length)};
    return given.beside(environment.outlines == nil ? environment.outline.transform(drawn).value_or(Held_bytes{}) : Held_bytes{})
        .beside(scheduling::filled(environment.normals()).transform(risen).value_or(Held_bytes{}));
}

// --- [REGIONS]

auto region_search(const Domain& domain, imaging_region_rule rule) -> imaging_region_search {
    rule.step = rule.step > 0.0F ? rule.step : INFINITY;
    rule.capacity = rule.capacity > 0U ? std::min(rule.capacity, domain.bounds.width * domain.bounds.height) + 1U : 0U;
    return {.domain = domain.relief, .rule = rule, .stock = {}, .continuations = domain.continued()};
}

}
