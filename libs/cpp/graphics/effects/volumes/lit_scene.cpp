#include "lit_scene.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/effects/particles/sprites.h"
#include "graphics/effects/seen_scene.hxx"
#include "graphics/effects/volumes/fire.h"
#include "graphics/effects/volumes/froxels.h"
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
using scheduling::counted;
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

struct Prepared {
    Resource matter{};
    Resource glow{};
    Resource emitters{};
    Resource sprites{};
    Resource sprite_count{};
    std::array<Resource, volume_stored_grids> grids{};
    std::array<Resource, effect_volume_most_filled> flames{};
    std::array<Resource, effect_volume_most_filled> depths{};
};

struct Slices {
    std::array<effect_volume_role, 2> roles;
    scheduling_resource content;
};

struct Lit_scene {
    std::vector<effect_volume> volumes;
    std::array<Volume_places, effect_volume_most> places{};
    std::vector<std::uint32_t> fires;
    std::uint32_t filled{};
    scheduling_constant flames;
    std::uint32_t sprites;
    std::span<const shading_light> lamps;
    std::span<const shading_light_mask> masks;
    std::span<const effect_volume_shade> shades;
    Volume_frame frame;

    explicit Lit_scene(const effect_volume_scene& scene, bool wide);
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BOXES]

auto cells_of(const packed_float3& size, std::uint32_t count, std::uint32_t multiple = 1U) -> std::array<std::uint32_t, 3> {
    const auto longest = std::max({size.x, size.y, size.z});
    const auto along = [&](float side) {
        const auto wanted = static_cast<std::uint32_t>(std::ceil(double{side} * count / double{longest} - 1e-3));
        return wanted <= 1U ? 1U : (wanted + multiple - 1U) / multiple * multiple;
    };
    return {along(size.x), along(size.y), along(size.z)};
}

auto room_of(const effect_flame& flame) -> packed_float3 {
    const auto farthest = 1.0F + (1.0F + effect_flame_root_swing) * flame.turbulence + effect_flame_sheet_reach * flame.sheet;
    const auto risen = flame.height * farthest;
    const auto spread = flame.width * (std::sqrt(farthest) + 2.0F * flame.sway * farthest);
    return {.x = spread + 2.0F * std::abs(flame.lean.x) * risen, .y = risen, .z = spread + 2.0F * std::abs(flame.lean.y) * risen};
}

auto boxed(const effect_volume& volume) -> effect_volume {
    const auto inferred = [&] {
        auto box = volume;
        const bool flaming = volume.form == effect_volume_form_flame;
        box.size = flaming ? room_of(volume.flame) : volume.density.extent;
        box.place = flaming ? volume.place : volume.density.place;
        return box;
    };
    return volume.size.x == 0.0F && volume.size.y == 0.0F && volume.size.z == 0.0F ? inferred() : volume;
}

auto stated_volumes(const effect_volume_scene& scene) { return borrowed(scene.volumes, std::min<std::size_t>(scene.volume_count, effect_volume_most)) | std::views::transform(boxed); }

auto froxels_of(const effect_volume_view& view, const std::ranges::input_range auto& volumes) -> effect_froxels {
    const auto& eye = view.camera.camera.view_to_world.rows[3];
    const auto farthest = [&](float held, const effect_volume& volume) {
        const auto& corner = volume.place.origin;
        return std::max(held, std::hypot(corner.x - eye.x, corner.y - eye.y, corner.z - eye.z) + std::hypot(volume.size.x, volume.size.y, volume.size.z));
    };
    return view.froxels.reach > 0.0F ? view.froxels : effect_froxels{.reach = std::ranges::fold_left(volumes, 0.0F, farthest), .growth = view.froxels.growth};
}

auto billows(const effect_volume& volume) -> bool { return volume.form == effect_volume_form_filled && volume.billows.turbulence > 0.0F; }

// --- [FIRES]

auto burns(const effect_volume& volume) -> bool {
    const auto& own = volume.medium.emission;
    return volume.form != effect_volume_form_filled || volume.temperature.picture.slot != 0U || volume.burning.picture.slot != 0U || std::max({own.x, own.y, own.z}) > 0.0F;
}

auto likeness(const effect_volume& volume) -> std::uint64_t {
    auto kind = volume;
    kind.place = volume.form == effect_volume_form_flame ? field_placement{} : volume.place;
    kind.flame.seed = {};
    return scheduling::Digest{}.add(std::as_bytes(std::span{&kind, 1UZ})).value();
}

// --- [SCENE]

Lit_scene::Lit_scene(const effect_volume_scene& scene, bool wide)
    : volumes{std::from_range, stated_volumes(scene)},
      flames{scheduling::constant(volume_flames_constant, std::ranges::contains(volumes, effect_volume_form_flame, &effect_volume::form))},
      sprites{scene.sprite_capacity},
      lamps{borrowed(scene.lamps, scene.lamp_count)},
      masks{borrowed(scene.masks, scene.mask_count)},
      shades{borrowed(scene.shades, scene.shade_count)},
      frame{
          .view = scene.view,
          .seen = wide && scene.whole.camera.lens.width != 0U ? scene.whole : scene.view.camera,
          .volumes = 0U,
          .lamps = scene.lamp_count,
          .masks = scene.mask_count,
          .shades = scene.shade_count,
          .distant = 0U,
          .burning = 0U,
          .sun = scene.view.up
      } {
    frame.view.froxels = froxels_of(scene.view, volumes);
    std::erase_if(volumes, [](const effect_volume& volume) static { return volume.amount <= 0.0F && !burns(volume); });
    const auto sources = std::ranges::stable_partition(volumes, [](const effect_volume& volume) static { return volume.form == effect_volume_form_filled; });
    filled = static_cast<std::uint32_t>(volumes.size() - sources.size());
    frame.volumes = static_cast<std::uint32_t>(volumes.size());
    std::ranges::for_each(std::views::indices(filled), [&](std::uint32_t index) { places[index].cells = index + 1U; });
    std::array<std::uint64_t, effect_volume_most> kinds{};
    const auto burning = [&](std::uint32_t index) { return burns(volumes[index]); };
    std::ranges::for_each(std::views::indices(frame.volumes) | std::views::filter(burning), [&](std::uint32_t index) {
        const auto kind = likeness(volumes[index]);
        const auto known = std::span{kinds}.first(fires.size());
        const auto met = std::ranges::find(known, kind);
        const auto slot = static_cast<std::size_t>(met - known.begin());
        kinds[slot] = kind;
        fires.resize(std::max(fires.size(), slot + 1UZ), index);
        places[index].fire = static_cast<std::uint32_t>(slot) + 1U;
    });
    frame.burning = std::uint32_t{!fires.empty()};
}

// --- [CONTENTS]

constexpr auto grid(scheduling_format format, const std::array<std::uint32_t, 3>& cells, std::uint32_t levels = 1U) -> scheduling_resource {
    return {.kind = scheduling_resource_kind_volume, .format = format, .extent = {cells[0], cells[1], cells[2]}, .levels = levels};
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
        const auto stands = [&](scheduling::Control_name control, const field_picture& field) {
            return given(control, effect_volume_role_grid, effect_volume_most_grids, field.picture.slot, row).and_then([&] {
                return field.picture.slot == 0U ? std::expected<void, scheduling_refusal>{}
                                                : every(within(control, field.extent.x, 0.0, greatest_finite, row),
                                                      within(control, field.extent.y, 0.0, greatest_finite, row),
                                                      within(control, field.extent.z, 0.0, greatest_finite, row),
                                                      within(control, field.first, 0U, 3U, row),
                                                      within(control, field.weight, 0U, 4U, row));
            });
        };
        const bool glows = volume.form == effect_volume_form_flame || volume.temperature.picture.slot != 0U;
        return every(within("volumes.size.x", volume.size.x, least_normal, greatest_finite, row),
            within("volumes.size.y", volume.size.y, least_normal, greatest_finite, row),
            within("volumes.size.z", volume.size.z, least_normal, greatest_finite, row),
            within("volumes.flame.width", volume.flame.width, volume.form == effect_volume_form_flame ? least_normal : 0.0, greatest_finite, row),
            within("volumes.flame.height", volume.flame.height, volume.form == effect_volume_form_flame ? least_normal : 0.0, greatest_finite, row),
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
        return every(scheduling::lamp_direction(lamp, row),
            shown("lamps.picture", lamp.picture, row),
            shown("lamps.profile", lamp.profile, row),
            within("lamps.mask_count", lamp.mask_count, 0U, 0U, row),
            within("lamps.masks", lamp.masks, 0U, 0U, row),
            within("lamps.emitter", lamp.emitter, 0U, 0U, row));
    };
    return every(within_limits(scene, view.slices, view.pixels, view.cells),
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
                return within("shades.lamp", shade.lamp, 0.0, static_cast<double>(lit.lamps.size()) - 1.0, row).and_then([&] {
                    return given("shades", effect_volume_role_shade, effect_volume_most_shades, row, row);
                });
            });
        });
}

// --- [SUPPLIED]

template <std::uint32_t Count, std::size_t Slots = Count>
auto supplied(Plan& plan, std::uint32_t first, scheduling_resource_kind kind = scheduling_resource_kind_plane) -> std::array<Resource, Slots> {
    std::array<Resource, Slots> resources{};
    const auto content = standing_whole({.kind = kind, .format = scheduling_format_any});
    std::ranges::for_each(std::views::indices(Count), [&](std::uint32_t index) { resources[index] = plan.supplied(first + index, content); });
    return resources;
}

auto lit_by(const Lit_scene& lit, std::span<const Resource> pictures) -> scheduling::Reads {
    std::vector lamps(std::from_range, lit.lamps);
    std::vector masks(std::from_range, lit.masks);
    std::vector<Handle> handles{};
    const auto named = [&](shading_texture_picture& picture, std::size_t record, std::size_t offset) {
        const auto number = std::exchange(picture, shading_texture_picture{}).handle;
        const auto texture = number == 0U ? std::nullopt : data::outcomes::at(pictures, number - 1U);
        handles.append_range(texture.transform([&](Resource resource) { return Handle{.record = record, .offset = offset, .texture = resource}; }));
    };
    std::ranges::for_each(std::views::indices(lamps.size()), [&](std::size_t index) {
        named(lamps[index].picture, 1UZ, index * sizeof(shading_light) + offsetof(shading_light, picture));
        named(lamps[index].profile, 1UZ, index * sizeof(shading_light) + offsetof(shading_light, profile));
    });
    std::ranges::for_each(std::views::indices(masks.size()), [&](std::size_t index) { named(masks[index].picture, 3UZ, index * sizeof(shading_light_mask) + offsetof(shading_light_mask, picture)); });
    return {.records = {Record{lit.frame}, listed(lamps, shading_light{}), listed(lit.shades, effect_volume_shade{}), listed(masks, shading_light_mask{})}, .handles = std::move(handles)};
}

auto joined(const std::ranges::input_range auto&... lists) -> std::vector<Resource> { return std::views::concat(lists...) | std::ranges::to<std::vector>(); }

// --- [PASSES]

auto prepare_grids(Plan& plan, const Lit_scene& lit, Resource matter) -> std::array<Resource, volume_stored_grids> {
    auto grids = supplied<effect_volume_most_grids, volume_stored_grids>(plan, effect_volume_role_grid, scheduling_resource_kind_volume);
    const auto readings = joined(grids, std::array{matter});
    std::ranges::for_each(std::views::indices(lit.filled), [&](std::uint32_t index) {
        const auto& volume = lit.volumes[index];
        const auto places = lit.places[index];
        const auto cells = cells_of(volume.size, volume.noise_cells);
        const auto noise = [&] {
            return plan.run({.function = "effect_volume_noise", .weight = volume.noise.octaves.detail + 1.0F},
                grid(scheduling_format_r32_float, cells),
                {.resources = readings, .records = {Record{index}, Record{lit.frame.view.up}}});
        };
        const auto surface = [&] {
            constexpr auto levels_read = volume_samples + 2U * std::tuple_size_v<decltype(cells)> + 1U;
            return plan.run(
                {.function = "effect_volume_surface", .weight = static_cast<float>(levels_read)}, grid(scheduling_format_rg16_float, cells), {.resources = readings, .records = {Record{index}}});
        };
        grids[places.noise() - 1U] = volume.variation > 0.0F ? noise() : Resource::none;
        grids[places.surface() - 1U] = billows(volume) ? surface() : Resource::none;
    });
    return grids;
}

auto prepare_glow(Plan& plan, const Lit_scene& lit) -> Resource {
    const auto count = static_cast<std::uint32_t>(lit.fires.size());
    const auto content = standing_whole(plane(scheduling_format_rgba32_float, effect_fire_temperatures, count * std::uint32_t{effect_fire_row_count}));
    const auto made = [&](Plan& apart) {
        std::array<Volume_fire, effect_volume_most_fires> rows{};
        std::ranges::transform(lit.fires, rows.begin(), [&](std::uint32_t index) { return Volume_fire{.fire = lit.volumes[index].fire, .medium = lit.volumes[index].medium}; });
        return apart.run({.function = "effect_fire_glow", .grid = {1U, count, 1U}, .unit = scheduling_unit_groups, .group = {effect_fire_temperatures, 1U, 1U}, .cut = scheduling_axis_flags_y},
            as_role(effect_volume_role_glow, content),
            {.records = {Record{std::span{rows}.first(count)}}});
    };
    return count == 0U ? Resource::none : plan.prepared(effect_volume_role_glow, content, made);
}

auto emission_of(Plan& plan, const Lit_scene& lit, const Prepared& held, std::uint32_t index) -> Resource {
    const auto cells = cells_of(lit.volumes[index].size, lit.frame.view.cells, volume_level_cells);
    const auto content = grid(scheduling_format_rgba32_float, cells, volume_levels);
    const auto emission = plan.scratch(content);
    const auto level = [&](std::uint32_t at) {
        auto extent = cells;
        std::ranges::transform(extent, extent.begin(), [at](std::uint32_t side) { return std::max(side >> at, 1U); });
        return grid(content.format, extent);
    };
    const auto stated = [&](const scheduling_pass& pass, const std::vector<Resource>& reads, std::vector<Record> records) {
        std::vector arguments{texture(0U, emission, scheduling_access_written, 1U)};
        std::ranges::for_each(reads, [&](Resource read) { arguments.push_back(plan.bound(arguments, read)); });
        plan.add(Plan::spread_over(pass, content), std::move(arguments), {.records = std::move(records)});
    };
    const auto shed = [&] {
        const auto light = plan.scratch(buffer<packed_float3>(std::uint64_t{cells[0]} * cells[1] * cells[2], true));
        plan.update(scheduling::grouped(plan, lit.sprites, scheduling_group_threads, held.sprite_count).over({.function = "effect_volume_sprites"}),
            light,
            scheduling::counting({.resources = {held.sprites, held.matter}, .records = {Record{lit.frame}, Record{index}, Record{cells}}}, lit.sprites, held.sprite_count));
        return light;
    };
    lit.volumes[index].form == effect_volume_form_sprites ? stated({.function = "effect_volume_sprites_emission"}, {shed(), held.matter}, {Record{index}})
                                                          : stated({.function = "effect_volume_emission", .weight = static_cast<float>(volume_samples)},
                                                                joined(std::array{held.glow}, held.grids, std::array{held.matter}),
                                                                {Record{lit.frame}, Record{index}});
    std::ranges::for_each(std::views::iota(1U, std::uint32_t{volume_levels}), [&](std::uint32_t at) {
        plan.add(
            Plan::spread_over({.function = "effect_volume_emission_level"}, level(at)), {texture(0U, emission, scheduling_access_written, at + 1U), texture(1U, emission, scheduling_access_read, at)});
    });
    return emission;
}

auto prepare_light(Plan& plan, const Lit_scene& lit) -> Prepared {
    const auto rows = std::max(lit.frame.volumes, 1U);
    const auto matter = plan.run(
        {.function = "effect_volume_matter", .grid = {rows, 1U, 1U}}, buffer<Volume_matter>(rows), {.records = {listed(lit.volumes, effect_volume{}), Record{std::span{lit.places}.first(rows)}}});
    Prepared held{
        .matter = matter,
        .glow = prepare_glow(plan, lit),
        .sprites = plan.supplied(effect_volume_role_sprites, buffer<effect_sprite>(lit.sprites)),
        .sprite_count = scheduling::bounded_count(plan, effect_volume_role_sprite_count, lit.sprites),
        .grids = prepare_grids(plan, lit, matter)
    };
    std::array<Resource, effect_volume_most_fires> emissions{};
    std::ranges::transform(lit.fires, emissions.begin(), [&](std::uint32_t index) { return emission_of(plan, lit, held, index); });
    held.emitters = plan.run({.function = "effect_volume_emitter", .grid = {rows, 1U, 1U}}, buffer<Volume_emitter>(rows), {.resources = joined(emissions, std::array{held.matter})});
    const bool burning = lit.frame.burning != 0U;
    const bool stored = lit.frame.view.stored != 0U;
    const auto readings = joined(std::array{held.glow}, held.grids, emissions, std::array{held.matter, held.emitters});
    std::ranges::for_each(std::views::indices(burning || stored ? lit.filled : 0U), [&](std::uint32_t index) {
        const auto cells = cells_of(lit.volumes[index].size, lit.frame.view.cells);
        const auto kept = grid(scheduling_format_rgba16_float, cells);
        const auto searched = static_cast<float>(lit.frame.view.shadow_samples * lit.filled);
        const auto made = plan.run({.function = "effect_volume_illumination", .weight = (4.0F * searched) + (burning ? 1160.0F : 0.0F)},
            std::array{burning ? kept : scheduling_resource{}, stored ? kept : scheduling_resource{}},
            {.resources = readings, .records = {Record{lit.frame}, Record{index}}, .constants = {lit.flames}});
        held.flames[index] = made[0];
        held.depths[index] = made[1];
    });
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
        const auto digits = format == scheduling_format_rgba32_float ? double{std::numeric_limits<float>::digits} : half_digits;
        auto stored = forgetting(content, until_faded(left, digits + std::numbers::log2e));
        stored.format = format;
        stored.role = role;
        return plan.kept(role, stored, any_size(stored));
    };
    const auto mean = kept(roles[0], content.format);
    const auto state = kept(roles[1], scheduling_format_rgba16_float);
    plan.update({.function = "froxels_accumulate", .weight = 64.0F},
        std::array{mean.next, state.next},
        {.resources = {drawn, mean.previous, state.previous}, .records = {Record{history}}},
        scheduling_access_written);
}

// --- [PLAN]

auto planned(const effect_volume_scene& scene, const scheduling_request& request, Lit_scene lit) -> std::expected<Plan, scheduling_refusal> {
    return accepted(scene, request, lit).transform([&] {
        const auto sun = std::ranges::find(lit.lamps, shading_light_shape_distant, &shading_light::shape);
        lit.frame.distant = sun == lit.lamps.end() ? 0U : static_cast<std::uint32_t>(sun - lit.lamps.begin()) + 1U;
        const auto& direction = sun == lit.lamps.end() ? scene.view.up : sun->center;
        const auto length = std::hypot(direction.x, direction.y, direction.z);
        lit.frame.sun = {.x = direction.x / length, .y = direction.y / length, .z = direction.z / length};
        Plan plan{request, effect_volume_role_picture};
        const auto surfaces = plan.supplied(effect_volume_role_depth);
        const auto beyond = plan.holds(effect_volume_role_whole_depth) ? given_whole(plan, effect_volume_role_whole_depth) : surfaces;
        const auto pictures = supplied<effect_volume_most_pictures>(plan, effect_volume_role_lamp);
        const auto drawn_depths = supplied<effect_volume_most_shades>(plan, effect_volume_role_shade);
        const auto held = prepare_light(plan, lit);
        auto shone = lit_by(lit, pictures);
        shone.resources = joined(std::array{surfaces, beyond, held.glow}, drawn_depths, held.grids, held.flames, held.depths, std::array{held.matter, held.emitters});
        shone.constants = {lit.flames};
        const auto searched = 1.0F + static_cast<float>(scene.view.shadow_samples * lit.filled) * (static_cast<float>(lit.frame.lamps) + (scene.view.stored != 0U ? 0.0F : 2.0F));
        const auto cost = static_cast<float>(scene.view.march.samples) * searched;

        const auto& contact = scene.view.contact;
        const bool cuts = scene.view.contact_reach > 0.0F && contact.thickness > contact.bias && contact.steps > 0U && !lit.lamps.empty();
        shone.reach = {Reach{}, cuts ? everywhere : Reach{}};
        const auto marched = [&](std::span<const scheduling_resource> outputs, const scheduling_resource& target, float weight) {
            return plan.run({.function = "effect_volume_light", .grid = {target.extent[0], target.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = weight}, outputs, shone);
        };

        const std::array<scheduling_resource, 5> pixels{
            as_role(effect_volume_role_light, plan.picture(scheduling_format_rgba32_float)), as_role(effect_volume_role_transmission, plan.picture(scheduling_format_rgba16_float))
        };
        const auto drawn = marched(pixels, pixels.front(), cost);
        const bool bends = scene.view.refractivity > 0.0F && std::ranges::any_of(lit.volumes, [](const effect_volume& volume) static { return volume.temperature.picture.slot != 0U; });
        const auto deflection = bends ? plan.run({.function = "effect_volume_deflection", .weight = 6.0F * static_cast<float>(scene.view.march.samples)},
                                            as_role(effect_volume_role_deflection, plan.picture(scheduling_format_rg16_float)),
                                            {.resources = joined(std::array{surfaces}, held.grids, std::array{held.matter}), .records = {Record{lit.frame}}, .reach = {Reach{}}})
                                      : Resource::none;
        const auto strayed = [&] {
            const auto& lens = scene.view.camera.camera.lens;
            const auto limit = effect_volume_bend_limit(scene.view.refractivity);
            return strayed_reach(lens, [&](packed_float2 pixel, packed_float2 way) { return effect_volume_bent(lens, scene.view.backdrop, pixel, packed_float2{limit * way.x, limit * way.y}); });
        };
        const auto reach = bends ? strayed() : Reach{};
        const bool stands = !lit.volumes.empty();
        const auto behind = plan.supplied(effect_volume_role_scene);
        const auto seen = [&](std::uint32_t role, Resource light, Resource transmission) {
            plan.output(
                {.function = "effect_volume_picture"}, as_role(role, plan.picture()), {.resources = {behind, light, transmission, deflection}, .records = {Record{lit.frame}}, .reach = {reach}});
        };
        seen(effect_volume_role_picture, stands ? drawn[0] : Resource::none, stands ? drawn[1] : Resource::none);
        seen(effect_volume_role_bent, Resource::none, Resource::none);

        const auto across = [&](std::uint32_t side) { return (side + scene.view.pixels - 1U) / scene.view.pixels; };
        const std::array slices{across(request.width), across(request.height), scene.view.slices};
        const bool averages = scene.accumulation.half_life > 0.0F;
        const bool arriving = plan.wants(effect_volume_role_froxel_fluence);
        const auto sliced = grid(scheduling_format_rgba32_float, slices);
        const std::array results{
            Slices{.roles = {effect_volume_role_froxel_light, effect_volume_role_froxel_light_state}, .content = sliced},
            Slices{.roles = {effect_volume_role_froxel_transmission, effect_volume_role_froxel_transmission_state}, .content = grid(scheduling_format_rgba16_float, slices)},
            Slices{.roles = {effect_volume_role_froxel_fluence, effect_volume_role_froxel_fluence_state}, .content = arriving ? sliced : scheduling_resource{}}
        };
        std::array<scheduling_resource, pixels.size()> outputs{};
        std::ranges::transform(results, std::span{outputs}.last(results.size()).begin(), [&](const Slices& result) {
            return averages || result.content.extent[0] == 0U ? result.content : as_role(result.roles[0], result.content);
        });
        std::ranges::fill(std::span{shone.resources}.first(2UZ), Resource::none);
        const auto froxels = marched(outputs, sliced, cost + (arriving ? static_cast<float>(scene.view.slices) * searched : 0.0F));
        const auto slices_drawn = std::span{froxels}.last(results.size());
        const auto retained = [&](std::size_t index) { return averages && plan.wants(results[index].roles[0]); };
        std::ranges::for_each(
            std::views::indices(results.size()) | std::views::filter(retained), [&](std::size_t index) { averaged(plan, scene, lit.frame.view.froxels, slices_drawn[index], results[index]); });
        return plan;
    });
}

auto planned(const effect_volume_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(counted("volume_count", scene.volume_count, scene.volumes != nullptr, effect_volume_most),
        counted("lamp_count", scene.lamp_count, scene.lamps != nullptr, effect_volume_most_lamps),
        counted("mask_count", scene.mask_count, scene.masks != nullptr, shading_light_most_masks),
        counted("shade_count", scene.shade_count, scene.shades != nullptr, effect_volume_most_shades))
        .and_then([&] { return planned(scene, request, Lit_scene{scene, includes(request.held, effect_volume_role_whole_depth)}); });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(effect_volume, effect_volume_scene, scene)

extern "C" auto effect_volume_froxels(const effect_volume_scene* scene) noexcept -> effect_froxels { return froxels_of(scene->view, stated_volumes(*scene)); }

}
