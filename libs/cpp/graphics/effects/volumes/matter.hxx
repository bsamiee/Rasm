#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/primitives.h"

#include "fire.h"
#include "lit_scene.h"
#include "steam.h"

#ifdef __METAL_VERSION__
#include "graphics/effects/billows.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT uint32_t volume_most_crossed = effect_volume_most;
CONSTANT uint32_t volume_flames_constant = 0U;
CONSTANT uint32_t volume_stored_grids = effect_volume_most_grids + 2U * effect_volume_most_filled;
CONSTANT uint32_t volume_levels = 4U;
CONSTANT uint32_t volume_level_cells = 1U << (volume_levels - 1U);
CONSTANT uint32_t volume_samples_across = 3U;
CONSTANT uint32_t volume_samples = volume_samples_across * volume_samples_across * volume_samples_across;
#ifdef __METAL_VERSION__
constexpr constant float3 flame_foot(0.5F, 0.0F, 0.5F);
constant bool volume_flames [[function_constant(volume_flames_constant)]];
#endif

// --- [TYPES] ---------------------------------------------------------------------------

struct Volume_box {
    packed_float3 corner;
    packed_float3 axes[3];
#ifdef __METAL_VERSION__
    static auto of(const field_placement place, const float3 size, const float3 foot = float3(0.0F)) -> Volume_box {
        const float4 turn = attitude_of(float3(place.turn));
        const auto axis = [&](const float3 unit, const float length) { return packed_float3(rotated(turn, unit) * safe_div(1.0F, length)); };
        return {
            packed_float3(float3(place.origin) - rotated(turn, foot * size)), {axis(float3(1.0F, 0.0F, 0.0F), size.x), axis(float3(0.0F, 1.0F, 0.0F), size.y), axis(float3(0.0F, 0.0F, 1.0F), size.z)}
        };
    }

    auto grid(const field_picture field, const float3 size) const -> Volume_box {
        const float3 extent(field.extent);
        return metal::all(extent == 0.0F) ? *this : of(field.place, metal::select(extent, size, extent == 0.0F));
    }

    auto along(const float3 way) const -> float3 { return float3(metal::dot(way, float3(axes[0])), metal::dot(way, float3(axes[1])), metal::dot(way, float3(axes[2]))); }

    auto share(const float3 point) const -> float3 { return along(point - float3(corner)); }

    auto edge(const uint axis) const -> float3 { return float3(axes[axis]) * safe_div(1.0F, metal::length_squared(float3(axes[axis]))); }

    auto point(const float3 share) const -> float3 { return float3(corner) + share.x * edge(0U) + share.y * edge(1U) + share.z * edge(2U); }

    auto block(const float3 cells) const -> float3 { return float3(metal::length(edge(0U)), metal::length(edge(1U)), metal::length(edge(2U))) / cells; }

    auto middle(const float3 cell, const float3 cells) const -> float3 { return point((cell + 0.5F) / cells); }

    auto crossed(const Ray sight, const float margin = 0.0F) const -> graphics::shading::Ray_interval {
        const float3 beside = margin * float3(metal::length(float3(axes[0])), metal::length(float3(axes[1])), metal::length(float3(axes[2])));
        return graphics::shading::box_interval(share(sight.origin), along(sight.direction), -beside, 1.0F + beside);
    }
#endif
};

struct Volume_places {
    uint32_t cells MEANING("Place of its cells of light among those of the volumes that are filled, counted from 1. 0 for a flame");
    uint32_t fire MEANING("Place of its fire among those measured, counted from 1. Flames that differ by place and seed alone share one. 0 for matter that does not burn");
#if defined(__cplusplus) || defined(__METAL_VERSION__)
    auto noise() const -> uint32_t { return effect_volume_most_grids + cells; }

    auto surface() const -> uint32_t { return noise() + effect_volume_most_filled; }
#endif
};

struct Volume_matter {
    Volume_box box;
    Volume_box density;
    Volume_box temperature;
    Volume_box burning;
    Volume_box color;
    Volume_box origin;
    Volume_box alternate;
    packed_float3 absorption;
    packed_float3 scattering;
    packed_float3 emission;
    shading_medium_phase phase;
    Volume_places places;
    float condensed MEANING("Drops in kg/m3 by the root of the share of moist gas, in even steps")[volume_steam_steps + 1U];
    effect_volume stated;
#ifdef __METAL_VERSION__
    auto flaming() const -> bool { return (!is_function_constant_defined(volume_flames) || volume_flames) && stated.form == effect_volume_form_flame; }

    auto seen() const -> bool { return stated.form != effect_volume_form_sprites; }
#endif
};

struct Volume_emitter {
    packed_float3 power;
    float spread MEANING("Mean square of its distance from the middle");
    packed_float3 center;
    float rise MEANING("Mean square of that distance along the second axis of its box");
};

struct Volume_fire {
    effect_fire fire;
    shading_medium_settings medium;
};

struct Volume_frame {
    effect_volume_view view;
    shading_camera_view seen MEANING("Camera of the picture whose surfaces cut shafts, this one or the whole it is a tile of");
    uint32_t volumes;
    uint32_t lamps;
    uint32_t masks;
    uint32_t shades;
    uint32_t distant;
    uint32_t burning;
    packed_float3 sun;
};

static_assert(sizeof(Volume_box) == 48U && sizeof(Volume_matter) == sizeof(effect_volume) + 536U && alignof(Volume_matter) == 8U);
static_assert(sizeof(Volume_emitter) == 32U && sizeof(Volume_fire) == 120U && sizeof(Volume_frame) == 504U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SIGHT]

struct Volume_spans {
    metal::array<graphics::shading::Ray_interval, volume_most_crossed> held;
    metal::array<uint, volume_most_crossed> rows;
    uint count;

    static constexpr constant float focus = 0.0F;

    [[gnu::always_inline]] auto joined(const uint row, const graphics::shading::Ray_interval span) const -> Volume_spans {
        const auto longer = [&]() __attribute__((always_inline)) {
            Volume_spans next = *this;
            next.held[count] = span;
            next.rows[count] = row;
            next.count = count + 1U;
            return next;
        };
        return span.length() > 0.0F && count < uint(volume_most_crossed) ? longer() : *this;
    }

    template <typename Step, typename State>
    [[gnu::always_inline]] auto over(const State start, const Step step) const -> State {
        return fold(Steps<volume_most_crossed>(count), start, [&](const uint index, const State state) { return step(held[index], state); });
    }

    auto length() const -> float { return float(count); }

    auto reached(const float place) const -> float {
        return over(0.0F, [&](const graphics::shading::Ray_interval span, const float before) { return before + metal::saturate((place - span.first) / span.length()); });
    }

    auto at(const float shared) const -> float {
        struct Between {
            float2 below;
            float2 above;
        };

        const Between around = over(Between{float2(-INFINITY, 0.0F), float2(INFINITY, 0.0F)}, [&](const graphics::shading::Ray_interval span, const Between before) {
            return unrolled<0, 2>(before, [&](const int end, const Between bounds) {
                const float edge = end == 0 ? span.first : span.last;
                const float2 met(edge, reached(edge));
                const bool passed = met.y <= shared;
                return Between{passed && edge > bounds.below.x ? met : bounds.below, !passed && edge < bounds.above.x ? met : bounds.above};
            });
        });
        const float2 step = around.above - around.below;
        return metal::isfinite(around.above.x) ? metal::fma((shared - around.below.y) / step.y, step.x, around.below.x) : around.below.x;
    }

    [[gnu::always_inline]] auto within(const float from, const float to) const -> Volume_spans {
        return fold(Steps<volume_most_crossed>(count), Volume_spans{}, [&](const uint index, const Volume_spans clipped) __attribute__((always_inline)) {
            return clipped.joined(rows[index], {metal::max(held[index].first, from), metal::min(held[index].last, to)});
        });
    }
};

// --- [GRIDS]

template <typename Volume, typename... Level>
static inline auto volume_extent(const Volume volume, const Level... level) -> uint3 {
    return uint3(volume.get_width(level...), volume.get_height(level...), volume.get_depth(level...));
}

struct Grid_reads {
    const thread metal::array<metal::texture3d<float>, volume_stored_grids>& grids;

    auto operator()(const uint slot, const float3 share) const -> float4 { return grids[slot - 1U].sample(unit_linear, share, metal::level(0.0F)); }

    auto cells(const uint slot) const -> float3 { return float3(volume_extent(grids[slot - 1U])); }

    auto smooth(const uint slot, const float3 share) const -> float {
        const float3 extent = cells(slot);
        const float3 grid = share * extent - 0.5F;
        const float whole = metal::floor(grid.z);
        const float4 weights = Cubic_bspline{}(grid.z - whole)[0];
        const float2 sums = weights.xz + weights.yw;
        const float2 deep = whole + float2(-0.5F, 1.5F) + weights.yw / sums;
        const auto slab = [&](const float z) {
            return cubic_bspline_taps([&](const float2 at, const float weight) { return weight * (*this)(slot, float3(at, z) / extent).x; }, grid.xy, bool2(true));
        };
        return sums.x * slab(deep.x) + sums.y * slab(deep.y);
    }
};

// --- [MATTER]

struct Mixed_phase {
    const device Volume_matter* matter;
    metal::array<uint, volume_most_crossed> rows;
    metal::array<float, volume_most_crossed> shares;
    uint count;

    template <typename Value>
    auto mean(const Value value) const -> float {
        return fold(Steps<volume_most_crossed>(count), 0.0F, [&](const uint index, const float held) {
            return shares[index] > 0.0F ? held + shares[index] * value(shading_medium_phase(matter[rows[index]].phase)) : held;
        });
    }

    auto operator()(const float cosine) const -> float {
        return mean([&](const shading_medium_phase phase) { return phase(cosine); });
    }

    auto asymmetry() const -> float {
        return mean([](const shading_medium_phase phase) { return phase.asymmetry(); });
    }
};

struct Volume_mixture {
    graphics::shading::Medium<> medium;
    Mixed_phase phase;
    uint densest MEANING("Row of the filled volume that scatters most there, counted from 1. 0 for none");
};

struct Volumes {
    const device Volume_matter* matter;
    uint count;
    shading_texture_table glow;
    float2 footprint;
    float3 up;
    Grid_reads read;

    // --- [FOOTPRINT]

    auto pixel(const float place) const -> float { return metal::fma(footprint.y, place, footprint.x); }

    auto speck(const uint index, const float place) const -> float { return matter[index].flaming() ? metal::smoothstep(0.25F, 0.75F, pixel(place) / matter[index].stated.flame.width) : 0.0F; }

    // --- [FIELDS]

    auto lanes(const device Volume_box& box, const device field_picture& field, const float3 point) const -> float4 {
        const uint3 side(uint(field.sides[0]), uint(field.sides[1]), uint(field.sides[2]));
        const float3 share = box.share(point);
        const float3 repeated = metal::select(share, metal::fract(share), side == uint(shading_texture_wrap_periodic));
        const float3 folded = metal::select(repeated, 1.0F - metal::abs(1.0F - 2.0F * metal::fract(0.5F * share)), side == uint(shading_texture_wrap_mirror));
        const bool outside = metal::any(side == uint(shading_texture_wrap_transparent_black) && (share < 0.0F || share > 1.0F));
        return outside ? float4(-field.offset / field.gain()) : read(field.picture.slot, folded);
    }

    auto value(const device Volume_box& box, const device field_picture& field, const float3 point) const -> float {
        return metal::fma(field.gain(), lanes(box, field, point)[field.first], field.offset);
    }

    auto weighted(const device Volume_box& box, const device field_picture& field, const float3 point, const float3 fallback) const -> float3 {
        const auto sampled = [&] {
            const float4 stored = lanes(box, field, point);
            const float mass = field.weight != 0U ? stored[field.weight - 1U] : 1.0F;
            return mass > 0.0F ? field.gain() * stored.xyz / mass + field.offset : fallback;
        };
        return field.picture.slot != 0U ? sampled() : fallback;
    }

    template <typename Sample>
    [[gnu::always_inline]] auto drifting(const device Volume_matter& held, const float3 point, const Sample sample) const -> float {
        const device effect_volume& volume = held.stated;
        const auto traveled = [&](const device Volume_box& box, const device field_picture& field) {
            const float3 way = weighted(box, field, point, float3(0.0F)) * float3(field.extent);
            return sample(way.x * float3(box.axes[0]) + way.y * float3(box.axes[1]) + way.z * float3(box.axes[2]));
        };
        const float first = traveled(held.origin, volume.origin);
        const auto blended = [&] {
            const float phase = metal::fract(volume.origin.time / (volume.renewal > 0.0F ? volume.renewal : 1.0F));
            const float second = traveled(held.alternate, volume.alternate);
            return volume.origin.picture.slot != 0U ? metal::mix(first, second, metal::smoothstep(0.0F, 1.0F, metal::abs(2.0F * phase - 1.0F))) : second;
        };
        return volume.alternate.picture.slot != 0U ? blended() : first;
    }

    // --- [DENSITY]

    auto folded(const device Volume_matter& held, const Ray sight, const float first, const float width, const bool fine) const -> float {
        const float3 from = held.box.share(sight.origin + sight.direction * first);
        const float3 to = held.box.share(sight.origin + sight.direction * (first + width));
        const uint noise = held.places.noise();
        const float3 cell = 1.0F / read.cells(noise);
        const float3 middle = 0.5F * (from + to);
        const float3 rise = central_difference([&](const float3 at) { return read(noise, at).x; }, middle, cell) / (2.0F * cell * float3(held.stated.size));
        const auto level = [&](const float3 share) { return fine ? read.smooth(noise, share) : read(noise, share).x; };
        const float2 ends(level(from), level(to));
        const float stated = 0.5F * held.stated.sheet;
        const float drawn = metal::max(stated, 0.5F * pixel(first + width));
        const float reach = metal::max(metal::length(rise) * drawn, FLT_EPSILON);
        const Steps<effect_volume_most_layers> layers(metal::max(held.stated.layers, 1U));
        return stated / drawn * fold(layers, 0.0F, [&](const uint layer, const float before) {
            const float place = 0.25F + 0.5F * (float(layer) + 0.5F) / float(layers.count);
            return before + sheet_crossed((ends - place) / reach);
        });
    }

    auto given(const device Volume_matter& held, const float3 point) const -> float {
        const float level = held.stated.density.picture.slot != 0U ? metal::max(value(held.density, held.stated.density, point), 0.0F) : 1.0F;
        const auto condensed = [&] {
            const float place = Steam_mixing::place(level, held.stated.vapor.undiluted);
            const uint step = metal::min(uint(place), volume_steam_steps - 1U);
            return metal::mix(held.condensed[step], held.condensed[step + 1U], place - float(step));
        };
        return held.stated.vapor.temperature > 0.0F ? condensed() : level;
    }

    MEANING("Density with billows on the surface of what light does not pass, which rises within the depth of their edge to what stands behind it") auto billowing(
        const device Volume_matter& held, const float3 share, const float level, const float finest) const -> float {
        constexpr uint sizes = 10U;
        constexpr float seen = 0.01F;
        const effect_billows billows = held.stated.billows;
        const float2 surface = read(held.places.surface(), share).xy;
        const float extinction = held.stated.amount * graphics::shading::channel_mean(float3(held.absorption) + float3(held.scattering));
        const float hidden = -expm1(-extinction * surface.y * billows.turbulence);
        const auto risen = [&] {
            const float3 at = share * float3(held.stated.size) - float3(held.stated.drift);
            const float layer = metal::max(billows.interface, 0.25F * finest);
            const float distance = drifting(held, held.box.point(share), [&](const float3 way) {
                const float3 local = at - held.box.along(way) * float3(held.stated.size);
                return billowed<sizes>(local, surface.x, finest, billows, held.stated.noise.seed, hidden * billows.turbulence * billows.protrusion, layer);
            });
            return metal::mix(level, -expm1(metal::min(distance, 0.0F) / layer) * surface.y, hidden);
        };
        return hidden > seen ? risen() : level;
    }

    auto density(const device Volume_matter& held, const Ray sight, const float first, const float width, const float place, const bool fine) const -> float {
        const float3 point = sight.origin + sight.direction * place;
        const float3 share = held.box.share(point);
        const device effect_volume& own = held.stated;
        const float3 within = metal::min(share, 1.0F - share) * float3(own.size);
        const float edge = metal::min3(within.x, within.y, within.z);
        const auto filled = [&] {
            const float height = metal::max(metal::dot(point, up) - own.level, 0.0F);
            const float faded = own.feather > 0.0F ? metal::smoothstep(0.0F, own.feather, edge) : 1.0F;
            const float risen = own.falloff > 0.0F ? metal::exp(-own.falloff * height) : 1.0F;
            const float drawn = fine ? 2.0F * pixel(place) : 0.0F;
            const float level = given(held, point);
            const float stored = own.billows.turbulence > 0.0F ? billowing(held, share, level, drawn > 0.0F ? drawn : width) : level;
            const auto swung = [&] {
                const float swing = own.sheet > 0.0F ? folded(held, sight, first, width, fine) : read(held.places.noise(), share).x;
                return modulated(swing, own.variation * (own.calm > 0.0F ? metal::smoothstep(0.0F, own.calm, height) : 1.0F));
            };
            return own.amount * faded * risen * stored * (own.variation > 0.0F ? swung() : 1.0F);
        };
        return edge >= 0.0F ? filled() : 0.0F;
    }

    auto stained(const device Volume_matter& held, const float3 point) const -> graphics::shading::Medium<> {
        const device field_picture& field = held.stated.color;
        const float dyeing = held.stated.dyeing;
        const float3 color = metal::saturate(weighted(held.color, field, point, float3(held.stated.tint)));
        const float3 taken = metal::mix(float3(1.0F), -metal::log(metal::max(color, 1.0e-4F)), dyeing);
        const float3 scattering = float3(held.scattering) * taken * metal::mix(color, float3(1.0F), dyeing);
        return {(float3(held.absorption) + float3(held.scattering)) * taken - scattering, scattering, float3(held.emission)};
    }

    // --- [BETWEEN_TWO_PLACES]

    [[gnu::always_inline]] auto burned(const uint index, const Ray sight, const float first, const float width) const -> Burning_sheet {
        const device Volume_matter& held = matter[index];
        const effect_flame flame = held.stated.flame;
        const auto standing = [&](const float place) { return (held.box.share(sight.origin + sight.direction * place) - flame_foot) * float3(held.stated.size); };
        return burning_sheet(flame, standing(first), standing(first + width), pixel(first + width), held.stated.air);
    }

    auto between(const uint index, const Ray sight, const float first, const float width, const float place) const -> graphics::shading::Medium<> {
        const device Volume_matter& held = matter[index];
        const float3 point = sight.origin + sight.direction * place;
        const Fire_glow fire{glow, (held.places.fire - 1U) * uint(effect_fire_row_count), held.stated.fire.hottest};
        const auto flaming = [&] {
            const Burning_sheet sheet = burned(index, sight, first, width);
            const auto medium = stained(held, point);
            const float drawn = 1.0F - speck(index, first);
            return with<&graphics::shading::Medium<>::emission>(medium * (drawn * sheet.soot), drawn * (sheet.soot * fire.soot(sheet.temperatures) + sheet.burning * fire.reaction()));
        };
        const auto filled = [&] {
            const float level = density(held, sight, first, width, place, true);
            const auto hot = [&](const float along) { return value(held.temperature, held.stated.temperature, sight.origin + sight.direction * along); };
            const float3 glowing = held.stated.temperature.picture.slot != 0U && level > 0.0F ? level * fire.soot(float2(hot(first), hot(first + width))) : float3(0.0F);
            const float3 reacting = held.stated.burning.picture.slot != 0U ? metal::max(value(held.burning, held.stated.burning, point), 0.0F) * fire.reaction() : float3(0.0F);
            const auto medium = level > 0.0F ? stained(held, point) * level : graphics::shading::Medium<>{};
            return with<&graphics::shading::Medium<>::emission>(medium, medium.emission + glowing + reacting);
        };
        return held.flaming() ? flaming() : filled();
    }

    [[gnu::always_inline]] auto mixed(const thread Volume_spans& spans, const Ray sight, const float first, const float width, const float draw) const -> Volume_mixture {
        struct Summed {
            graphics::shading::Medium<> medium;
            metal::array<float, volume_most_crossed> scattered;
            float strongest;
            uint densest;
        };

        const Summed summed = fold(Steps<volume_most_crossed>(spans.count), Summed{}, [&](const uint index, const thread Summed& held) {
            const uint row = spans.rows[index];
            const float near = metal::max(first, spans.held[index].first);
            const float inside = metal::min(first + width, spans.held[index].last) - near;
            const auto added = [&] {
                const graphics::shading::Medium<> own = between(row, sight, near, inside, metal::fma(inside, draw, near)) * (inside / width);
                const float scattered = graphics::shading::channel_mean(own.scattering);
                const bool denser = scattered > held.strongest && !matter[row].flaming();
                auto shares = held.scattered;
                shares[index] = scattered;
                return Summed{held.medium + own, shares, denser ? scattered : held.strongest, denser ? row + 1U : held.densest};
            };
            return inside > 0.0F ? added() : held;
        });
        const float whole = graphics::shading::channel_mean(summed.medium.scattering);
        Volume_mixture mixture{summed.medium, {matter, spans.rows, summed.scattered, spans.count}, summed.densest};
        each(Steps<volume_most_crossed>(spans.count), [&](const uint index) { mixture.phase.shares[index] = safe_div(mixture.phase.shares[index], whole); });
        return mixture;
    }

    [[gnu::always_inline]] auto standing(const float3 point) const -> Volume_mixture {
        constexpr float brief = 1.0e-4F;
        const Ray here{point, float3(0.0F, 0.0F, 1.0F)};
        const Volume_spans around = spans(here, INFINITY);
        return mixed(around, here, 0.0F, brief, 0.5F);
    }

    auto slowest() const -> float {
        return fold(Steps<effect_volume_most>(count), 1.0F, [&](const uint index, const float held) {
            const auto carried = [&] {
                const graphics::shading::Medium<> medium{float3(matter[index].absorption), float3(matter[index].scattering), float3(0.0F)};
                const float3 transport = graphics::shading::diffusion_of(medium, shading_medium_phase(matter[index].phase).asymmetry()).transport;
                return metal::min(held, metal::min3(transport.x, transport.y, transport.z));
            };
            return matter[index].seen() ? carried() : held;
        });
    }

    // --- [RAYS]

    [[gnu::always_inline]] auto spans(const Ray sight, const float farthest) const -> Volume_spans {
        return fold(Steps<effect_volume_most>(count), Volume_spans{}, [&](const uint index, const Volume_spans held) __attribute__((always_inline)) {
            const device Volume_matter& own = matter[index];
            const float away = metal::distance(own.box.point(float3(0.5F)), sight.origin);
            const auto [first, last] = own.box.crossed(sight, own.flaming() ? pixel(away) : 0.0F);
            return own.seen() && speck(index, away) < 1.0F ? held.joined(index, {first, metal::min(last, farthest)}) : held;
        });
    }

    [[gnu::noinline]] auto depth(const float3 point, const float3 toward, const float distance, const uint samples, const float growth, const float offset) const -> float3 {
        const Ray sight{point, toward};
        return fold(Steps<effect_volume_most>(count), float3(0.0F), [&](const uint index, const float3 held) {
            const device Volume_matter& own = matter[index];
            const auto media = [&](const float place, const float width) {
                const float3 at = point + toward * place;
                const float from = metal::fma(-offset, width, place);
                const float level = own.flaming() ? burned(index, sight, from, width).soot : density(own, sight, from, width, place, false);
                return level > 0.0F ? stained(own, at) * level : graphics::shading::Medium<>{};
            };
            const auto taken = [&] {
                const auto [first, last] = own.box.crossed(sight);
                return graphics::shading::optical_depth(graphics::shading::Ray_path{{first, metal::min(last, distance)}}, Steps<effect_volume_most_shadow_samples>(samples), growth, offset, media);
            };
            return own.seen() && (!own.flaming() || own.stated.flame.soot > 0.0F) ? held + taken() : held;
        });
    }
};

#endif
