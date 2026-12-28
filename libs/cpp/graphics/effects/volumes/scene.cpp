#include "scene.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/reconstruction/history.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "matter.hpp"

namespace graphics::effects {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::Handle;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto most_pixels = 16384.0;

// --- [TYPES] ---------------------------------------------------------------------------

struct Extent {
    std::array<float, 3> sides;

    explicit Extent(const packed_float3& held)
        : sides{held.x, held.y, held.z} {}

    auto packed() const -> packed_float3 { return {.x = sides[0], .y = sides[1], .z = sides[2]}; }

    auto longest() const -> float { return std::ranges::max(sides); }

    auto diagonal() const -> float { return std::hypot(sides[0], sides[1], sides[2]); }

    auto cells(std::uint32_t count, std::uint32_t multiple) const -> std::array<std::uint32_t, 3> {
        std::array<std::uint32_t, 3> along{};
        std::ranges::transform(sides, along.begin(), [&](float side) {
            const auto wanted = static_cast<std::uint32_t>(std::ceil(static_cast<float>(count) * side / longest() - 1e-3F));
            return wanted <= 1U ? 1U : (wanted + multiple - 1U) / multiple * multiple;
        });
        return along;
    }
};

struct Lit_scene {
    const effect_volume_scene& scene;
    std::vector<effect_volume> volumes;
    std::span<const effect_volume_lamp> lamps;
    std::span<const effect_volume_mask> masks;

    auto burns(std::size_t index) const -> bool {
        const auto& held = volumes[index];
        const auto& own = held.medium.emission;
        return held.form == effect_volume_form_flame || held.temperature.picture.slot != 0U || held.burning.picture.slot != 0U || std::max({own.x, own.y, own.z}) > 0.0F;
    }

    auto burning() const -> bool {
        return std::ranges::any_of(std::views::indices(volumes.size()), [this](std::size_t index) { return burns(index); });
    }

    auto hot() const -> bool {
        return std::ranges::any_of(volumes, [](const effect_volume& held) static { return held.temperature.picture.slot != 0U; });
    }

    auto distant() const -> std::uint32_t {
        const auto found = std::ranges::find(lamps, metal_light_shape_distant, [](const effect_volume_lamp& lamp) static { return lamp.light.shape; });
        return found == lamps.end() ? 0U : static_cast<std::uint32_t>(std::ranges::distance(lamps.begin(), found)) + 1U;
    }

    auto sunward() const -> packed_float3 {
        const auto& way = distant() == 0U ? scene.view.up : lamps[distant() - 1U].light.center;
        const auto length = std::hypot(way.x, way.y, way.z);
        return {.x = way.x / length, .y = way.y / length, .z = way.z / length};
    }
};

struct Prepared {
    Resource matter;
    Resource glow;
    Resource emitters;
    std::vector<Resource> grids;
    std::vector<Resource> flames;
    std::vector<Resource> depths;
};

struct Lamp_rows {
    std::vector<Record> records;
    std::vector<Handle> handles;
};

struct Slices {
    std::array<effect_volume_role, 2> roles;
    scheduling_resource content;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BOXES]

auto room_of(const effect_flame& flame) -> packed_float3 {
    const auto farthest = 1.0F + (1.0F + effect_flame_root_swing) * flame.turbulence + effect_flame_sheet_reach * flame.sheet;
    const auto risen = flame.height * farthest;
    const auto spread = flame.width * (std::sqrt(farthest) + 2.0F * flame.sway * farthest);
    return {.x = spread + 2.0F * std::abs(flame.lean.x) * risen, .y = risen, .z = spread + 2.0F * std::abs(flame.lean.y) * risen};
}

auto boxed(effect_volume volume) -> effect_volume {
    const bool stated = Extent{volume.size}.longest() > 0.0F;
    const bool flaming = volume.form == effect_volume_form_flame;
    volume.size = stated ? volume.size : flaming ? room_of(volume.flame) : volume.density.extent;
    volume.place = stated || flaming ? volume.place : volume.density.place;
    volume.sheet = volume.variation > 0.0F ? volume.sheet : 0.0F;
    return volume;
}

auto farthest(const effect_volume_scene& scene, std::span<const effect_volume> volumes) -> float {
    const auto& eye = scene.view.camera.camera.view_to_world.rows[3];
    const auto away = [&](const effect_volume& held) {
        const auto& corner = held.place.origin;
        return std::hypot(corner.x - eye.x, corner.y - eye.y, corner.z - eye.z) + Extent{held.size}.diagonal();
    };
    return scene.view.reach > 0.0F || volumes.empty() ? scene.view.reach : std::ranges::max(volumes | std::views::transform(away));
}

auto froxels_of(const effect_volume_scene& scene, std::span<const effect_volume> volumes) -> effect_froxels { return {.reach = farthest(scene, volumes), .growth = scene.view.slice_growth}; }

// --- [CONTENTS]

constexpr auto grid(scheduling_format format, const std::array<std::uint32_t, 3>& cells, std::uint32_t levels = 1U) -> scheduling_resource {
    return {.kind = scheduling_resource_kind_volume, .format = format, .extent = {cells[0], cells[1], cells[2]}, .levels = levels};
}

auto stored_noise(const effect_volume& volume, std::uint32_t slot) -> effect_volume {
    auto held = volume;
    held.density = {
        .picture = {.texture = nullptr, .path = nullptr, .content = field_picture_content_data, .form = field_picture_form_volume, .slot = slot},
        .place = volume.place,
        .extent = volume.size,
        .sides = {metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp},
        .unit = volume.density.unit,
        .scale = 1.0F,
        .offset = 0.0F,
        .first = 0U,
        .lanes = 1U,
        .weight = 0U,
        .staggered = 0U,
        .time = 0.0F
    };
    return held;
}

// --- [REFUSALS]

auto given(const char* control, const scheduling_request& request, std::uint32_t first, std::uint32_t most, std::uint32_t number, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    const bool held = number == 0U || (number <= most && (request.held >> (first + number - 1U) & 1U) != 0U);
    return within(control, number, 0.0, held ? number : 0U, row);
}

auto whole(const effect_volume& volume, const scheduling_request& request, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    const auto stands = [&](const char* control, const field_picture& field) { return given(control, request, effect_volume_role_grid, effect_volume_most_grids, field.picture.slot, row); };
    return within("volumes.size", double{std::ranges::min(Extent{volume.size}.sides)}, double{std::numeric_limits<float>::min()}, unbounded, row)
        .and_then(
            [&] { return within("volumes.fire.hottest", double{volume.fire.hottest}, volume.form == effect_volume_form_flame || volume.temperature.picture.slot != 0U ? 1.0 : 0.0, unbounded, row); })
        .and_then([&] { return within("volumes.noise_cells", volume.noise_cells, volume.variation > 0.0F ? 1.0 : 0.0, effect_volume_most_noise_cells, row); })
        .and_then([&] { return within("volumes.layers", volume.layers, volume.sheet > 0.0F ? 1.0 : 0.0, effect_volume_most_layers, row); })
        .and_then([&] { return stands("volumes.density", volume.density); })
        .and_then([&] { return stands("volumes.temperature", volume.temperature); })
        .and_then([&] { return stands("volumes.burning", volume.burning); })
        .and_then([&] { return stands("volumes.color", volume.color); });
}

auto whole(const effect_volume_lamp& lamp, const scheduling_request& request, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    const auto shows = [&](const char* control, std::uint32_t number) { return given(control, request, effect_volume_role_lamp, effect_volume_most_pictures, number, row); };
    return shows("lamps.picture", lamp.picture).and_then([&] { return shows("lamps.profile", lamp.profile); }).and_then([&] {
        return given("lamps.shade", request, effect_volume_role_shade, effect_volume_most_shades, lamp.shade, row);
    });
}

auto whole(const effect_volume_mask& mask, const scheduling_request& request, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    return within("masks.picture", mask.picture, 1.0, effect_volume_most_pictures, row).and_then([&] {
        return given("masks.picture", request, effect_volume_role_lamp, effect_volume_most_pictures, mask.picture, row);
    });
}

template <typename Row>
auto each_whole(std::span<const Row> rows, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return std::ranges::fold_left(std::views::indices(rows.size()), std::expected<void, scheduling_refusal>{}, [&](const std::expected<void, scheduling_refusal>& held, std::size_t index) {
        return held.and_then([&] { return whole(rows[index], request, static_cast<std::uint32_t>(index) + 1U); });
    });
}

auto masked(const Lit_scene& lit) -> std::expected<void, scheduling_refusal> {
    return std::ranges::fold_left(std::views::indices(lit.lamps.size()), std::expected<void, scheduling_refusal>{}, [&](const std::expected<void, scheduling_refusal>& held, std::size_t index) {
        const auto& lamp = lit.lamps[index];
        const auto last = lamp.light.mask_count == 0U ? 0U : lamp.mask + lamp.light.mask_count - 1U;
        const auto row = static_cast<std::uint32_t>(index) + 1U;
        return held.and_then([&] { return within("lamps.light.mask_count", lamp.light.mask_count, 0.0, lamp.mask == 0U ? 0.0 : static_cast<double>(light_most_masks), row); }).and_then([&] {
            return within("lamps.mask", last, 0.0, static_cast<double>(lit.masks.size()), row);
        });
    });
}

auto carried(const Lit_scene& lit, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& view = lit.scene.view;
    return within("volume_count", lit.scene.volume_count, 0.0, effect_volume_most)
        .and_then([&] { return within("lamp_count", lit.scene.lamp_count, 0.0, effect_volume_most_lamps); })
        .and_then([&] { return within("view.camera.lens.width", request.width, 1.0, most_pixels); })
        .and_then([&] { return within("view.camera.lens.height", request.height, 1.0, most_pixels); })
        .and_then([&] { return within("view.march.samples", view.march.samples, 1.0, metal_march_most_samples); })
        .and_then([&] { return within("view.march.octaves", view.march.octaves, 0.0, metal_march_most_octaves); })
        .and_then([&] { return within("view.shadow_samples", view.shadow_samples, 1.0, effect_volume_most_shadow_samples); })
        .and_then([&] { return within("view.near_samples", view.near_samples, 0.0, effect_volume_most_shadow_samples); })
        .and_then([&] { return within("view.up", std::hypot(double{view.up.x}, double{view.up.y}, double{view.up.z}), 0.999, 1.001); })
        .and_then([&] { return within("view.cells", view.cells, 8.0, effect_volume_most_cells); })
        .and_then([&] { return within("view.slices", view.slices, 1.0, effect_volume_most_slices); })
        .and_then([&] { return within("view.pixels", view.pixels, 1.0, most_pixels); })
        .and_then([&] { return each_whole(std::span<const effect_volume>{lit.volumes}, request); })
        .and_then([&] { return within("mask_count", lit.scene.mask_count, 0.0, effect_volume_most_masks); })
        .and_then([&] { return each_whole(lit.lamps, request); })
        .and_then([&] { return each_whole(lit.masks, request); })
        .and_then([&] { return masked(lit); });
}

// --- [SUPPLIED]

auto supplied(Plan& plan, std::uint32_t first, std::uint32_t count, scheduling_resource_kind kind) -> std::vector<Resource> {
    return std::views::indices(count)
           | std::views::transform([&, first, kind](std::uint32_t index) { return plan.supplied(first + index, {.kind = kind, .format = scheduling_format_any}); })
           | std::ranges::to<std::vector>();
}

auto lamp_rows(const Lit_scene& lit, const Volume_frame& frame, std::span<const Resource> pictures) -> Lamp_rows {
    constexpr auto lamps = 1UZ;
    constexpr auto masks = 2UZ;
    std::vector<Handle> handles{};
    const auto named = [&](std::uint32_t number, std::size_t record, std::size_t offset) {
        handles.resize(handles.size() + (number != 0U ? 1U : 0U), {.record = record, .offset = offset, .texture = number != 0U ? pictures[number - 1U] : Resource::none});
    };
    std::ranges::for_each(std::views::indices(lit.lamps.size()), [&](std::size_t index) {
        const auto light = index * sizeof(effect_volume_lamp) + offsetof(effect_volume_lamp, light);
        named(lit.lamps[index].picture, lamps, light + offsetof(metal_light, picture));
        named(lit.lamps[index].profile, lamps, light + offsetof(metal_light, profile));
    });
    std::ranges::for_each(std::views::indices(lit.masks.size()), [&](std::size_t index) { named(lit.masks[index].picture, masks, index * sizeof(light_mask) + offsetof(light_mask, picture)); });
    const auto standing = lit.masks | std::views::transform(&effect_volume_mask::mask) | std::ranges::to<std::vector>();
    return {
        .records = {Record{frame}, lit.lamps.empty() ? Record{effect_volume_lamp{}} : Record{lit.lamps}, standing.empty() ? Record{light_mask{}} : Record{standing}}, .handles = std::move(handles)
    };
}

auto joined(std::initializer_list<std::span<const Resource>> lists) -> std::vector<Resource> {
    std::vector<Resource> all{};
    std::ranges::for_each(lists, [&](std::span<const Resource> list) { all.append_range(list); });
    return all;
}

// --- [PASSES]

auto prepare_grids(Plan& plan, Lit_scene& lit) -> std::vector<Resource> {
    const auto given = supplied(plan, effect_volume_role_grid, effect_volume_most_grids, scheduling_resource_kind_volume);
    auto grids = given;
    grids.resize(volume_stored_grids, Resource::none);
    std::ranges::for_each(std::views::indices(lit.volumes.size()) | std::views::filter([&](std::size_t index) { return lit.volumes[index].variation > 0.0F; }), [&](std::size_t index) {
        auto& volume = lit.volumes[index];
        const auto slot = effect_volume_most_grids + index;
        grids[slot] = plan.run({.function = "effect_volume_noise", .weight = volume.noise.octaves.detail + 1.0F},
            grid(scheduling_format_r32_float, Extent{volume.size}.cells(volume.noise_cells, 1U)),
            {.resources = given, .records = {Record{volume, lit.scene.view.up}}});
        volume = volume.sheet > 0.0F ? volume : stored_noise(volume, static_cast<std::uint32_t>(slot) + 1U);
    });
    return grids;
}

auto prepare_matter(Plan& plan, const Lit_scene& lit) -> Resource {
    const auto count = static_cast<std::uint32_t>(std::max(lit.volumes.size(), 1UZ));
    const auto matter = plan.scratch(buffer(std::uint64_t{count} * sizeof(Volume_matter)));
    const auto rows = lit.volumes.empty() ? Record{effect_volume{}} : Record{lit.volumes};
    plan.update({.function = "effect_volume_matter", .grid = {count, 1U, 1U}}, matter, {.records = {rows, Record{lit.scene.view}}}, scheduling_access_written);
    return matter;
}

auto prepare_glow(Plan& plan, const Lit_scene& lit) -> Resource {
    const auto rows = lit.volumes | std::views::transform([](const effect_volume& held) static { return Volume_fire{.fire = held.fire, .medium = held.medium}; }) | std::ranges::to<std::vector>();
    const auto content = plane(scheduling_format_rgba32_float, effect_fire_temperatures, static_cast<std::uint32_t>(rows.size()) * std::uint32_t{effect_fire_rows});
    const auto made = [&](Plan& apart) {
        return apart.run({.function = "effect_fire_glow", .weight = static_cast<float>(effect_fire_temperatures) / 2.0F}, as_role(effect_volume_role_glow, content), {.records = {Record{rows}}});
    };
    return lit.burning() ? plan.prepared(effect_volume_role_glow, content, made) : Resource::none;
}

auto emission_of(Plan& plan, const Lit_scene& lit, const Prepared& held, std::uint32_t index) -> Resource {
    const auto cells = Extent{lit.volumes[index].size}.cells(lit.scene.view.cells, volume_level_cells);
    const auto emission = plan.scratch(grid(scheduling_format_rgba32_float, cells, volume_levels));
    const auto level = [&](std::uint32_t at) {
        auto extent = cells;
        std::ranges::transform(extent, extent.begin(), [at](std::uint32_t side) { return std::max(side >> at, 1U); });
        return extent;
    };
    const auto written = [&](std::uint32_t at, const char* function, float weight) {
        const auto extent = level(at);
        return scheduling_pass{.function = function, .grid = {extent[0], extent[1], extent[2]}, .cut = scheduling_axis_flags_all, .weight = weight};
    };
    const auto bound = [emission](std::uint32_t slot, std::uint32_t at, scheduling_access access) {
        return scheduling_argument{.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(emission), .access = access, .level = at + 1U};
    };
    std::vector arguments{bound(0U, 0U, scheduling_access_written)};
    std::ranges::for_each(joined({std::array{held.glow}, held.grids, std::array{held.matter}}), [&](Resource read) { arguments.push_back(plan.bound(arguments, read, scheduling_access_read)); });
    plan.add(written(0U, "effect_volume_emission", 27.0F), std::move(arguments), {.records = {Record{Volume_cells{.volume = index, .cells = {cells[0], cells[1], cells[2]}}}}});
    std::ranges::for_each(std::views::iota(1U, std::uint32_t{volume_levels}),
        [&](std::uint32_t at) { plan.add(written(at, "effect_volume_emission_level", 1.0F), {bound(0U, at, scheduling_access_written), bound(1U, at - 1U, scheduling_access_read)}); });
    return emission;
}

auto prepare_light(Plan& plan, const Lit_scene& lit, const Volume_frame& frame, Prepared held) -> Prepared {
    const auto count = static_cast<std::uint32_t>(lit.volumes.size());
    std::vector<Resource> emissions(effect_volume_most, Resource::none);
    std::ranges::for_each(
        std::views::indices(count) | std::views::filter([&](std::uint32_t index) { return lit.burns(index); }), [&](std::uint32_t index) { emissions[index] = emission_of(plan, lit, held, index); });
    held.emitters = plan.scratch(buffer(std::uint64_t{std::max(count, 1U)} * sizeof(Volume_emitter)));
    plan.update({.function = "effect_volume_emitter", .grid = {std::max(count, 1U), 1U, 1U}}, held.emitters, {.resources = joined({emissions, std::array{held.matter}})}, scheduling_access_written);
    held.flames.assign(effect_volume_most, Resource::none);
    held.depths.assign(effect_volume_most, Resource::none);
    const bool stored = lit.scene.view.stored != 0U;
    std::ranges::for_each(std::views::indices(lit.burning() || stored ? count : 0U), [&](std::uint32_t index) {
        const auto cells = Extent{lit.volumes[index].size}.cells(lit.scene.view.cells, 1U);
        const std::array wanted{lit.burning() ? grid(scheduling_format_rgba16_float, cells) : scheduling_resource{}, stored ? grid(scheduling_format_rgba16_float, cells) : scheduling_resource{}};
        const auto searched = static_cast<float>(lit.scene.view.shadow_samples * count);
        const Volume_cells part{.volume = index, .cells = {cells[0], cells[1], cells[2]}};
        const auto made =
            plan.run({.function = "effect_volume_illumination", .grid = {cells[0], cells[1], cells[2]}, .cut = scheduling_axis_flags_all, .weight = 4.0F * searched + (lit.burning() ? 1160.0F : 0.0F)},
                wanted,
                {.resources = joined({std::array{held.glow}, held.grids, emissions, std::array{held.matter, held.emitters}}), .records = {Record{frame}, Record{part}}});
        held.flames[index] = lit.burning() ? made[0] : Resource::none;
        held.depths[index] = stored ? made[1] : Resource::none;
    });
    return held;
}

auto averaged(Plan& plan, const effect_volume_scene& scene, const effect_froxels& froxels, Resource drawn, const Slices& slices) -> void {
    const auto& [roles, content] = slices;
    const Froxel_history history{.accumulation = scene.accumulation, .current = {.camera = scene.view.camera.camera, .reach = froxels.reach, .growth = froxels.growth}, .previous = scene.previous};
    const auto kept = [&](std::uint32_t role, scheduling_format format) {
        auto stored = content;
        stored.format = format;
        stored.role = role;
        return plan.kept(role, stored, any_size(stored));
    };
    const auto mean = kept(roles[0], content.format);
    const auto state = kept(roles[1], scheduling_format_rgba16_float);
    plan.update({.function = "froxels_accumulate", .grid = {content.extent[0], content.extent[1], content.extent[2]}, .cut = scheduling_axis_flags_all, .weight = 64.0F},
        std::array{mean.next, state.next},
        {.resources = {drawn, mean.previous, state.previous}, .records = {Record{history}}},
        scheduling_access_written);
}

// --- [PLAN]

auto planned(const effect_volume_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Lit_scene lit{
        .scene = scene,
        .volumes = listed(scene.volumes, std::min<std::size_t>(scene.volume_count, effect_volume_most)) | std::views::transform(boxed) | std::ranges::to<std::vector>(),
        .lamps = listed(scene.lamps, std::min<std::size_t>(scene.lamp_count, effect_volume_most_lamps)),
        .masks = listed(scene.masks, std::min<std::size_t>(scene.mask_count, effect_volume_most_masks))
    };
    return carried(lit, request).transform([&] {
        Plan plan{request, effect_volume_role_picture};
        const auto count = static_cast<std::uint32_t>(lit.volumes.size());
        const Volume_frame frame{
            .view = scene.view,
            .froxels = froxels_of(scene, lit.volumes),
            .volumes = count,
            .lamps = static_cast<std::uint32_t>(lit.lamps.size()),
            .distant = lit.distant(),
            .burning = lit.burning() ? 1U : 0U,
            .sun = lit.sunward()
        };
        const auto image = [&](scheduling_format format) { return plane(format, request.width, request.height); };
        const auto surfaces = plan.supplied(effect_volume_role_depth, image(scheduling_format_any));
        const auto pictures = supplied(plan, effect_volume_role_lamp, effect_volume_most_pictures, scheduling_resource_kind_plane);
        const auto shades = supplied(plan, effect_volume_role_shade, effect_volume_most_shades, scheduling_resource_kind_plane);
        const auto grids = prepare_grids(plan, lit);
        const auto matter = prepare_matter(plan, lit);
        const auto held = prepare_light(plan, lit, frame, {.matter = matter, .glow = prepare_glow(plan, lit), .emitters = Resource::none, .grids = grids, .flames = {}, .depths = {}});
        const auto lamps = lamp_rows(lit, frame, pictures);
        const auto around = joined({std::array{held.glow}, shades, held.grids, held.flames, held.depths, std::array{held.matter, held.emitters}});
        const auto searched = 1.0F + static_cast<float>(scene.view.shadow_samples * count) * (static_cast<float>(frame.lamps) + (scene.view.stored != 0U ? 0.0F : 2.0F));
        const auto cost = static_cast<float>(scene.view.march.samples) * searched;

        // --- [PIXELS]

        const auto drawn = plan.run({.function = "effect_volume_light", .weight = cost},
            std::array{as_role(effect_volume_role_light, image(scheduling_format_rgba32_float)), as_role(effect_volume_role_transmission, image(scheduling_format_rgba16_float))},
            {.resources = joined({std::array{surfaces}, around}), .records = lamps.records, .handles = lamps.handles});
        const bool bends = lit.hot() && scene.view.refractivity > 0.0F;
        const auto deflection = bends ? plan.run({.function = "effect_volume_deflection", .weight = 6.0F * static_cast<float>(scene.view.march.samples)},
                                            as_role(effect_volume_role_deflection, image(scheduling_format_rg16_float)),
                                            {.resources = joined({std::array{surfaces}, held.grids, std::array{held.matter}}), .records = {Record{frame}}})
                                      : Resource::none;
        plan.run({.function = "effect_volume_picture"},
            as_role(effect_volume_role_picture, image(scheduling_format_any)),
            {.resources = {plan.supplied(effect_volume_role_scene, image(scheduling_format_any)), drawn[0], drawn[1], deflection}, .records = {Record{frame}}});

        // --- [FROXELS]

        const auto across = [&](std::uint32_t pixels) { return (pixels + scene.view.pixels - 1U) / scene.view.pixels; };
        const std::array slices{across(request.width), across(request.height), scene.view.slices};
        const bool averages = scene.accumulation.half_life > 0.0F;
        const bool arriving = plan.wants(effect_volume_role_froxel_fluence);
        const auto sliced = grid(scheduling_format_rgba32_float, slices);
        const std::array results{
            Slices{.roles = {effect_volume_role_froxel_light, effect_volume_role_froxel_light_state}, .content = sliced},
            Slices{.roles = {effect_volume_role_froxel_transmission, effect_volume_role_froxel_transmission_state}, .content = grid(scheduling_format_rgba16_float, slices)},
            Slices{.roles = {effect_volume_role_froxel_fluence, effect_volume_role_froxel_fluence_state}, .content = arriving ? sliced : scheduling_resource{}}
        };
        const auto outputs = results
                             | std::views::transform([&](const Slices& result) { return averages || result.content.extent[0] == 0U ? result.content : as_role(result.roles[0], result.content); })
                             | std::ranges::to<std::vector>();
        const auto froxels = plan.run({.function = "effect_volume_froxels",
                                          .grid = {sliced.extent[0], sliced.extent[1], 1U},
                                          .cut = scheduling_axis_flags_all,
                                          .weight = cost + (arriving ? static_cast<float>(scene.view.slices) * searched : 0.0F)},
            outputs,
            {.resources = around, .records = lamps.records, .handles = lamps.handles});
        std::ranges::for_each(std::views::zip(results, froxels) | std::views::filter([&](const auto& row) { return averages && plan.wants(std::get<0>(row).roles[0]); }),
            [&](const auto& row) { averaged(plan, scene, frame.froxels, std::get<1>(row), std::get<0>(row)); });
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" {

auto effect_volume_plan(const effect_volume_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*scene, *request); }, storage, size, refusal);
}

auto effect_volume_froxels(const effect_volume_scene* scene) noexcept -> effect_froxels {
    const auto volumes =
        graphics::scheduling::listed(scene->volumes, std::min<std::size_t>(scene->volume_count, effect_volume_most)) | std::views::transform(graphics::effects::boxed) | std::ranges::to<std::vector>();
    return graphics::effects::froxels_of(*scene, volumes);
}
}
