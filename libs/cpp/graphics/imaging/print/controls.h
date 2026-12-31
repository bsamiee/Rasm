#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#include "halftones.h"
#include "processes.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint mark_plates [[function_constant(imaging_plate_constant_marks)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Object_map {
    field_picture ids;

    template <typename Read>
    [[gnu::always_inline]] auto operator()(const Field_site at, const Read read) const -> Field_sample {
        const auto sampling = ids.sampling == field_sampling_fixed ? field_sampling_fixed : field_sampling_nearest;
        return with<&field_picture::sampling>(ids, sampling)(at, read);
    }
};

struct Plate_setting {
    uint choice;
    float dryness;
    float angle = INFINITY;
    float2 center = float2(INFINITY);
};

struct Plate_fields {
    const device imaging_print_process& process;
    const device uchar* chain;

    template <typename Value, typename Take>
    [[gnu::always_inline]] auto followed(const uint index, const float2 point, const float pitch, const Value plain, const Take take) const -> Value {
        const uint start = index * uint(sizeof(imaging_print_plate));
        const Field_site site(Surface_location{float3(point, 0.0F), float3(pitch, 0.0F, 0.0F), float3(0.0F, pitch, 0.0F)}, process.time);
        const auto pictures = Field_textures::behind(chain, float2(process.size), float2(process.place) - 0.5F * float2(process.size));
        return fields_read(chain, shared_fields(fields_form), site, pictures, plain, [&](const Value held, const auto read, const Field_sample found) __attribute__((always_inline)) {
            const device field_follower* const following = read.followers() + read.step().own;
            return fold(Steps<field_controls_limit>(uint(read.step().followers)), held, [&](const uint item, const Value previous) __attribute__((always_inline)) {
                const device field_follower& row = following[item];
                const field_control control = row.control(start);
                const auto chosen = [&](const uint last, const uint fallback) {
                    const auto sample = read.step().type == field_kind_picture ? read.template sampled<Object_map>(read.step().reach == field_reach_texel ? site : pictures.whole(site)) : found;
                    const float number = sample.routed(control.lane).value.x;
                    const field_knot_rows knots = control.response.knots;
                    const uint past = partition_point(0U, knots.count, [&](const uint knot) { return knots.first[knot].at <= number; });
                    const float rounded = metal::rint(knots.count > 0U ? knots.first[metal::subsat(past, 1U)].value.x : number);
                    return rounded >= 0.0F && rounded <= float(last) ? uint(rounded) : fallback;
                };
                const auto pair = [&](const uint first, const float2 before) {
                    const float2 answer = control(found).xy;
                    return control.offset > first ? float2(before.x, answer.x) : control.lanes > 1U ? answer : float2(answer.x, before.y);
                };
                return take(previous, control.offset, chosen, pair, [&] { return control(found).x; });
            });
        });
    }

    [[gnu::noinline]] auto at(const uint index, const float2 point, const float pitch) const -> Plate_setting {
        const device imaging_print_plate& plate = print_plates(process)[index];
        const Plate_setting plain{plate.choice, plate.press.dryness};
        const auto take = [&](const Plate_setting previous, const uint offset, const auto chosen, const auto pair, const auto number) __attribute__((always_inline)) {
            constexpr uint center = __builtin_offsetof(imaging_print_plate, screen.center);
            return offset == __builtin_offsetof(imaging_print_plate, choice)          ? with<&Plate_setting::choice>(previous, chosen(process.alternatives, 0U))
                   : offset == __builtin_offsetof(imaging_print_plate, press.dryness) ? with<&Plate_setting::dryness>(previous, metal::saturate(number()))
                   : offset == __builtin_offsetof(imaging_print_plate, screen.angle)  ? with<&Plate_setting::angle>(previous, number())
                   : offset - center < sizeof(packed_float2)                          ? with<&Plate_setting::center>(previous, pair(center, previous.center))
                                                                                      : previous;
        };
        return fields_form == field_chain_form_none ? plain : followed(index, point, pitch, plain, take);
    }

    [[gnu::noinline]] auto shape(const uint index, const float2 point, const float pitch, const imaging_screen_mark plain) const -> imaging_screen_mark {
        return followed(index, point, pitch, plain, [](const imaging_screen_mark previous, const uint offset, const auto chosen, const auto pair, const auto number) __attribute__((always_inline)) {
            constexpr uint size = __builtin_offsetof(imaging_print_plate, screen.mark.size);
            return offset == __builtin_offsetof(imaging_print_plate, screen.mark.outline)
                       ? with<&imaging_screen_mark::outline>(previous, imaging_mark_outline(chosen(uint(imaging_mark_outline_heart), uint(previous.outline))))
                   : offset == __builtin_offsetof(imaging_print_plate, screen.mark.turn) ? with<&imaging_screen_mark::turn>(previous, number())
                   : offset - size < sizeof(packed_float2)                               ? with<&imaging_screen_mark::size>(previous, metal::clamp(pair(size, float2(previous.size)), 0.0F, 8.0F))
                                                                                         : previous;
        });
    }

    template <typename Tone>
    [[gnu::always_inline]] auto edge(const uint index,
        const float2 point,
        const float pitch,
        const Tone tone,
        const metal::texture2d<float, metal::access::read> thresholds,
        const metal::texture2d<float, metal::access::read> mark,
        const metal::texture2d<float, metal::access::sample> bends,
        const thread metal::array<shading_texture_table, 4 * imaging_screen_tile_fields>& guides) const -> float {
        const Plate_setting setting = at(index, point, pitch);
        const uint which = screen_index(process, index, setting.choice);
        const imaging_print_screen selected = screen_at(process, which);
        const float angle = metal::isfinite(setting.angle) ? setting.angle : selected.angle;
        const float2 center = metal::select(float2(selected.center), setting.center, metal::isfinite(setting.center));
        const imaging_print_screen screen = with<&imaging_print_screen::angle, &imaging_print_screen::center>(selected, angle, center);
        const float2 size(process.size);
        const float2 origin(process.place);
        const float2 turn = bearing(angle - selected.angle);
        const uint draw = branch(seeded(process.screen), index);
        const uint field = 4U * metal::min(screen.field, uint(imaging_screen_tile_fields) - 1U);
        const bool follows = screen.layout == imaging_screen_layout_form && !metal::is_null_texture(guides[field]);
        const bool swings = follows && screen.wave.amplitude > 0.0F && !metal::is_null_texture(guides[field + 2U]);
        const float2 pixel = 1.0F / size;
        const auto located = [&](const float2 site) __attribute__((always_inline)) {
            const Screen_bend bend = screen_bend(bends, size, site - origin);
            const float2 uv = ((site - center) * rotation(turn) - origin) / size + 0.5F;
            const Solved_rows rows = follows ? solved_rows(guides[field], guides[field + 1U], uv, pixel, screen.lattice.stagger) : Solved_rows{};
            const Ruled_place swell = swings ? solved_rows(guides[field + 2U], guides[field + 3U], uv, pixel, 0.0F).place : Ruled_place{};
            return Screen_bend{bend.shift * screen.bend, bend.rates * screen.bend, rows, {guides[field], guides[field + 1U], rows.place, float2(0.0F), uv, pixel, screen.lattice.stagger}, swell, turn};
        };
        const Screen_bend bent = located(point);
        const bool varied = fields_form != field_chain_form_none && (mark_plates & (1U << index)) != 0U;
        const auto drawn = [&](const Screen_names& names, const float2 middle, const Plate_tone level) __attribute__((always_inline)) {
            const bool solved = names.followed();
            const auto offset = [&](const Screen_place place, const float2 distance) {
                const float2 move = ruled_offset(place.along, place.across, distance);
                return solved ? rotation(turn) * move : move;
            };
            const bool curved = solved || screen.layout == imaging_screen_layout_rays || screen.layout == imaging_screen_layout_rings || screen.wave.amplitude > 0.0F || screen.wander.amplitude > 0.0F
                                || (metal::abs(screen.bend) > 0.0F && !metal::is_null_texture(bends));
            const auto straight = [&] {
                const float2 cell = middle - float2(screen.phase);
                const float2 row(cell.x + screen.lattice.stagger * cell.y, screen.lattice.aspect * cell.y);
                return center + rotation(angle) * (row * (meters_per_inch / screen.ruling));
            };
            const float2 first = curved || metal::abs(screen.relief) > 0.0F ? point + offset(names.place, middle - names.place.cell) : straight();
            const float2 site = fold(Steps<3U>(curved ? 3U : 0U), first, [&](const uint, const float2 here) __attribute__((always_inline)) {
                const Screen_bend beside = located(here);
                const auto placed = screen.place(here, level, draw, beside);
                const float sense = solved && metal::dot(beside.rows.place.across, bent.rows.place.across) < 0.0F ? -1.0F : 1.0F;
                const float2 delta = sense < 0.0F ? 2.0F * float2(screen.phase) + 1.0F - middle - placed.cell : middle - placed.cell;
                return here + offset(placed, solved ? delta - metal::rint(delta) : delta);
            });
            return shape(index, site, pitch, screen.mark);
        };
        return exposed_edge(print_plates(process)[index], screen, thresholds, mark, which, tone, point, pitch, draw, bent, process.separation.gain_compensation, varied, drawn);
    }
};

#endif
