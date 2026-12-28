#include "lit_scene.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/effects/particles/sprites.h"
#include "graphics/effects/seen_scene.hxx"
#include "graphics/effects/volumes/fire.h"
#include "graphics/reconstruction/history.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/sources.h"
#include "matter.hxx"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using scheduling::any_size;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::each_row;
using scheduling::every;
using scheduling::everywhere;
using scheduling::forgetting;
using scheduling::greatest_finite;
using scheduling::Handle;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::texture;
using scheduling::until_faded;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Extent {
    std::array<float, 3> sides;

    explicit Extent(const packed_float3& held)
        : sides{held.x, held.y, held.z} {}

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

struct Prepared {
    Resource matter{Resource::none};
    Resource glow{Resource::none};
    Resource emitters{Resource::none};
    Resource sprites{Resource::none};
    Resource sprite_count{Resource::none};
    std::vector<Resource> grids;
    std::vector<Resource> flames;
    std::vector<Resource> depths;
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
    return volume;
}

auto farthest(const packed_float4& eye, std::span<const effect_volume> volumes) -> float {
    return std::ranges::fold_left(volumes, 0.0F, [&](float held, const effect_volume& volume) {
        const auto& corner = volume.place.origin;
        return std::max(held, std::hypot(corner.x - eye.x, corner.y - eye.y, corner.z - eye.z) + Extent{volume.size}.diagonal());
    });
}

auto stated_volumes(const effect_volume_scene& scene) -> std::vector<effect_volume> {
    return borrowed(scene.volumes, std::min<std::size_t>(scene.volume_count, effect_volume_most)) | std::views::transform(boxed) | std::ranges::to<std::vector>();
}

auto froxels_of(const effect_volume_scene& scene, std::span<const effect_volume> volumes) -> effect_froxels {
    const auto& [reach, growth] = scene.view.froxels;
    return {.reach = reach > 0.0F ? reach : farthest(scene.view.camera.camera.view_to_world.rows[3], volumes), .growth = growth};
}

auto billows(const effect_volume& volume) -> bool { return volume.form == effect_volume_form_filled && volume.billows.turbulence > 0.0F; }

// --- [FIRES]

auto burns(const effect_volume& volume) -> bool {
    const auto& own = volume.medium.emission;
    return volume.form != effect_volume_form_filled || volume.temperature.picture.slot != 0U || volume.burning.picture.slot != 0U || std::max({own.x, own.y, own.z}) > 0.0F;
}

auto likeness(effect_volume volume) -> std::uint64_t {
    volume.place = volume.form == effect_volume_form_flame ? field_placement{} : volume.place;
    volume.flame.seed = {};
    return scheduling::Digest{}.add(std::as_bytes(std::span{&volume, 1UZ})).value();
}

struct Lit_scene {
    std::vector<effect_volume> volumes;
    std::vector<Volume_places> places;
    std::vector<std::uint32_t> fires;
    std::uint32_t filled;
    std::uint32_t sprites;
    std::span<const shading_light> lamps;
    std::span<const shading_light_mask> masks;
    std::span<const effect_volume_shade> shades;
    Volume_frame frame;

    explicit Lit_scene(const effect_volume_scene& scene, bool wide)
        : volumes{stated_volumes(scene)},
          filled{0U},
          sprites{scene.sprite_capacity},
          lamps{borrowed(scene.lamps, std::min<std::size_t>(scene.lamp_count, effect_volume_most_lamps))},
          masks{borrowed(scene.masks, std::min<std::size_t>(scene.mask_count, shading_light_most_masks))},
          shades{borrowed(scene.shades, std::min<std::size_t>(scene.shade_count, effect_volume_most_shades))},
          frame{
              .view = scene.view,
              .seen = wide && scene.whole.camera.lens.width != 0U ? scene.whole : scene.view.camera,
              .volumes = 0U,
              .lamps = static_cast<std::uint32_t>(lamps.size()),
              .masks = static_cast<std::uint32_t>(masks.size()),
              .shades = static_cast<std::uint32_t>(shades.size()),
              .distant = 0U,
              .burning = 0U,
              .sun = scene.view.up
          } {
        frame.view.froxels = froxels_of(scene, volumes);
        std::erase_if(volumes, [](const effect_volume& volume) static { return volume.amount <= 0.0F && !burns(volume); });
        const auto flames = std::ranges::stable_partition(volumes, [](const effect_volume& volume) static { return volume.form == effect_volume_form_filled; });
        filled = static_cast<std::uint32_t>(volumes.size() - flames.size());
        std::vector<std::uint64_t> kinds{};
        std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(volumes.size())), [&](std::uint32_t index) {
            const auto kind = likeness(volumes[index]);
            const auto met = static_cast<std::size_t>(std::ranges::distance(kinds.begin(), std::ranges::find(kinds, kind)));
            const bool burning = burns(volumes[index]);
            kinds.resize(std::max(kinds.size(), burning ? met + 1U : 0U), kind);
            fires.resize(kinds.size(), index);
            places.push_back({.cells = index < filled ? index + 1U : 0U, .fire = burning ? static_cast<std::uint32_t>(met) + 1U : 0U});
        });
        const auto sun = std::ranges::find(lamps, shading_light_shape_distant, &shading_light::shape);
        frame.volumes = static_cast<std::uint32_t>(volumes.size());
        frame.burning = fires.empty() ? 0U : 1U;
        frame.distant = sun == lamps.end() ? 0U : static_cast<std::uint32_t>(std::ranges::distance(lamps.begin(), sun)) + 1U;
        const auto& way = sun == lamps.end() ? scene.view.up : sun->center;
        const auto length = std::hypot(way.x, way.y, way.z);
        frame.sun = {.x = way.x / length, .y = way.y / length, .z = way.z / length};
    }
};

// --- [CONTENTS]

constexpr auto grid(scheduling_format format, const std::array<std::uint32_t, 3>& cells, std::uint32_t levels = 1U) -> scheduling_resource {
    return {.kind = scheduling_resource_kind_volume, .format = format, .extent = {cells[0], cells[1], cells[2]}, .levels = levels};
}

auto over_cells(scheduling_pass pass, const std::array<std::uint32_t, 3>& cells) -> scheduling_pass {
    std::ranges::copy(cells, std::begin(pass.grid));
    pass.cut = scheduling_axis_flags_all;
    return pass;
}

// --- [REFUSALS]

auto accepted(const effect_volume_scene& scene, const scheduling_request& request, const Lit_scene& lit) -> std::expected<void, scheduling_refusal> {
    const auto& view = scene.view;
    const auto given = [&](scheduling::Control_name control, std::uint32_t first, std::uint32_t most, std::uint64_t number, std::uint32_t row) {
        const bool held = number == 0U || (number <= most && includes(request.held, first + static_cast<std::uint32_t>(number) - 1U));
        return within(control, number, 0.0, held ? number : 0U, row);
    };
    const auto shown = [&](scheduling::Control_name control, const shading_texture_picture& picture, std::uint32_t row) {
        return given(control, effect_volume_role_lamp, effect_volume_most_pictures, picture.handle, row);
    };
    const auto whole = [&](const effect_volume& volume, std::uint32_t row) {
        const auto stands = [&](scheduling::Control_name control, const field_picture& field) { return given(control, effect_volume_role_grid, effect_volume_most_grids, field.picture.slot, row); };
        const bool glows = volume.form == effect_volume_form_flame || volume.temperature.picture.slot != 0U;
        return every(within("volumes.size", std::ranges::min(Extent{volume.size}.sides), least_normal, greatest_finite, row),
            within("volumes.flame.width", volume.flame.width, volume.form == effect_volume_form_flame ? least_normal : 0.0, greatest_finite, row),
            within("volumes.fire.hottest", volume.fire.hottest, glows ? 1.0 : 0.0, greatest_finite, row),
            within("volumes.noise_cells", volume.noise_cells, volume.variation > 0.0F || billows(volume) ? 1.0 : 0.0, effect_volume_most_noise_cells, row),
            within("volumes.renewal", volume.renewal, 0.0, greatest_finite, row),
            within("volumes.billows.turbulence", volume.billows.turbulence, 0.0, greatest_finite, row),
            within("volumes.billows.roughness", volume.billows.roughness, billows(volume) ? 0.5 : 0.0, 2.0, row),
            within("volumes.billows.interface", volume.billows.interface, billows(volume) ? least_normal : 0.0, greatest_finite, row),
            within("volumes.vapor.undiluted", volume.vapor.undiluted, volume.vapor.temperature > 0.0F ? least_normal : 0.0, greatest_finite, row),
            within("volumes.vapor.water", volume.vapor.water, 0.0, 1.0, row),
            within("volumes.vapor.humidity", volume.vapor.humidity, 0.0, 1.0, row),
            within("volumes.layers", volume.layers, volume.sheet > 0.0F ? 1.0 : 0.0, effect_volume_most_layers, row),
            given("volumes.form", effect_volume_role_sprites, 1U, volume.form == effect_volume_form_sprites ? 1U : 0U, row),
            stands("volumes.density", volume.density),
            stands("volumes.temperature", volume.temperature),
            stands("volumes.burning", volume.burning),
            stands("volumes.color", volume.color),
            stands("volumes.origin", volume.origin),
            stands("volumes.alternate", volume.alternate));
    };
    const auto shines = [&](const shading_light& lamp, std::uint32_t row) {
        return every(shown("lamps.picture", lamp.picture, row), shown("lamps.profile", lamp.profile, row), within("lamps.mask_count", lamp.mask_count, 0.0, 0.0, row));
    };
    return every(within_limits(scene, scene.volume_count, scene.lamp_count, scene.mask_count, scene.shade_count, view.slices, view.pixels, view.cells),
        within_limits(scene, view.march.samples, view.march.octaves, view.shadow_samples, view.near_samples),
        within("volumes.form", lit.filled, 0.0, effect_volume_most_filled),
        within("volumes.fire", lit.fires.size(), 0.0, effect_volume_most_fires),
        within("sprite_capacity", lit.sprites, std::ranges::contains(lit.volumes, effect_volume_form_sprites, &effect_volume::form) ? 1U : 0U, std::numeric_limits<std::uint32_t>::max()),
        within("view.camera.lens.width", request.width, 1.0, shading_grid_longest_side),
        within("view.camera.lens.height", request.height, 1.0, shading_grid_longest_side),
        within("view.up", std::hypot(view.up.x, view.up.y, view.up.z), 0.999, 1.001))
        .and_then([&] { return each_row(stated_volumes(scene), whole); })
        .and_then([&] { return each_row(lit.lamps, shines); })
        .and_then([&] { return each_row(lit.masks, [&](const shading_light_mask& mask, std::uint32_t row) { return shown("masks.picture", mask.picture, row); }); })
        .and_then([&] {
            return each_row(lit.shades, [&](const effect_volume_shade& shade, std::uint32_t row) {
                return within("shades.lamp", shade.lamp + 1U, 1.0, lit.lamps.size(), row).and_then([&] { return given("shades", effect_volume_role_shade, effect_volume_most_shades, row, row); });
            });
        });
}

// --- [SUPPLIED]

auto supplied(Plan& plan, std::uint32_t first, std::uint32_t count, scheduling_resource_kind kind) -> std::vector<Resource> {
    return std::views::indices(count)
           | std::views::transform([&, first, kind](std::uint32_t index) { return plan.supplied(first + index, standing_whole({.kind = kind, .format = scheduling_format_any})); })
           | std::ranges::to<std::vector>();
}

auto lit_by(const Lit_scene& lit, std::span<const Resource> pictures) -> scheduling::Reads {
    std::vector lamps(std::from_range, lit.lamps);
    std::vector masks(std::from_range, lit.masks);
    std::vector<Handle> handles{};
    const auto named = [&](shading_texture_picture& picture, std::size_t record, std::size_t offset) {
        const auto number = std::exchange(picture, shading_texture_picture{}).handle;
        handles.resize(handles.size() + (number != 0U ? 1U : 0U), {.record = record, .offset = offset, .texture = number != 0U ? pictures[number - 1U] : Resource::none});
    };
    std::ranges::for_each(std::views::indices(lamps.size()), [&](std::size_t index) {
        named(lamps[index].picture, 1UZ, index * sizeof(shading_light) + offsetof(shading_light, picture));
        named(lamps[index].profile, 1UZ, index * sizeof(shading_light) + offsetof(shading_light, profile));
    });
    std::ranges::for_each(std::views::indices(masks.size()), [&](std::size_t index) { named(masks[index].picture, 3UZ, index * sizeof(shading_light_mask) + offsetof(shading_light_mask, picture)); });
    return {.records = {Record{lit.frame}, listed(lamps, shading_light{}), listed(lit.shades, effect_volume_shade{}), listed(masks, shading_light_mask{})}, .handles = std::move(handles)};
}

auto joined(std::initializer_list<std::span<const Resource>> lists) -> std::vector<Resource> {
    std::vector<Resource> all{};
    std::ranges::for_each(lists, [&](std::span<const Resource> list) { all.append_range(list); });
    return all;
}

// --- [PASSES]

auto prepare_grids(Plan& plan, const Lit_scene& lit, Resource matter) -> std::vector<Resource> {
    const auto given = supplied(plan, effect_volume_role_grid, effect_volume_most_grids, scheduling_resource_kind_volume);
    auto grids = given;
    const auto readings = [&] {
        auto reads = given;
        reads.resize(volume_stored_grids, Resource::none);
        reads.push_back(matter);
        return reads;
    };
    std::ranges::transform(std::views::indices(lit.filled), std::back_inserter(grids), [&](std::uint32_t index) {
        const auto& volume = lit.volumes[index];
        const auto noise = [&] {
            return plan.run({.function = "effect_volume_noise", .weight = volume.noise.octaves.detail + 1.0F},
                grid(scheduling_format_r32_float, Extent{volume.size}.cells(volume.noise_cells, 1U)),
                {.resources = readings(), .records = {Record{index}, Record{lit.frame.view.up}}});
        };
        return volume.variation > 0.0F ? noise() : Resource::none;
    });
    grids.resize(effect_volume_most_grids + effect_volume_most_filled, Resource::none);
    std::ranges::transform(std::views::indices(lit.filled), std::back_inserter(grids), [&](std::uint32_t index) {
        constexpr auto levels_read = 34.0F;
        const auto& volume = lit.volumes[index];
        const auto surface = [&] {
            return plan.run({.function = "effect_volume_surface", .weight = levels_read},
                grid(scheduling_format_rg16_float, Extent{volume.size}.cells(volume.noise_cells, 1U)),
                {.resources = readings(), .records = {Record{index}}});
        };
        return billows(volume) ? surface() : Resource::none;
    });
    grids.resize(volume_stored_grids, Resource::none);
    return grids;
}

auto prepare_matter(Plan& plan, const Lit_scene& lit) -> Resource {
    const auto count = std::max(lit.frame.volumes, 1U);
    const auto matter = plan.scratch(buffer(std::uint64_t{count} * sizeof(Volume_matter)));
    plan.update(
        {.function = "effect_volume_matter", .grid = {count, 1U, 1U}}, matter, {.records = {listed(lit.volumes, effect_volume{}), listed(lit.places, Volume_places{})}}, scheduling_access_written);
    return matter;
}

auto prepare_glow(Plan& plan, const Lit_scene& lit) -> Resource {
    const auto rows =
        lit.fires | std::views::transform([&](std::uint32_t index) { return Volume_fire{.fire = lit.volumes[index].fire, .medium = lit.volumes[index].medium}; }) | std::ranges::to<std::vector>();
    const auto content = standing_whole(plane(scheduling_format_rgba32_float, effect_fire_temperatures, static_cast<std::uint32_t>(rows.size()) * std::uint32_t{effect_fire_rows}));
    const auto made = [&](Plan& apart) {
        return apart.run({.function = "effect_fire_glow", .weight = static_cast<float>(effect_fire_temperatures) / 2.0F}, as_role(effect_volume_role_glow, content), {.records = {Record{rows}}});
    };
    return rows.empty() ? Resource::none : plan.prepared(effect_volume_role_glow, content, made);
}

auto emission_of(Plan& plan, const Lit_scene& lit, const Prepared& held, std::uint32_t index) -> Resource {
    const auto cells = Extent{lit.volumes[index].size}.cells(lit.frame.view.cells, volume_level_cells);
    const auto emission = plan.scratch(grid(scheduling_format_rgba32_float, cells, volume_levels));
    const auto level = [&](std::uint32_t at) {
        auto extent = cells;
        std::ranges::transform(extent, extent.begin(), [at](std::uint32_t side) { return std::max(side >> at, 1U); });
        return extent;
    };
    const auto stated = [&](const scheduling_pass& pass, const std::vector<Resource>& reads, std::vector<Record> records) {
        std::vector arguments{texture(0U, emission, scheduling_access_written, 1U)};
        std::ranges::for_each(reads, [&](Resource read) { arguments.push_back(plan.bound(arguments, read, scheduling_access_read)); });
        plan.add(over_cells(pass, cells), std::move(arguments), {.records = std::move(records)});
    };
    const auto shed = [&] {
        const auto light = plan.scratch(buffer(std::uint64_t{cells[0]} * cells[1] * cells[2] * sizeof(packed_float3), true));
        plan.update(scheduling::grouped(plan, lit.sprites, scheduling_group_threads, held.sprite_count).over({.function = "effect_volume_sprites"}),
            light,
            scheduling::counting({.resources = {held.sprites, held.matter}, .records = {Record{lit.frame}, Record{index}, Record{cells}}}, lit.sprites, held.sprite_count));
        return light;
    };
    lit.volumes[index].form == effect_volume_form_sprites
        ? stated({.function = "effect_volume_sprites_emission"}, {shed(), held.matter}, {Record{index}})
        : stated({.function = "effect_volume_emission", .weight = 27.0F}, joined({std::array{held.glow}, held.grids, std::array{held.matter}}), {Record{lit.frame}, Record{index}});
    std::ranges::for_each(std::views::iota(1U, std::uint32_t{volume_levels}), [&](std::uint32_t at) {
        plan.add(over_cells({.function = "effect_volume_emission_level"}, level(at)), {texture(0U, emission, scheduling_access_written, at + 1U), texture(1U, emission, scheduling_access_read, at)});
    });
    return emission;
}

auto prepare_light(Plan& plan, const Lit_scene& lit) -> Prepared {
    const auto matter = prepare_matter(plan, lit);
    Prepared held{
        .matter = matter,
        .glow = prepare_glow(plan, lit),
        .sprites = plan.supplied(effect_volume_role_sprites, buffer(std::uint64_t{lit.sprites} * sizeof(effect_sprite))),
        .sprite_count = plan.supplied(effect_volume_role_sprite_count, buffer(sizeof(std::uint32_t))),
        .grids = prepare_grids(plan, lit, matter),
        .flames = {},
        .depths = {}
    };
    auto emissions = lit.fires | std::views::transform([&](std::uint32_t index) { return emission_of(plan, lit, held, index); }) | std::ranges::to<std::vector>();
    emissions.resize(effect_volume_most_fires, Resource::none);
    const auto rows = std::max(lit.frame.volumes, 1U);
    held.emitters = plan.scratch(buffer(std::uint64_t{rows} * sizeof(Volume_emitter)));
    plan.update({.function = "effect_volume_emitter", .grid = {rows, 1U, 1U}}, held.emitters, {.resources = joined({emissions, std::array{held.matter}})}, scheduling_access_written);
    const bool burning = lit.frame.burning != 0U;
    const bool stored = lit.frame.view.stored != 0U;
    std::ranges::for_each(std::views::indices(burning || stored ? lit.filled : 0U), [&](std::uint32_t index) {
        const auto cells = Extent{lit.volumes[index].size}.cells(lit.frame.view.cells, 1U);
        const auto kept = grid(scheduling_format_rgba16_float, cells);
        const auto searched = static_cast<float>(lit.frame.view.shadow_samples * lit.filled);
        const auto made = plan.run(over_cells({.function = "effect_volume_illumination", .weight = (4.0F * searched) + (burning ? 1160.0F : 0.0F)}, cells),
            std::array{burning ? kept : scheduling_resource{}, stored ? kept : scheduling_resource{}},
            {.resources = joined({std::array{held.glow}, held.grids, emissions, std::array{held.matter, held.emitters}}), .records = {Record{lit.frame}, Record{index}}});
        held.flames.push_back(made[0]);
        held.depths.push_back(made[1]);
    });
    held.flames.resize(effect_volume_most_filled, Resource::none);
    held.depths.resize(effect_volume_most_filled, Resource::none);
    return held;
}

auto averaged(Plan& plan, const effect_volume_scene& scene, const effect_froxels& froxels, Resource drawn, const Slices& slices) -> void {
    const auto& [roles, content] = slices;
    const auto& settings = scene.accumulation;
    const auto left = std::exp2(-double{settings.interval} / double{std::max(settings.half_life, settings.response)});
    const reconstruction_froxel_history history{
        .accumulation = settings, .current = {.camera = scene.view.camera.camera, .reach = froxels.reach, .growth = froxels.growth}, .previous = scene.previous
    };
    const auto kept = [&](std::uint32_t role, scheduling_format format) {
        constexpr auto half_digits = 11.0;
        constexpr auto averaging = std::numbers::log2e;
        const auto digits = format == scheduling_format_rgba32_float ? double{std::numeric_limits<float>::digits} : half_digits;
        auto stored = forgetting(content, until_faded(left, digits + averaging));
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
    const Lit_scene lit{scene, includes(request.held, effect_volume_role_whole_depth)};
    return accepted(scene, request, lit).transform([&] {
        Plan plan{request, effect_volume_role_picture};
        const auto surfaces = plan.supplied(effect_volume_role_depth);
        const auto beyond = plan.holds(effect_volume_role_whole_depth) ? given_whole(plan, effect_volume_role_whole_depth) : surfaces;
        const auto pictures = supplied(plan, effect_volume_role_lamp, effect_volume_most_pictures, scheduling_resource_kind_plane);
        const auto drawn_depths = supplied(plan, effect_volume_role_shade, effect_volume_most_shades, scheduling_resource_kind_plane);
        const auto held = prepare_light(plan, lit);
        const auto shone = lit_by(lit, pictures);
        const auto around = joined({std::array{held.glow}, drawn_depths, held.grids, held.flames, held.depths, std::array{held.matter, held.emitters}});
        const auto searched = 1.0F + static_cast<float>(scene.view.shadow_samples * lit.filled) * (static_cast<float>(lit.frame.lamps) + (scene.view.stored != 0U ? 0.0F : 2.0F));
        const auto cost = static_cast<float>(scene.view.march.samples) * searched;

        const auto& contact = scene.view.contact;
        const bool cuts = scene.view.contact_reach > 0.0F && contact.thickness > contact.bias && contact.steps > 0U && !lit.lamps.empty();

        const auto marched = [&](std::span<const scheduling_resource> outputs, const std::array<Resource, 2>& depths, std::array<std::uint32_t, 2> rays, float weight) {
            return plan.run({.function = "effect_volume_light", .grid = {rays[0], rays[1], 1U}, .cut = scheduling_axis_flags_all, .weight = weight},
                outputs,
                {.resources = joined({depths, around}), .records = shone.records, .handles = shone.handles, .reach = {Reach{}, cuts ? everywhere : Reach{}}});
        };

        // --- [PIXELS]

        const auto drawn = marched(
            std::array{
                as_role(effect_volume_role_light, plan.picture(scheduling_format_rgba32_float)),
                as_role(effect_volume_role_transmission, plan.picture(scheduling_format_rgba16_float)),
                scheduling_resource{},
                scheduling_resource{},
                scheduling_resource{}
            },
            {surfaces, beyond},
            {request.width, request.height},
            cost);
        const bool bends = scene.view.refractivity > 0.0F && std::ranges::any_of(lit.volumes, [](const effect_volume& volume) static { return volume.temperature.picture.slot != 0U; });
        const auto deflection = bends ? plan.run({.function = "effect_volume_deflection", .weight = 6.0F * static_cast<float>(scene.view.march.samples)},
                                            as_role(effect_volume_role_deflection, plan.picture(scheduling_format_rg16_float)),
                                            {.resources = joined({std::array{surfaces}, held.grids, std::array{held.matter}}), .records = {Record{lit.frame}}, .reach = {Reach{}}})
                                      : Resource::none;
        const auto strayed = [&] {
            const auto& lens = scene.view.camera.camera.lens;
            const auto limit = effect_volume_bend_limit(scene.view.refractivity);
            return strayed_reach(lens, [&](packed_float2 pixel, packed_float2 way) { return effect_volume_bent(lens, scene.view.backdrop, pixel, packed_float2{limit * way.x, limit * way.y}); });
        };
        const bool stands = !lit.volumes.empty();
        const auto behind = plan.supplied(effect_volume_role_scene);
        const auto seen = [&](std::uint32_t role, Resource light, Resource transmission) {
            plan.output({.function = "effect_volume_picture"},
                as_role(role, plan.picture(scheduling_format_any)),
                {.resources = {behind, light, transmission, deflection}, .records = {Record{lit.frame}}, .reach = {bends ? strayed() : Reach{}}});
        };
        seen(effect_volume_role_picture, stands ? drawn[0] : Resource::none, stands ? drawn[1] : Resource::none);
        seen(effect_volume_role_bent, Resource::none, Resource::none);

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
        std::vector<scheduling_resource> outputs(2UZ);
        std::ranges::transform(
            results, std::back_inserter(outputs), [&](const Slices& result) { return averages || result.content.extent[0] == 0U ? result.content : as_role(result.roles[0], result.content); });
        const auto froxels = marched(outputs, {Resource::none, Resource::none}, {slices[0], slices[1]}, cost + (arriving ? static_cast<float>(scene.view.slices) * searched : 0.0F));
        std::ranges::for_each(std::views::zip(results, froxels | std::views::drop(2)) | std::views::filter([&](const auto& row) { return averages && plan.wants(std::get<0>(row).roles[0]); }),
            [&](const auto& row) { averaged(plan, scene, lit.frame.view.froxels, std::get<1>(row), std::get<0>(row)); });
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto effect_volume_plan(const effect_volume_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

extern "C" auto effect_volume_froxels(const effect_volume_scene* scene) noexcept -> effect_froxels { return froxels_of(*scene, stated_volumes(*scene)); }

}
