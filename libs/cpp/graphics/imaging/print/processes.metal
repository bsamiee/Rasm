#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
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
    const device Print_plate* plates;
    uint count;

    auto lead(const uint index) const -> uint {
        const uint shared = plates[index].shared;
        const auto first = [&] {
            return fold(Steps<plate_limit_count>(index), index, [&](const uint at, const uint held) {
                return held == index && plates[at].tones == plate_source_color && plates[at].shared == shared ? at : held;
            });
        };
        return shared > 0U ? first() : index;
    }

    template <typename Step>
    auto each_color(const float start, const Step step) const -> float {
        return fold(Steps<plate_limit_count>(count), start, [&](const uint index, const float held) { return plates[index].tones == plate_source_color ? step(index, held) : held; });
    }
};

struct Layer_rate {
    Band_spectrum kept;
    Band_spectrum changed;
    Band_spectrum thinned;
    float held;
    float refused;
};

struct Printed_stack {
    Band_spectrum seen;
    Wet_ink wet{};
};

struct Traced_light {
    Band_spectrum kept{1.0F};
    Band_spectrum thinned{0.0F};
};

struct Separation {
    Plate_steps job;
    metal::texture2d<float, metal::access::read> inks;
    Band_spectrum paper;
    float3 white;
    float spread;
    float compensation;

    auto film(const uint index, const float tone) const -> float2 {
        const device Print_plate& plate = job.plates[index];
        return float2(spread_tone(plate.screen, area_tone(plate.press, tone), compensation * plate.press.spread), tone_film(plate.press, tone));
    }

    template <typename Tones>
    auto covered(const Tones tones) const -> float {
        return 1.0F - job.each_color(1.0F, [&](const uint index, const float open) { return open * (1.0F - tones(index)); });
    }

    template <typename Tones>
    auto tone(const uint index, const Tones tones, const float cover) const -> float {
        const device Print_plate& plate = job.plates[index];
        switch (plate.tones) {
        case plate_source_color:
            return tones(index);
        case plate_source_inks:
            return curved(plate.curve, cover);
        case plate_source_artwork:
            return 0.0F;
        case plate_source_sheet:
            return curved(plate.curve, 1.0F);
        }
    }

    template <typename Rates>
    auto printed(const uint index, const float tone, const Printed_stack beneath, const Rates rated) const -> Printed_stack {
        constexpr float step = 0x1p-7F;
        const device Print_plate& plate = job.plates[index];
        const Ink_layer ink = solved_ink(inks, index);
        const float contrast = dot_contrast(plate.screen, spread);
        const float2 laid = film(index, tone);
        const float2 span(metal::max(tone - step, 0.0F), metal::min(tone + step, 1.0F));
        const float2 rate = (film(index, span.y) - film(index, span.x)) / (span.y - span.x);
        const float joined = float(plate.run == beneath.wet.run);
        const float taken = beneath.wet.taken(plate);
        const float depth = laid.y * taken;
        const float2 toned(rate.x, rate.y * taken);
        const float2 thinned(0.0F, -joined * laid.y);
        const auto over = [&](const float4 clear, const float4 turned, const float4 ground) {
            const float4 passed = metal::max(clear, FLT_MIN);
            const float4 kept = metal::max(1.0F - turned, FLT_MIN);
            const float4 deep = metal::powr(passed, depth);
            const float4 thick = metal::powr(kept, depth);
            const float4 through = metal::mix(float4(1.0F), deep, laid.x);
            const float4 front = laid.x * (1.0F - thick);
            const float4 open = contrast * (1.0F - passed) * (1.0F - passed);
            const float4 returned = through * through + open * laid.x * (1.0F - laid.x);
            const float4 bounces = 1.0F / metal::max(1.0F - front * ground, FLT_EPSILON);
            const float4 met = ground * bounces;
            const auto changed = [&](const float2 along) {
                const float4 through_rate = along.x * (deep - 1.0F) + along.y * laid.x * deep * metal::log(passed);
                const float4 front_rate = along.x * (1.0F - thick) - along.y * laid.x * thick * metal::log(kept);
                const float4 returned_rate = 2.0F * through * through_rate + along.x * open * (1.0F - 2.0F * laid.x);
                return front_rate + returned_rate * met + returned * met * met * front_rate;
            };
            return metal::float4x4(front + returned * met, returned * bounces * bounces, changed(toned), changed(thinned));
        };
        const metal::float4x4 shorter = over(ink.passed.shorter, ink.reflected.shorter, beneath.seen.shorter);
        const metal::float4x4 longer = over(ink.passed.longer, ink.reflected.longer, beneath.seen.longer);
        const float inked = laid.x * laid.y;
        const Wet_ink wet = beneath.wet.under(plate, inked);
        const float raised = float(wet.refused > beneath.wet.beneath(plate));
        const float refused = raised * plate.ink.refusal * (rate.x * laid.y + laid.x * rate.y);
        rated(Layer_rate{{shorter[1], longer[1]}, {shorter[2], longer[2]}, {shorter[3], longer[3]}, joined * (1.0F - raised), refused});
        return {{shorter[0], longer[0]}, wet};
    }

    template <typename Tones, typename Rates>
    auto stacked(const Tones tones, const Rates rated) const -> float3 {
        const float cover = covered(tones);
        const Printed_stack stack = fold(Steps<plate_limit_count>(job.count), Printed_stack{paper}, [&](const uint index, const Printed_stack beneath) {
            const float level = tone(index, tones, cover);
            return printed(index, level, beneath, [&](const Layer_rate rate) { rated(index, rate); });
        });
        return safe_div(stack.seen.color(), white);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SEPARATIONS]

inline auto curve_level(const Plate_curve curve, const float tone) -> float {
    return curve.full > curve.onset ? metal::mix(curve.onset, curve.full, metal::powr(metal::saturate(tone), metal::exp2(curve.lift))) : tone;
}

inline auto constrained(const metal::float3x3 normal, const float4 edge, const float3 residual, const float short_ink) -> float4 {
    const metal::float3x3 cofactors(metal::cross(normal[1], normal[2]), metal::cross(normal[2], normal[0]), metal::cross(normal[0], normal[1]));
    const metal::float3x3 inverse = metal::transpose(cofactors) * (1.0F / metal::dot(normal[0], cofactors[0]));
    const float3 turned = inverse * edge.xyz;
    const float held = edge.w > 0.0F ? (short_ink - metal::dot(turned, residual)) / metal::max(edge.w - metal::dot(turned, edge.xyz), FLT_EPSILON) : 0.0F;
    return float4(inverse * residual - turned * held, held);
}

inline auto plate_tone(const device Print_plate& plate, const float solved, const float alpha, const metal::texture2d_array<float, metal::access::sample> artwork, const float2 uv) -> float {
    switch (plate.tones) {
    case plate_source_color:
    case plate_source_inks:
        return solved * alpha;
    case plate_source_artwork:
        return metal::is_null_texture(artwork) ? 0.0F : curved(plate.curve, metal::saturate(artwork.sample(smooth, uv, plate.channel / 4U)[plate.channel % 4U]));
    case plate_source_sheet:
        return solved;
    }
}

// --- [MARKS]

inline auto marks_edge(const Plate_marks marks, const float2 half_trim, const float2 point) -> float {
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
        const auto target = [&](const float2 offset) {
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

[[kernel]] void imaging_separation_table(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> inks [[texture(1)]],
    metal::texture2d<float, metal::access::read> coarser [[texture(2)]],
    const device Print_process& process [[buffer(0)]]) {
    constexpr uint opening_rounds = 24U;
    constexpr uint refining_rounds = 6U;
    const uint2 position = grid_position();
    const Print_separation settings = process.separation;
    const uint count = metal::min(process.count, uint(plate_limit_count));
    const uint groups = print_groups(process);
    const uint side = output.get_height() / groups;
    const uint group = position.y / side;
    const device Print_plate* const plates = print_plates(process);
    const Plate_steps job{plates, count};
    const Band_spectrum paper = sheet_bands(process.stock);
    const Separation press{job, inks, paper, paper.color(), process.stock.spread, settings.gain_compensation};
    const float limit = metal::max(settings.ink_limit, 0.0F);

    metal::array<uint, plate_limit_count> leads;
    each(Steps<plate_limit_count>(count), [&](const uint index) { leads[index] = plates[index].tones == plate_source_color ? job.lead(index) : index; });

    const auto kept_within = [&](const auto tones) {
        const float2 totals = fold(Steps<plate_limit_count>(count), float2(0.0F), [&](const uint index, const float2 held) {
            const bool dark = plates[index].neutral > 0.0F;
            return plates[index].tones == plate_source_color ? held + tones(index) * float2(float(dark), float(!dark)) : held;
        });
        return float2(metal::min(1.0F, safe_div(limit, totals.x, 1.0F)), metal::saturate(safe_div(limit - metal::min(totals.x, limit), totals.y, 1.0F)));
    };
    const auto within = [&](const auto tones) {
        const float2 kept = kept_within(tones);
        return [=](const uint index) { return tones(index) * (plates[index].neutral > 0.0F ? kept.x : kept.y); };
    };
    const auto unrated = [](const uint, const Layer_rate) {};
    const float darkest = metal::max(luminance(press.stacked(within([](const uint) { return 1.0F; }), unrated)), 0.0F);

    const float3 coded = float3(uint3(position.x % side, position.x / side, position.y % side)) / float(side - 1U);
    const float3 wanted = coded * coded;
    const float3 target = metal::mix(metal::mix(float3(darkest), float3(1.0F), wanted), safe_div(wanted, press.white), settings.absolute);
    const float3 goal = rgb_to_oklab(target);
    const float neutral = metal::saturate(safe_div(1.0F - metal::sqrt(metal::saturate(metal::max3(target.r, target.g, target.b))), 1.0F - metal::sqrt(metal::saturate(darkest))));
    const auto start = [&](const uint index) { return curve_level(plates[index].curve, neutral * plates[index].neutral); };

    metal::array<float, plate_limit_count> levels;
    const bool opening = metal::is_null_texture(coarser);
    const auto coarse = [&](const uint block) { return opening ? float4(0.0F) : separated(wanted, coarser, coarser.get_height() / groups, block); };
    fold_plates(process, 0U, coarse, [&](const uint index, const uint lane, const float4 tones, const uint set) {
        levels[index] = opening ? start(index) : curve_level(plates[index].curve, tones[lane]);
        return set + 1U;
    });
    const auto tones = [&](const uint index) { return curved(plates[index].curve, levels[leads[index]]); };

    const auto refined = [&](const uint) {
        constexpr float step = 0x1p-7F;
        constexpr float damping = 0.5F;
        constexpr float hardness = 1.0e-6F;
        metal::array<Layer_rate, plate_limit_count> rates;
        metal::array<float4, plate_limit_count> changes;
        const float3 seen = press.stacked(tones, [&](const uint index, const Layer_rate rate) { rates[index] = rate; });
        const float3 cones = rgb_to_cones(seen);
        const float3 roots = metal::precise::powr(metal::max(metal::abs(cones), 0x1p-20F), 1.0F / 3.0F);
        const auto perceived = [&](const Band_spectrum change) { return float3(shading_oklab_of_cones(packed_float3(rgb_to_cones(safe_div(change.color(), press.white)) / (3.0F * roots * roots)))); };
        const auto slope = [&](const uint index) {
            const float level = levels[leads[index]];
            const float2 span(metal::max(level - step, 0.0F), metal::min(level + step, 1.0F));
            return (curved(plates[index].curve, span.y) - curved(plates[index].curve, span.x)) / (span.y - span.x);
        };
        each(Steps<plate_limit_count>(count), [&](const uint index) { changes[index] = float4(0.0F); });
        const float cover = press.covered(tones);
        fold(Steps<plate_limit_count>(count), Traced_light{}, [&](const uint above, const Traced_light traced) {
            const uint index = count - 1U - above;
            const Layer_rate rate = rates[index];
            const float3 change = perceived(traced.kept * rate.changed + traced.thinned * rate.refused);
            each(Steps<1U>(uint(plates[index].tones == plate_source_color)), [&](const uint) { changes[leads[index]] += float4(change, 1.0F) * slope(index); });
            each(Steps<1U>(uint(plates[index].tones == plate_source_inks)), [&](const uint) {
                const float turn = curved(plates[index].curve, metal::min(cover + step, 1.0F)) - curved(plates[index].curve, metal::max(cover - step, 0.0F));
                each(Steps<plate_limit_count>(count), [&](const uint color) {
                    const float share = plates[color].tones == plate_source_color ? (1.0F - cover) / metal::max(1.0F - tones(color), step) * slope(color) : 0.0F;
                    changes[leads[color]] += float4(change * (share * turn / (2.0F * step)), 0.0F);
                });
            });
            return Traced_light{traced.kept * rate.kept, traced.kept * rate.thinned + traced.thinned * rate.held};
        });

        const auto leading = [&](const uint index) { return plates[index].tones == plate_source_color && leads[index] == index; };
        const float total = job.each_color(0.0F, [&](const uint index, const float held) { return held + tones(index); });
        const auto solved = [&](const bool full, const auto open) {
            struct System {
                metal::float3x3 normal;
                float4 edge;
                float3 residual;
                float short_ink;
            };

            const float economy = metal::max(settings.economy, 1.0e-5F);
            const System system = fold(Steps<plate_limit_count>(count),
                System{metal::float3x3(economy), float4(0.0F, 0.0F, 0.0F, hardness), goal - rgb_to_oklab(seen), limit - total},
                [&](const uint index, const System held) {
                    const float4 change = leading(index) && open(index) ? changes[index] : float4(0.0F);
                    const float moved = levels[index] - start(index);
                    return System{
                        held.normal + metal::float3x3(change.xyz * change.x, change.xyz * change.y, change.xyz * change.z),
                        held.edge + change * change.w,
                        held.residual + change.xyz * moved,
                        held.short_ink + change.w * moved
                    };
                });
            const float4 correction = constrained(system.normal, full ? system.edge : float4(0.0F), system.residual, system.short_ink);
            return [&, correction](const uint index) { return start(index) + metal::dot(correction, changes[index]); };
        };
        const auto every = [](const uint) { return true; };
        const auto reached = [&](const auto next) {
            return total + fold(Steps<plate_limit_count>(count), 0.0F, [&](const uint index, const float held) {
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
        metal::array<float, plate_limit_count> next;
        each(Steps<plate_limit_count>(count), [&](const uint index) { next[index] = held_open(index) ? metal::saturate(metal::mix(levels[index], bounded(index), damping)) : levels[index]; });
        each(Steps<plate_limit_count>(count), [&](const uint index) { levels[index] = leading(index) ? next[index] : levels[index]; });
    };
    each(Steps<opening_rounds>(opening ? opening_rounds : refining_rounds), refined);

    const auto limited = within(tones);
    const float cover = press.covered(limited);
    const auto written = [&](const uint lane) { return 4U * group + lane < count ? press.tone(4U * group + lane, limited, cover) : 0.0F; };
    output.write(float4(written(0U), written(1U), written(2U), written(3U)), position);
}

[[kernel]] void imaging_plate_separations(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> films [[texture(2)]],
    metal::texture2d_array<float, metal::access::sample> artwork [[texture(3)]],
    const device Print_process& process [[buffer(0)]]) {
    const uint3 position = grid_index();
    const float2 uv = shading::sample_position(position.xy) / float2(texture_extent(output));
    const float4 color = unpremultiply(picture.sample(smooth, uv));
    const float alpha = metal::saturate(color.a);
    const float4 solved = separated(color.rgb, films, separation_table_side, position.z);
    const auto toned = [&](const uint lane) {
        const uint index = 4U * position.z + lane;
        return index < metal::min(process.count, uint(plate_limit_count)) ? plate_tone(print_plates(process)[index], solved[lane], alpha, artwork, uv) : 0.0F;
    };
    output.write(float4(toned(0U), toned(1U), toned(2U), toned(3U)), position.xy, position.z);
}

[[kernel]] void imaging_plate_traps(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> separations [[texture(1)]],
    metal::texture2d<float, metal::access::read> inks [[texture(2)]],
    const device Print_process& process [[buffer(0)]]) {
    constexpr uint taps = 16U;
    const uint3 position = grid_index();
    const device Print_plate* const plates = print_plates(process);
    const uint count = metal::min(process.count, uint(plate_limit_count));
    const float2 uv = shading::sample_position(position.xy) / float2(texture_extent(output));
    const auto toned = [&](const float2 step, const uint group) { return separations.sample(smooth, uv + step / float2(process.size), group); };
    const auto around = [](const uint tap) { return bearing(math_tau * float(tap) / float(taps)); };
    const float4 own = toned(float2(0.0F), position.z);

    const auto darkness = [&](const float2 step) {
        const auto tones_at = [&](const uint group) { return toned(step, group); };
        return fold_plates(process, 0.0F, tones_at, [&](const uint index, const uint lane, const float4 tones, const float held) {
            return plates[index].tones == plate_source_color ? held + tones[lane] * inks.read(uint2(ink_table_facing, index)).w : held;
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

    const auto grown = [&](const uint lane) {
        const uint index = 4U * position.z + lane;
        const auto reached = [&](const float growth) {
            return fold(Steps<taps>(), own[lane], [&](const uint tap, const float held) {
                const float tone = toned(growth * around(tap), position.z)[lane];
                return growth > 0.0F ? metal::max(held, tone) : metal::min(held, tone);
            });
        };
        const auto changed = [&] { return plates[index].growth != 0.0F ? reached(plates[index].growth) : plates[index].tones == plate_source_color ? under[lane] : own[lane]; };
        return index < count ? changed() : 0.0F;
    };
    output.write(float4(grown(0U), grown(1U), grown(2U), grown(3U)), position.xy, position.z);
}

[[kernel]] void imaging_overprint_chart(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> inks [[texture(1)]], const device Print_process& process [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint combination = position.y * output.get_width() + position.x;
    const auto over = [&](const uint index, const Laid_inks held) {
        const device Print_plate& plate = print_plates(process)[index];
        const bool printed = index < 32U && ((combination >> index) & 1U) != 0U;
        const auto laid = [&] {
            const float inked = 1.0F - plate.press.land;
            const float2 solid(inked, inked * held.wet.taken(plate));
            return Laid_inks{ink_over(held.light, solved_ink(inks, index), solid, solid, 0.0F), held.wet.under(plate, inked)};
        };
        return printed ? laid() : held;
    };
    const Printed_light light = fold(Steps<plate_limit_count>(process.count), Laid_inks{}, over).light;
    output.write(float4(printed_reflectance(sheet_bands(process.stock), light).color(), 1.0F), position);
}

// --- [SETTER]

[[kernel]] void imaging_plate_bits(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> separations [[texture(1)]],
    metal::texture2d<float, metal::access::read> thresholds [[texture(2)]],
    metal::texture2d_array<float, metal::access::sample> dots [[texture(3)]],
    metal::texture2d<float, metal::access::sample> bends [[texture(4)]],
    metal::texture2d_array<float, metal::access::sample> labels [[texture(5)]],
    metal::array<metal::texture2d<float, metal::access::read>, screen_tile_fields> stripes [[texture(6)]],
    metal::array<metal::texture2d<float, metal::access::read>, screen_tile_fields> waves [[texture(14)]],
    const device Print_process& process [[buffer(0)]],
    constant Plate_setter& setter [[buffer(2)]]) {
    constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::nearest);
    constexpr uint patches = 11U;
    const uint3 position = grid_index();
    const uint index = position.z;
    const device Print_plate& plate = print_plates(process)[metal::min(index, uint(plate_limit_count) - 1U)];
    const Plate_marks marks = setter.marks;
    const float2 size(process.size);
    const float2 half_trim = 0.5F * float2(setter.trim);
    const float pitch = meters_per_inch / setter.resolution;
    const uint columns = plate_extent(setter).columns;
    const uint chance = branch(seeded(process.screen), index);
    const bool mirrored = (uint(setter.flags) & uint(setter_flags_mirrored)) != 0U;
    const bool reversed = (uint(setter.flags) & uint(setter_flags_reversed)) != 0U;

    const auto screened = [&](const float2 point, const auto tone) {
        const float2 within = point - float2(process.place);
        const Screen_bend bend = screen_bend(bends, size, within);
        return exposed_edge(
                   plate, thresholds, index, tone, point, pitch, chance, {bend.shift, bend.rates, screen_rows(plate.screen, stripes, waves, size, within)}, process.separation.gain_compensation)
               < 0.0F;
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
        const float2 point = shading::sample_position(dot) * pitch - half_trim - setter.margin;
        const bool marked = marks_edge(marks, half_trim, point) < 0.0F || wedged(point) || (marks.label > 0.0F && !metal::is_null_texture(labels) && named(point));
        return column < columns && (pictured(point) || marked) != reversed;
    };
    const uint byte = fold(Steps<8U>(), 0U, [&](const uint bit, const uint held) { return held | (uint(exposed(bit)) << (7U - bit)); });
    output.write(float4(float(byte) / 255.0F), position.xy, index);
}

// --- [IMPRESSIONS]

[[kernel]] void imaging_impressions(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> edges [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> separations [[texture(2)]],
    metal::texture2d<float, metal::access::sample> tooth [[texture(3)]],
    metal::texture2d_array<float, metal::access::read> ghosts [[texture(4)]],
    metal::texture2d_array<float, metal::access::read> tracks [[texture(5)]],
    const device Print_process& process [[buffer(0)]]) {
    const uint3 position = grid_index();
    const uint group = position.z;
    const uint groups = print_groups(process);
    const float texel = process.texel_size;
    const float2 center(process.center);
    const float2 point = Sheet_window{center, float2(texture_extent(output)) * texel}.place(position.xy, texel);
    const Sheet_window exposed{center, float2(texture_extent(edges)) * texel};
    const Paper_stock stock = process.stock;
    const auto carried = [&] {
        const auto height = [&](const float2 at) { return tooth.sample(smooth, Sheet_window{center, float2(texture_extent(tooth)) * texel}(at)).r; };
        const float2 slope = 0.5F / texel * central_difference(height, point, texel);
        const float finer = stock.tooth.height * metal::min(texel / float2(stock.tooth.size).y, 1.0F);
        return Paper_relief{Dual<2>(height(point), slope, metal::float2x2(0.0F), finer * finer), Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), stock.tooth.height * stock.tooth.height)};
    };
    const bool measured = !metal::is_null_texture(tooth) && !stock.tooth.pictured();
    const Paper_relief relief = measured ? carried() : tooth_of(stock, tooth, point, texel, process.paper);
    const Dual<2> level = relief.seen * metal::rsqrt(metal::max(relief.whole.variance, FLT_MIN));

    const auto struck = [&](const uint index) {
        const device Print_plate& plate = print_plates(process)[index];
        const device Print_press& press = plate.press;
        const Print_screen screen = plate.screen;
        const uint own = branch(seeded(process.press), index);
        const float band = metal::length(float3(texel, press.raggedness * texel * metal::length(level.slope), press.raggedness * metal::sqrt(12.0F * level.variance)));
        const auto edge_at = [&](const float2 at) { return edges.sample(smooth, exposed(at), group)[index % 4U]; };
        const auto smeared = [&] {
            constexpr uint taps = 4U;
            return fold(Steps<taps>(), INFINITY, [&](const uint tap, const float held) { return metal::min(held, edge_at(point - float2(press.slur) * float(tap) / float(taps - 1U))); });
        };
        const float mottled = varied(press.mottle, point, texel, branch(own, 1U));
        const float streaked = varied(press.streaks, point, texel, branch(own, 2U));
        const auto worn = [&] { return varied(press.mottle, plate_place(process, index, point), texel, branch(branch(seeded(process.screen), index), 1U)); };
        const float lost = (press.wear > 0.0F ? press.wear * metal::max(1.0F + worn(), 0.0F) : 0.0F) - press.spread;
        const auto inked = [&](const float edge) {
            const float inside = edge * texel + lost + press.raggedness * level.value;
            return float2(screened_coverage(screen, edge, inside, -lost, texel, band), -inside);
        };
        const auto standing = [&](const float edge) {
            const Film_variation chatter = press.chatter;
            const float ridge = gradient_noise(rotation(-chatter.angle) * point / float2(chatter.length, chatter.width), branch(own, 3U));
            const float gap = (normal_quantile(1.0F - chatter.amount) - ridge) * chatter.width / texel;
            return metal::min(edge, metal::max(gap, chatter.width / texel - edge));
        };
        const float edge = metal::any(float2(press.slur) != 0.0F) ? smeared() : edge_at(point);
        const float2 mark = inked(press.chatter.amount > 0.0F ? standing(edge) : edge);
        const auto tone = [&] { return separations.sample(bounded_picture, picture_place(process, plate_place(process, index, point)), group)[index % 4U]; };
        const float deepened = press.depth > 0.0F ? tone_film(press, tone()) : 1.0F;
        const float film = deepened * metal::max(0.0F, 1.0F + edge_film(press, mark.y) + press.mottle.amount * mottled + press.streaks.amount * streaked);
        const float2 pool = washed(press.wash, point, texel, branch(own, 4U));
        const float dried = press.dryness > 0.0F ? share_below(press.dryness, M_SQRT1_2_F * (streaked + level.value), texel / press.streaks.width) : 0.0F;
        const float reached = mark.x * (1.0F - share_below(press.starvation, level)) * (1.0F - dried);
        const float thrown = scattered(press.splatter, point, texel, branch(own, 5U)).covered;
        const auto again = [&](const metal::texture2d_array<float, metal::access::read> other) { return inked(other.read(position.xy, group)[index % 4U]).x; };
        const float ghost = press.ghost > 0.0F ? again(ghosts) : 0.0F;
        const uint later = metal::subsat(process.count, index + 1U);
        const auto tracked = [&] { return shape_coverage(metal::abs(point.x - press.feed.place) - 0.5F * press.feed.width, metal::max(texel, 0.1F * press.feed.width)) * again(tracks); };
        const float track = press.feed.lift > 0.0F && later > 0U ? tracked() : 0.0F;
        const float lifted = 1.0F - metal::powr(1.0F - press.feed.lift, float(later));
        return float2(metal::max(metal::max3(reached * pool.x, ghost, thrown), track), metal::max(reached * pool.y * film + press.ghost * ghost + lifted * track, thrown));
    };
    const auto laid = [&](const uint lane) { return 4U * group + lane < metal::min(process.count, uint(plate_limit_count)) ? struck(4U * group + lane) : float2(0.0F); };
    const metal::float2x4 films = metal::transpose(metal::float4x2(laid(0U), laid(1U), laid(2U), laid(3U)));
    output.write(films[0], position.xy, group);
    output.write(films[1], position.xy, group + groups);
}

[[kernel]] void imaging_film_refusal(metal::texture2d_array<float, metal::access::read_write> impressions [[texture(0)]], const device Print_process& process [[buffer(0)]]) {
    struct Laid {
        Wet_ink wet;
        float4 film;
    };

    const uint2 position = grid_position();
    const uint groups = print_groups(process);
    fold(Steps<(plate_limit_count + 3U) / 4U>(groups), Wet_ink{}, [&](const uint group, const Wet_ink beneath) {
        const float4 share = impressions.read(position, group);
        const float4 film = impressions.read(position, group + groups);
        const Laid laid = fold(Steps<4U>(metal::subsat(process.count, 4U * group)), Laid{beneath, film}, [&](const uint lane, const Laid held) {
            const device Print_plate& plate = print_plates(process)[4U * group + lane];
            const float4 taken = metal::select(float4(1.0F), float4(held.wet.taken(plate)), uint4(0U, 1U, 2U, 3U) == lane);
            return Laid{held.wet.under(plate, metal::min(share[lane], film[lane])), held.film * taken};
        });
        impressions.write(laid.film, position, group + groups);
        return laid.wet;
    });
}

[[kernel]] void imaging_print_relief(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> impressions [[texture(1)]],
    const device Print_process& process [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float texel = process.texel_size;
    const float2 center(process.center);
    const float2 point = Sheet_window{center, float2(texture_extent(output)) * texel}.place(position, texel);
    const float2 uv = Sheet_window{center, float2(texture_extent(impressions)) * texel}(point);
    const auto films_at = [&](const uint group) { return plate_films(impressions, smooth, uv, group, print_groups(process)); };
    const float height = fold_plates(process, 0.0F, films_at, [&](const uint index, const uint lane, const Plate_films films, const float raised) {
        const device Print_press& press = print_plates(process)[index].press;
        return raised + films.film[lane] * press.film * (1.0F - press.absorbed) - films.share[lane] * press.bite;
    });
    output.write(float4(height), position);
}
