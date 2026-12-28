#include <metal_stdlib>

#include "controls.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "halftones.h"
#include "inks.h"
#include "paper.h"
#include "processes.h"
#include "variation.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant metal::sampler bounded_picture(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);

// --- [TYPES] ---------------------------------------------------------------------------

struct Plate_steps {
    const device imaging_print_plate* plates;
    uint count;

    auto lead(const uint index) const -> uint {
        const uint shared = plates[index].shared;
        return fold(Steps<imaging_plate_limit_count>(shared > 0U ? index : 0U), index, [&](const uint at, const uint held) {
            return held == index && plates[at].tones == imaging_plate_source_color && plates[at].shared == shared ? at : held;
        });
    }

    template <typename Step>
    auto each_color(const float start, const Step step) const -> float {
        return fold(Steps<imaging_plate_limit_count>(count), start, [&](const uint index, const float held) { return plates[index].tones == imaging_plate_source_color ? step(index, held) : held; });
    }
};

struct Separation {
    Plate_steps job;
    metal::texture2d<float, metal::access::read> inks;
    Band_spectrum paper;
    float3 white;
    float spread;
    float compensation;

    auto film(const uint index, const float tone) const -> float2 {
        const device imaging_print_plate& plate = job.plates[index];
        return float2(spread_tone(plate.screen, plate.press.area(tone), compensation * plate.press.spread), plate.press.deepened(tone));
    }

    template <typename Tones>
    auto covered(const Tones tones) const -> float {
        return 1.0F - job.each_color(1.0F, [&](const uint index, const float open) { return open * (1.0F - tones(index)); });
    }

    template <typename Tones>
    auto tone(const uint index, const Tones tones, const float cover) const -> float {
        const device imaging_print_plate& plate = job.plates[index];
        switch (plate.tones) {
        case imaging_plate_source_color:
            return tones(index);
        case imaging_plate_source_inks:
            return curved(plate.curve, cover);
        case imaging_plate_source_artwork:
            return 0.0F;
        case imaging_plate_source_sheet:
            return curved(plate.curve, 1.0F);
        }
    }

    template <typename Tones>
    auto stacked(const Tones tones) const -> float3 {
        const float cover = covered(tones);
        const Printed_light light = fold(Steps<imaging_plate_limit_count>(job.count), Laid_inks{}, [&](const uint index, const Laid_inks& held) __attribute__((always_inline)) {
            const device imaging_print_plate& plate = job.plates[index];
            const float2 laid = film(index, tone(index, tones, cover));
            const Laid_ink ink = laid_ink(plate, solved_ink(inks, index), held.near, laid.x, laid.y);
            return Laid_inks{ink_over(held.light, ink, ink, plate.screen.contrast(spread)), ink.wet};
        }).light;
        return safe_div(printed_reflectance(paper, light).color(), white);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SEPARATIONS]

inline auto curve_level(const imaging_plate_curve curve, const float tone) -> float {
    return curve.full > curve.onset ? metal::mix(curve.onset, curve.full, metal::powr(metal::saturate(tone), metal::exp2(curve.lift))) : tone;
}

inline auto constrained(const metal::float3x3 normal, const float4 edge, const float3 residual, const float short_ink) -> float4 {
    const metal::float3x3 cofactors(metal::cross(normal[1], normal[2]), metal::cross(normal[2], normal[0]), metal::cross(normal[0], normal[1]));
    const metal::float3x3 inverse = metal::transpose(cofactors) * (1.0F / metal::dot(normal[0], cofactors[0]));
    const float3 turned = inverse * edge.xyz;
    const float held = edge.w > 0.0F ? (short_ink - metal::dot(turned, residual)) / metal::max(edge.w - metal::dot(turned, edge.xyz), FLT_EPSILON) : 0.0F;
    return float4(inverse * residual - turned * held, held);
}

inline auto plate_tone(const device imaging_print_plate& plate, const float solved, const float alpha, const metal::texture2d_array<float, metal::access::sample> artwork, const float2 uv) -> float {
    switch (plate.tones) {
    case imaging_plate_source_color:
    case imaging_plate_source_inks:
        return solved * alpha;
    case imaging_plate_source_artwork:
        return metal::is_null_texture(artwork) ? 0.0F : curved(plate.curve, metal::saturate(artwork.sample(smooth, uv, plate.channel / 4U)[plate.channel % 4U]));
    case imaging_plate_source_sheet:
        return solved;
    }
}

// --- [MARKS]

template <typename Tone>
inline auto brush_loss(const device imaging_print_press& press, const float dryness, const float2 point, const Tone tone) -> float {
    constexpr uint bands = 5U;
    const float edge = 0.5F * tone(point);
    const float2 along = bearing(press.streaks.angle);
    const auto distance = [&](const float2 way) {
        constexpr uint probes = 2U * bands;
        const auto next = [&](const uint index, const Crossing<float>) { return press.brush * (float(index + 1U) / float(probes)); };
        const auto gap = [&](const float away, const float) { return tone(point + away * way) - edge; };
        const auto found = first_crossing<6U>(Steps<probes>(), Crossing<float>{0.0F, 0.0F, edge}, next, gap);
        return found.met ? 0.5F * (found.before + found.at) : press.brush;
    };
    const auto span = [&](const float2 direction) {
        const float first = distance(direction);
        const float last = distance(-direction);
        return float2(first + last, metal::min(first, last));
    };
    const float2 across = span(float2(-along.y, along.x));
    const float2 down = span(along);
    const float2 stroke = down.x < across.x ? down : across;
    const float side = 2.0F * stroke.y / metal::min(stroke.x, press.brush);
    const uint band = metal::min(uint(side * float(bands)), bands - 1U);
    const auto stated = [&](const imaging_brush_profile profile) {
        const float4 sides(profile.sides);
        return float2((metal::dot(sides, float4(1.0F)) + profile.middle) / float(bands), band < bands - 1U ? sides[band] : profile.middle);
    };
    const float2 thinning = stated(press.thinning);
    const float2 depleted = stated(press.depleted);
    const float2 low = dryness < thinning.x ? float2(0.0F) : dryness < depleted.x ? thinning : depleted;
    const float2 high = dryness < thinning.x ? thinning : dryness < depleted.x ? depleted : float2(1.0F);
    return metal::mix(low.y, high.y, linearstep(low.x, high.x, dryness));
}

inline auto marks_edge(const imaging_plate_marks marks, const float2 half_trim, const float2 point) -> float {
    const float2 beyond = metal::abs(point) - half_trim;
    const auto line = [&](const float across, const float from, const float to, const float along) {
        return metal::max(metal::abs(across) - 0.5F * marks.width, metal::max(from - along, along - to));
    };
    const auto cropped = [&] {
        const float reach = marks.distance + marks.length;
        return metal::min(line(beyond.y, marks.distance, reach, beyond.x), line(beyond.x, marks.distance, reach, beyond.y));
    };
    const auto targeted = [&] {
        const float away = marks.distance + 1.5F * marks.target;
        const auto target = [&](const float2 offset) __attribute__((always_inline)) {
            const float ring = metal::abs(metal::length(offset) - 0.6F * marks.target) - 0.5F * marks.width;
            const float2 arms = metal::abs(offset);
            return metal::min(ring, metal::min(line(arms.y, 0.0F, marks.target, arms.x), line(arms.x, 0.0F, marks.target, arms.y)));
        };
        return metal::min(target(float2(beyond.x - away, point.y)), target(float2(point.x, beyond.y - away)));
    };
    return metal::min(marks.length > 0.0F ? cropped() : INFINITY, marks.target > 0.0F ? targeted() : INFINITY);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SEPARATIONS]

[[host_name("imaging_separation_table")]] [[kernel]] void separation_table(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> inks [[texture(1)]],
    metal::texture2d<float, metal::access::read> coarser [[texture(2)]],
    const device uchar* const printing [[buffer(0)]]) {
    const device imaging_print_process& process = print_process(printing);
    constexpr uint opening_rounds = 24U;
    constexpr uint refining_rounds = 6U;
    const uint2 position = grid_position();
    const imaging_print_separation settings = process.separation;
    const uint count = process.count;
    const uint groups = print_groups(process);
    const uint side = output.get_height() / groups;
    const device imaging_print_plate* const plates = print_plates(process);
    const Plate_steps job{plates, count};
    const Band_spectrum paper = sheet_bands(process.stock);
    const Separation press{job, inks, paper, paper.color(), process.stock.spread, settings.gain_compensation};
    const float limit = metal::max(settings.ink_limit, 0.0F);

    const auto leads = collected<imaging_plate_limit_count>([&](const uint index) { return index < count && plates[index].tones == imaging_plate_source_color ? job.lead(index) : index; });

    const auto kept_within = [&](const auto tones) {
        const float2 totals = fold(Steps<imaging_plate_limit_count>(count), float2(0.0F), [&](const uint index, const float2 held) {
            const bool dark = plates[index].neutral > 0.0F;
            return plates[index].tones == imaging_plate_source_color ? held + tones(index) * float2(float(dark), float(!dark)) : held;
        });
        return float2(metal::min(1.0F, safe_div(limit, totals.x, 1.0F)), metal::saturate(safe_div(limit - metal::min(totals.x, limit), totals.y, 1.0F)));
    };
    const auto within = [&](const auto tones) {
        const float2 kept = kept_within(tones);
        return [=](const uint index) { return tones(index) * (plates[index].neutral > 0.0F ? kept.x : kept.y); };
    };
    const float darkest = metal::max(luminance(press.stacked(within([](const uint) { return 1.0F; }))), 0.0F);

    const float3 coded = float3(uint3(position.x % side, position.x / side, position.y)) / float(side - 1U);
    const float3 wanted = coded * coded;
    const float3 target = metal::mix(metal::mix(float3(darkest), float3(1.0F), wanted), safe_div(wanted, press.white), settings.absolute);
    const float3 goal = rgb_to_oklab(target);
    const float neutral = metal::saturate(safe_div(1.0F - metal::sqrt(metal::saturate(metal::max3(target.r, target.g, target.b))), 1.0F - metal::sqrt(metal::saturate(darkest))));
    const auto start = [&](const uint index) { return curve_level(plates[index].curve, neutral * plates[index].neutral); };

    metal::array<float, imaging_plate_limit_count> levels;
    const bool opening = metal::is_null_texture(coarser);
    const auto coarse = [&](const uint block) { return opening ? float4(0.0F) : separated(wanted, coarser, coarser.get_height() / groups, block); };
    fold_plates(process, 0U, coarse, [&](const uint index, const uint lane, const float4 tones, const uint set) {
        levels[index] = opening ? start(index) : curve_level(plates[index].curve, tones[lane]);
        return set + 1U;
    });
    const auto tones = [&](const uint index) { return curved(plates[index].curve, levels[leads[index]]); };

    const auto leading = [&](const uint index) { return plates[index].tones == imaging_plate_source_color && leads[index] == index; };
    const auto inked = [&](const auto laid) { return job.each_color(0.0F, [&](const uint index, const float held) { return held + laid(index); }); };

    const auto refined = [&](const uint) {
        constexpr float step = 0x1p-7F;
        constexpr float damping = 0.5F;
        constexpr float hardness = 1.0e-6F;
        const float3 seen = press.stacked(tones);
        const float total = inked(tones);
        const float3 roots = metal::precise::powr(metal::max(metal::abs(rgb_to_cones(seen)), 0x1p-20F), 1.0F / 3.0F);
        const auto perceived = [&](const float3 change) { return float3(shading_oklab_of_cones(packed_float3(rgb_to_cones(change) / (3.0F * roots * roots)))); };
        const auto moved = [&](const uint lead, const float level) {
            return [&, lead, level](const uint index) { return curved(plates[index].curve, leads[index] == lead ? level : levels[leads[index]]); };
        };
        metal::array<float4, imaging_plate_limit_count> changes;
        each(Steps<imaging_plate_limit_count>(count), [&](const uint index) {
            const auto changed = [&] {
                const float2 span(metal::max(levels[index] - step, 0.0F), metal::min(levels[index] + step, 1.0F));
                const auto less = moved(index, span.x);
                const auto more = moved(index, span.y);
                return float4(perceived(press.stacked(more) - press.stacked(less)), inked(more) - inked(less)) / (span.y - span.x);
            };
            changes[index] = leading(index) ? changed() : float4(0.0F);
        });

        const auto solved = [&](const bool full, const auto open) {
            struct System {
                metal::float3x3 normal;
                float4 edge;
                float3 residual;
                float short_ink;
            };

            const float economy = metal::max(settings.economy, 1.0e-5F);
            const System system = fold(Steps<imaging_plate_limit_count>(count),
                System{metal::float3x3(economy), float4(0.0F, 0.0F, 0.0F, hardness), goal - rgb_to_oklab(seen), limit - total},
                [&](const uint index, const System held) {
                    const float4 change = leading(index) && open(index) ? changes[index] : float4(0.0F);
                    const float strayed = levels[index] - start(index);
                    return System{
                        held.normal + metal::float3x3(change.xyz * change.x, change.xyz * change.y, change.xyz * change.z),
                        held.edge + change * change.w,
                        held.residual + change.xyz * strayed,
                        held.short_ink + change.w * strayed
                    };
                });
            const float4 correction = constrained(system.normal, full ? system.edge : float4(0.0F), system.residual, system.short_ink);
            return [&, correction](const uint index) { return start(index) + metal::dot(correction, changes[index]); };
        };
        const auto every = [](const uint) { return true; };
        const auto reached = [&](const auto next) {
            return total + fold(Steps<imaging_plate_limit_count>(count), 0.0F, [&](const uint index, const float held) {
                return leading(index) ? held + changes[index].w * (metal::saturate(next(index)) - levels[index]) : held;
            });
        };
        const auto free = solved(false, every);
        const bool full = reached(free) > limit;
        const auto held_open = [&](const uint index) {
            const float next = free(index);
            return !((levels[index] <= 0.0F && next < 0.0F) || (levels[index] >= 1.0F && next > 1.0F));
        };
        const auto bounded = solved(full, held_open);
        metal::array<float, imaging_plate_limit_count> next;
        each(Steps<imaging_plate_limit_count>(count), [&](const uint index) { next[index] = held_open(index) ? metal::saturate(metal::mix(levels[index], bounded(index), damping)) : levels[index]; });
        each(Steps<imaging_plate_limit_count>(count), [&](const uint index) { levels[index] = leading(index) ? next[index] : levels[index]; });
    };
    each(Steps<opening_rounds>(opening ? opening_rounds : refining_rounds), refined);

    const auto limited = within(tones);
    const float cover = press.covered(limited);
    each(Steps<(imaging_plate_limit_count + 3U) / 4U>(groups), [&](const uint group) {
        output.write(plate_lanes(process, group, 0.0F, [&](const uint index, const uint) { return press.tone(index, limited, cover); }), uint2(position.x, side * group + position.y));
    });
}

[[kernel]] void imaging_plate_separations(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> films [[texture(2)]],
    metal::texture2d_array<float, metal::access::sample> artwork [[texture(3)]],
    const device uchar* const printing [[buffer(0)]]) {
    const device imaging_print_process& process = print_process(printing);
    const uint3 position = grid_index();
    const float2 uv = graphics::shading::sample_position(position.xy) / float2(texture_extent(output));
    const float4 color = metal::is_null_texture(picture) ? float4(0.0F) : unpremultiply(picture.sample(smooth, uv));
    const float alpha = metal::saturate(color.a);
    const float4 solved = separated(color.rgb, films, imaging_separation_table_side, position.z);
    const auto toned = [&](const uint index, const uint lane) {
        const device imaging_print_plate& plate = print_plates(process)[index];
        return plate.tinted(plate_tone(plate, solved[lane], alpha, artwork, uv));
    };
    output.write(plate_lanes(process, position.z, 0.0F, toned), position.xy, position.z);
}

[[kernel]] void imaging_plate_traps(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> separations [[texture(1)]],
    metal::texture2d<float, metal::access::read> inks [[texture(2)]],
    const device uchar* const printing [[buffer(0)]]) {
    const device imaging_print_process& process = print_process(printing);
    constexpr uint taps = 16U;
    const uint3 position = grid_index();
    const device imaging_print_plate* const plates = print_plates(process);
    const float2 uv = graphics::shading::sample_position(position.xy) / float2(texture_extent(output));
    const auto toned = [&](const float2 step, const uint group) { return separations.sample(smooth, uv + step / float2(process.size), group); };
    const auto around = [](const uint tap) { return bearing(math_tau * float(tap) / float(taps)); };
    const float4 own = toned(float2(0.0F), position.z);

    const auto darkness = [&](const float2 step) {
        const auto tones_at = [&](const uint group) { return toned(step, group); };
        return fold_plates(process, 0.0F, tones_at, [&](const uint index, const uint lane, const float4 tones, const float held) {
            return plates[index].tones == imaging_plate_source_color ? held + tones[lane] * inks.read(uint2(imaging_ink_table_facing, index)).w : held;
        });
    };
    const float trap = process.separation.trap;
    const auto trapped = [&] {
        const float dark = darkness(float2(0.0F));
        return fold(Steps<taps>(), own, [&](const uint tap, const float4 held) {
            const float2 step = trap * around(tap);
            return darkness(step) < dark ? metal::max(held, toned(step, position.z)) : held;
        });
    };
    const float4 under = trap > 0.0F ? trapped() : own;

    const auto grown = [&](const uint index, const uint lane) {
        const auto reached = [&](const float growth) {
            return fold(Steps<taps>(), own[lane], [&](const uint tap, const float held) {
                const float tone = toned(growth * around(tap), position.z)[lane];
                return growth > 0.0F ? metal::max(held, tone) : metal::min(held, tone);
            });
        };
        return plates[index].growth != 0.0F ? reached(plates[index].growth) : plates[index].tones == imaging_plate_source_color ? under[lane] : own[lane];
    };
    output.write(plate_lanes(process, position.z, 0.0F, grown), position.xy, position.z);
}

[[kernel]] void imaging_overprint_chart(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> inks [[texture(1)]], const device uchar* const printing [[buffer(0)]]) {
    const device imaging_print_process& process = print_process(printing);
    const uint2 position = grid_position();
    const uint combination = position.y * output.get_width() + position.x;
    const auto over = [&](const uint index, const Laid_inks& held) __attribute__((always_inline)) {
        const device imaging_print_plate& plate = print_plates(process)[index];
        const bool printed = index < 32U && ((combination >> index) & 1U) != 0U;
        const auto laid = [&]() __attribute__((always_inline)) {
            const Laid_ink ink = laid_ink(plate, solved_ink(inks, index), held.near, 1.0F - plate.press.land, 1.0F);
            return Laid_inks{ink_over(held.light, ink, ink, 0.0F), ink.wet};
        };
        return printed ? laid() : held;
    };
    const Printed_light light = fold(Steps<imaging_plate_limit_count>(process.count), Laid_inks{}, over).light;
    output.write(float4(printed_reflectance(sheet_bands(process.stock), light).color(), 1.0F), position);
}

// --- [SETTER]

[[kernel]] void imaging_plate_bits(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> separations [[texture(1)]],
    metal::texture2d<float, metal::access::read> thresholds [[texture(2)]],
    metal::texture2d_array<float, metal::access::sample> dots [[texture(3)]],
    metal::texture2d<float, metal::access::sample> bends [[texture(4)]],
    metal::texture2d_array<float, metal::access::sample> labels [[texture(5)]],
    metal::array<metal::texture2d<float, metal::access::read>, imaging_screen_tile_fields> stripes [[texture(6)]],
    metal::array<metal::texture2d<float, metal::access::read>, imaging_screen_tile_fields> waves [[texture(14)]],
    metal::array<metal::texture2d<float, metal::access::read>, imaging_screen_tile_fields> swells [[texture(22)]],
    metal::array<metal::texture2d<float, metal::access::read>, imaging_screen_tile_fields> swell_waves [[texture(30)]],
    metal::texture2d<float, metal::access::read> mark [[texture(38)]],
    const device uchar* const printing [[buffer(0)]],
    const device uchar* fields [[buffer(1)]],
    constant imaging_plate_setter& setter [[buffer(2)]]) {
    const device imaging_print_process& process = print_process(printing);
    constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::nearest);
    constexpr uint patches = 11U;
    const uint3 position = grid_index();
    const uint index = position.z;
    const imaging_plate_marks marks = setter.marks;
    const float2 half_trim = 0.5F * float2(setter.trim);
    const float pitch = meters_per_inch / setter.resolution;
    const uint columns = imaging_plate_setter_extent(setter).columns;
    const bool mirrored = (uint(setter.flags) & uint(imaging_setter_flags_mirrored)) != 0U;
    const bool reversed = (uint(setter.flags) & uint(imaging_setter_flags_reversed)) != 0U;

    const auto screened = [&](const float2 point, const auto tone) {
        return Plate_fields{process, fields}.edge(index, point, pitch, tone, thresholds, mark, bends, stripes, waves, swells, swell_waves) < 0.0F;
    };
    const auto pictured = [&](const float2 point) {
        const float2 uv = picture_place(process, point);
        const auto tone = [&](const float2 at) { return separations.sample(smooth, picture_place(process, at), index / 4U)[index % 4U]; };
        const bool inside = metal::all(uv >= 0.0F && uv < 1.0F);
        return inside && (metal::is_null_texture(dots) ? screened(point, tone) : dots.sample(nearest, uv, index / 4U)[index % 4U] > 0.5F);
    };
    const auto wedged = [&](const float2 point) {
        const float2 place = (point - float2(2.0F * marks.target, half_trim.y + marks.distance)) / marks.wedge;
        const float tone = metal::floor(place.x) / float(patches - 1U);
        return marks.wedge > 0.0F && place.x >= 0.0F && place.x < float(patches) && place.y >= 0.0F && place.y < 1.0F && screened(point, [&](const float2) { return tone; });
    };
    const auto named = [&](const float2 point) {
        const float2 extent(marks.label * float(labels.get_width()) / float(labels.get_height()), marks.label);
        const float2 uv = (point - float2(marks.distance + marks.length - half_trim.x, -half_trim.y - marks.distance - marks.label)) / extent;
        return metal::all(uv >= 0.0F && uv < 1.0F) && labels.sample(smooth, uv, index).r > 0.5F;
    };
    const auto exposed = [&](const uint bit) {
        const uint column = setter.first_column + 8U * position.x + bit;
        const uint2 dot(mirrored ? columns - 1U - column : column, setter.first_row + position.y);
        const float2 point = graphics::shading::sample_position(dot) * pitch - half_trim - setter.margin;
        const bool marked = marks_edge(marks, half_trim, point) < 0.0F || wedged(point) || (marks.label > 0.0F && !metal::is_null_texture(labels) && named(point));
        return column < columns && (pictured(point) || marked) != reversed;
    };
    const uint byte = fold(Steps<8U>(), 0U, [&](const uint bit, const uint held) { return held | (uint(exposed(bit)) << (7U - bit)); });
    output.write(float4(float(byte) / 255.0F), position.xy, index);
}

// --- [IMPRESSIONS]

[[kernel]] void imaging_impressions(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> edges [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> separations [[texture(2)]],
    metal::texture2d<float, metal::access::sample> tooth [[texture(3)]],
    metal::texture2d_array<float, metal::access::read> ghosts [[texture(4)]],
    metal::texture2d_array<float, metal::access::read> tracks [[texture(5)]],
    metal::texture2d<float, metal::access::read> places [[texture(6)]],
    metal::texture2d<float, metal::access::read> toner [[texture(7)]],
    metal::texture2d<float, metal::access::read> form [[texture(8)]],
    const device uchar* const printing [[buffer(0)]],
    const device uchar* fields [[buffer(1)]]) {
    const device imaging_print_process& process = print_process(printing);
    const uint3 position = grid_index();
    const uint group = position.z;
    const uint groups = print_groups(process);
    const float texel = process.texel_size;
    const float2 point = printed_place(process, places, position.xy, texture_extent(output));
    const Paper_relief relief = sheet_tooth(process, tooth, point);
    const Dual<2> level = relief.seen * metal::rsqrt(metal::max(relief.whole.variance, FLT_MIN));

    const auto struck = [&](const uint index) {
        const device imaging_print_plate& plate = print_plates(process)[index];
        const device imaging_print_press& press = plate.press;
        const float2 at = plate_place(process, index, point);
        const Plate_setting setting = Plate_fields{process, fields}.at(index, at, texel);
        const imaging_print_screen screen = screen_at(process, screen_index(process, index, setting.choice));
        const uint own = branch(seeded(process.press), index);
        const float band = metal::length(float3(texel, press.raggedness * texel * metal::length(level.slope), press.raggedness * metal::sqrt(12.0F * level.variance)));
        const float mottled = varied(press.mottle, point, texel, branch(own, 1U));
        const float streaked = varied(press.streaks, point, texel, branch(own, 2U));
        const auto worn = [&] { return varied(press.mottle, plate_place(process, index, point), texel, branch(branch(seeded(process.screen), index), 1U)); };
        const float lost = (press.wear > 0.0F ? press.wear * metal::max(1.0F + worn(), 0.0F) : 0.0F) - press.spread;
        const auto inked = [&](const float edge) {
            const float inside = edge * texel + lost + press.raggedness * level.value;
            return float2(screened_coverage(screen, edge, inside, -lost, texel, band), -inside);
        };
        const auto standing = [&](const float edge) {
            const imaging_film_variation chatter = press.chatter;
            const float ridge = gradient_noise(rotation(-chatter.angle) * point / float2(chatter.length, chatter.width), branch(own, 3U));
            const float gap = (normal_quantile(1.0F - chatter.amount) - ridge) * chatter.width / texel;
            return metal::min(edge, metal::max(gap, chatter.width / texel - edge));
        };
        const float edge = edges.read(position.xy, group)[index % 4U];
        const float2 mark = inked(press.chatter.amount > 0.0F ? standing(edge) : edge);
        const auto tone = [&](const float2 site) { return separations.sample(bounded_picture, picture_place(process, site), group)[index % 4U]; };
        const float deepened = press.depth > 0.0F ? press.deepened(tone(at)) : 1.0F;
        const float film = deepened * press.laid(mark.y, texel, press.mottle.amount * mottled + press.streaks.amount * streaked);
        const float height = press.wash.head > 0.0F && !metal::is_null_texture(form) ? form.read(position.xy).x : 0.0F;
        const float2 page = safe_div(point - float2(process.place), float2(process.size));
        const float2 pool = washed(press.wash, point, texel, branch(own, 4U), page, level.value, height);
        const float dryness = setting.dryness;
        const auto missing = [&] {
            const float gaps = press.brush > 0.0F ? brush_loss(press, dryness, at, tone) : dryness;
            return press.streaks.width > 0.0F ? share_below(gaps, M_SQRT1_2_F * (streaked + level.value), texel / press.streaks.width) : share_below(gaps, level);
        };
        const float dried = dryness > 0.0F ? missing() : 0.0F;
        const float reached = mark.x * (1.0F - share_below(press.starved(metal::saturate(picture_place(process, point))), level)) * (1.0F - dried);
        const float thrown = scattered(press.splatter, point, texel, branch(own, 5U)).covered;
        const auto again = [&](const metal::texture2d_array<float, metal::access::read> other) { return inked(other.read(position.xy, group)[index % 4U]).x; };
        const float ghost = press.ghost > 0.0F ? again(ghosts) : 0.0F;
        const uint later = metal::subsat(process.count, index + 1U);
        const auto tracked = [&] { return shape_coverage(metal::abs(point.x - press.feed.place) - 0.5F * press.feed.width, metal::max(texel, 0.1F * press.feed.width)) * again(tracks); };
        const float track = press.feed.lift > 0.0F && later > 0U ? tracked() : 0.0F;
        const float lifted = 1.0F - metal::powr(1.0F - press.feed.lift, float(later));
        return float2(metal::max(metal::max3(reached * pool.x, ghost, thrown), track), metal::max(reached * pool.y * film + press.ghost * ghost + lifted * track, thrown));
    };
    const auto fused = [&](const uint index) {
        const float2 extent = float2(texture_extent(toner));
        const float2 uv = picture_place(process, point);
        const bool copied = index == 0U && metal::all(uv >= 0.0F && uv < 1.0F);
        return float2(copied ? metal::saturate(1.0F - area_average(toner, uv * extent, metal::max(texel / float2(process.size) * extent, 1.0F)).g) : 0.0F);
    };
    const auto laid = [&](const uint lane) {
        const uint index = 4U * group + lane;
        return index >= process.count ? float2(0.0F) : metal::is_null_texture(toner) ? struck(index) : fused(index);
    };
    const metal::float2x4 films = metal::transpose(metal::float4x2(laid(0U), laid(1U), laid(2U), laid(3U)));
    output.write(films[0], position.xy, group);
    output.write(films[1], position.xy, group + groups);
}

[[kernel]] void imaging_film_refusal(metal::texture2d_array<float, metal::access::read_write> impressions [[texture(0)]], const device uchar* const printing [[buffer(0)]]) {
    const device imaging_print_process& process = print_process(printing);

    struct Laid {
        Wet_ink wet;
        float4 film;
    };

    const uint2 position = grid_position();
    const uint groups = print_groups(process);
    fold(Steps<(imaging_plate_limit_count + 3U) / 4U>(groups), Wet_ink{}, [&](const uint group, const Wet_ink beneath) {
        const float4 share = impressions.read(position, group);
        const float4 film = impressions.read(position, group + groups);
        const Laid laid = fold(Steps<4U>(metal::subsat(process.count, 4U * group)), Laid{beneath, film}, [&](const uint lane, const Laid held) {
            const device imaging_print_plate& plate = print_plates(process)[4U * group + lane];
            const Wet_share<float> met = held.wet.beneath(plate).area;
            const float4 taken = metal::select(float4(1.0F), float4(met.taken()), uint4(0U, 1U, 2U, 3U) == lane);
            const float refusal = plate.ink.refusal * metal::saturate(safe_div(film[lane], share[lane]));
            return Laid{{plate.run, met.under(share[lane], refusal, 1.0F, 1.0F)}, held.film * taken};
        });
        impressions.write(laid.film, position, group + groups);
        return laid.wet;
    });
}

[[kernel]] void imaging_print_relief(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> impressions [[texture(1)]],
    const device uchar* const printing [[buffer(0)]]) {
    const device imaging_print_process& process = print_process(printing);
    const uint2 position = grid_position();
    const auto films_at = [&](const uint group) { return plate_films(impressions, position, group, print_groups(process)); };
    const float height = fold_plates(process, 0.0F, films_at, [&](const uint index, const uint lane, const Plate_films films, const float raised) {
        const device imaging_print_press& press = print_plates(process)[index].press;
        return raised + films.film[lane] * press.film * (1.0F - press.absorbed) - films.share[lane] * press.bite;
    });
    output.write(float4(height), position);
}
