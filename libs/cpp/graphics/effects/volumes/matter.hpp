#pragma once

#include "fire.h"
#include "flames.h"
#include "froxels.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/fields/placement.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "scene.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { volume_stored_grids = effect_volume_most_grids + effect_volume_most, volume_levels = 4U, volume_level_cells = 8U };

#ifdef __METAL_VERSION__
constexpr constant float3 flame_foot(0.5F, 0.0F, 0.5F);
constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ROWS]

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

    auto along(const float3 way) const -> float3 { return float3(metal::dot(way, float3(axes[0])), metal::dot(way, float3(axes[1])), metal::dot(way, float3(axes[2]))); }

    auto share(const float3 point) const -> float3 { return along(point - float3(corner)); }

    auto edge(const uint axis) const -> float3 { return float3(axes[axis]) * safe_div(1.0F, metal::length_squared(float3(axes[axis]))); }

    auto point(const float3 share) const -> float3 { return float3(corner) + share.x * edge(0U) + share.y * edge(1U) + share.z * edge(2U); }

    auto crossed(const Ray sight) const -> shading::Ray_interval { return shading::box_interval(share(sight.origin), along(sight.direction), float3(0.0F), float3(1.0F)); }
#endif
};

struct Volume_grid {
    Volume_box box;
    float scale;
    float offset;
    uint32_t slot;
    uint32_t first;
    uint32_t weight;
    uint32_t sides[3];
#ifdef __METAL_VERSION__
    static auto of(const field_picture field) -> Volume_grid {
        return {
            Volume_box::of(field.place, float3(field.extent)),
            field.gain(),
            field.offset,
            field.picture.slot,
            field.first,
            field.weight,
            {uint(field.sides[0]), uint(field.sides[1]), uint(field.sides[2])}
        };
    }

    auto laid(const float3 share) const -> float4 {
        const uint3 side(sides[0], sides[1], sides[2]);
        const float3 turned = metal::fract(0.5F * share);
        const float3 repeated = metal::select(share, metal::fract(share), side == uint(metal_wrap_mode_code_periodic));
        const float3 folded = metal::select(repeated, 1.0F - metal::abs(1.0F - 2.0F * turned), side == uint(metal_wrap_mode_code_mirror));
        const bool3 outside = side == uint(metal_wrap_mode_code_black) && (share < 0.0F || share > 1.0F);
        return float4(folded, float(!metal::any(outside)));
    }

    template <typename Read>
    auto lanes(const float3 point, const Read read) const -> float4 {
        const float4 at = laid(box.share(point));
        return at.w > 0.0F ? read(slot, at.xyz) : float4(0.0F);
    }

    template <typename Read>
    auto value(const float3 point, const Read read) const -> float {
        const float4 at = laid(box.share(point));
        return at.w > 0.0F ? scale * read(slot, at.xyz)[first] + offset : 0.0F;
    }
#endif
};

struct Volume_matter {
    Volume_box box;
    Volume_grid density;
    Volume_grid temperature;
    Volume_grid burning;
    Volume_grid color;
    packed_float3 size;
    packed_float3 absorption;
    packed_float3 scattering;
    packed_float3 emission;
    packed_float3 tint;
    packed_float3 up;
    metal_phase_parameters phase;
    effect_volume_form form;
    float amount;
    float feather;
    float base;
    float falloff;
    float dyeing;
    float air;
    float hottest;
    uint32_t level;
    float sheet;
    uint32_t layers;
    float variation;
    float calm;
    effect_flame flame;
};

struct Volume_emitter {
    packed_float3 power;
    float spread;
    packed_float3 center;
    float reserved;
};

struct Volume_fire {
    effect_fire fire;
    metal_medium_parameters medium;
};

struct Volume_frame {
    effect_volume_view view;
    effect_froxels froxels;
    uint32_t volumes;
    uint32_t lamps;
    uint32_t distant;
    uint32_t burning;
    packed_float3 sun;
};

struct Volume_cells {
    uint32_t volume;
    uint32_t cells[3];
};

static_assert(sizeof(Volume_box) == 48U && sizeof(Volume_grid) == 80U && sizeof(Volume_matter) == 616U && alignof(Volume_matter) == 4U);
static_assert(sizeof(Volume_emitter) == 32U && sizeof(Volume_fire) == 120U && sizeof(Volume_frame) == 360U && sizeof(Volume_cells) == 16U);

#ifdef __METAL_VERSION__

// --- [SIGHT]

struct Volume_spans {
    struct Stretch {
        float last;
        float share;
    };

    metal::array<shading::Ray_interval, effect_volume_most> held;
    uint count;

    template <typename Step, typename State>
    auto over(const State start, const Step step) const -> State {
        return fold(Steps<effect_volume_most>(count), start, [&](const uint index, const State state) { return held[index].last > held[index].first ? step(held[index], state) : state; });
    }

    auto entered(const float place) const -> float {
        return over(float(INFINITY), [&](const shading::Ray_interval span, const float nearest) { return place < span.last ? metal::min(nearest, metal::max(span.first, place)) : nearest; });
    }

    auto stretch(const float place) const -> Stretch {
        return over(Stretch{INFINITY, 0.0F}, [&](const shading::Ray_interval span, const Stretch before) {
            const bool inside = span.first <= place && place < span.last;
            const float edge = inside ? span.last : span.first > place ? span.first : INFINITY;
            return Stretch{metal::min(before.last, edge), before.share + (inside ? 1.0F / metal::max(span.length(), FLT_MIN) : 0.0F)};
        });
    }

    auto crossed() const -> float {
        return over(0.0F, [](const shading::Ray_interval, const float before) { return before + 1.0F; });
    }

    auto within(const float from, const float to) const -> Volume_spans {
        Volume_spans clipped = *this;
        each(Steps<effect_volume_most>(count), [&](const uint index) { clipped.held[index] = {metal::max(held[index].first, from), metal::min(held[index].last, to)}; });
        return clipped;
    }
};

// --- [GRIDS]

template <typename Volume, typename... Level>
static inline auto volume_extent(const Volume volume, const Level... level) -> uint3 {
    return uint3(volume.get_width(level...), volume.get_height(level...), volume.get_depth(level...));
}

template <typename Grids>
struct Grid_reads {
    const thread Grids& grids;

    auto operator()(const uint slot, const float3 share) const -> float4 { return grids[slot - 1U].sample(bounded, share, metal::level(0.0F)); }

    auto cells(const uint slot) const -> float3 { return float3(volume_extent(grids[slot - 1U])); }

    auto smooth(const uint slot, const float3 share) const -> float {
        const float3 extent = cells(slot);
        const float3 grid = share * extent - 0.5F;
        const float3 whole = metal::floor(grid);
        const metal::float3x3 taps = unrolled<0, 3>(metal::float3x3(0.0F), [&](const int axis, metal::float3x3 held) {
            const float4 weights = Cubic_bspline{}(grid[axis] - whole[axis])[0];
            const float2 sums = weights.xz + weights.yw;
            held[0][axis] = whole[axis] - 0.5F + weights.y / sums.x;
            held[1][axis] = whole[axis] + 1.5F + weights.w / sums.y;
            held[2][axis] = sums.y;
            return held;
        });
        return fold(Steps<8U>(), 0.0F, [&](const uint tap, const float held) {
            const bool3 upper = (uint3(tap, tap >> 1U, tap >> 2U) & 1U) != 0U;
            const float3 weight = metal::select(1.0F - taps[2], taps[2], upper);
            return held + weight.x * weight.y * weight.z * (*this)(slot, metal::select(taps[0], taps[1], upper) / extent).x;
        });
    }
};

template <typename Grids>
Grid_reads(const thread Grids&) -> Grid_reads<Grids>;

// --- [MATTER]

static inline auto variation_at(const float variation, const float calm, const float height) -> float { return variation * (calm > 0.0F ? metal::smoothstep(0.0F, calm, height) : 1.0F); }

struct Mixed_phase {
    const device Volume_matter* matter;
    metal::array<float, effect_volume_most> shares;
    uint count;

    template <typename Value>
    auto mean(const Value value) const -> float {
        return fold(Steps<effect_volume_most>(count), 0.0F, [&](const uint index, const float held) {
            return shares[index] > 0.0F ? held + shares[index] * value(metal_phase_parameters(matter[index].phase)) : held;
        });
    }

    auto operator()(const float cosine) const -> float {
        return mean([&](const metal_phase_parameters phase) { return phase(cosine); });
    }

    auto asymmetry() const -> float {
        return mean([](const metal_phase_parameters phase) { return phase.asymmetry(); });
    }
};

struct Volume_mixture {
    shading::Medium<> medium;
    Mixed_phase phase;
    uint densest;
};

template <typename Read>
struct Volumes {
    const device Volume_matter* matter;
    uint count;
    metal_table_texture glow;
    float2 footprint;
    Read read;

    // --- [DENSITY]

    auto folded(const device Volume_matter& held, const Ray sight, const float first, const float width, const bool fine) const -> float {
        const float3 from = held.box.share(sight.origin + sight.direction * first);
        const float3 to = held.box.share(sight.origin + sight.direction * (first + width));
        const float3 cell = 1.0F / read.cells(held.level);
        const float3 middle = 0.5F * (from + to);
        const float3 rise = unrolled<0, 3>(float3(0.0F), [&](const int axis, float3 before) {
            const float3 step = metal::select(float3(0.0F), cell, int3(0, 1, 2) == axis);
            before[axis] = (read(held.level, middle + step).x - read(held.level, middle - step).x) / (2.0F * cell[axis] * held.size[axis]);
            return before;
        });
        const auto level = [&](const float3 share) { return fine ? read.smooth(held.level, share) : read(held.level, share).x; };
        const float2 ends(level(from), level(to));
        const float stated = 0.5F * held.sheet;
        const float drawn = metal::max(stated, 0.5F * metal::fma(footprint.y, first + width, footprint.x));
        const float reach = metal::max(metal::length(rise) * drawn, FLT_EPSILON);
        const Steps<effect_volume_most_layers> layers(metal::max(held.layers, 1U));
        return stated / drawn * fold(layers, 0.0F, [&](const uint layer, const float before) {
            const float place = 0.25F + 0.5F * (float(layer) + 0.5F) / float(layers.count);
            return before + sheet_crossed((ends - place) / reach);
        });
    }

    auto density(const device Volume_matter& held, const Ray sight, const float first, const float width, const float place, const bool fine) const -> float {
        const float3 point = sight.origin + sight.direction * place;
        const float3 share = held.box.share(point);
        const float3 within = metal::min(share, 1.0F - share) * float3(held.size);
        const float edge = metal::min3(within.x, within.y, within.z);
        const auto filled = [&] {
            const float faded = held.feather > 0.0F ? metal::smoothstep(0.0F, held.feather, edge) : 1.0F;
            const float height = metal::max(metal::dot(point, float3(held.up)) - held.base, 0.0F);
            const float risen = held.falloff > 0.0F ? metal::exp(-held.falloff * height) : 1.0F;
            const float stored = held.density.slot != 0U ? metal::max(held.density.value(point, read), 0.0F) : 1.0F;
            const float swung = held.level != 0U ? modulated(folded(held, sight, first, width, fine), variation_at(held.variation, held.calm, height)) : 1.0F;
            return held.amount * faded * risen * stored * swung;
        };
        return edge >= 0.0F ? filled() : 0.0F;
    }

    auto stained(const device Volume_matter& held, const float3 point) const -> shading::Medium<> {
        const auto sampled = [&] {
            const float4 lanes = held.color.lanes(point, read);
            const float borne = held.color.weight != 0U ? lanes[held.color.weight - 1U] : 1.0F;
            return borne > 0.0F ? held.color.scale * lanes.rgb / borne + held.color.offset : float3(held.tint);
        };
        const float3 color = metal::saturate(held.color.slot != 0U ? sampled() : float3(held.tint));
        const float3 taken = metal::mix(float3(1.0F), -metal::log(metal::max(color, 1.0e-4F)), held.dyeing);
        const float3 scattering = float3(held.scattering) * taken * metal::mix(color, float3(1.0F), held.dyeing);
        return {(float3(held.absorption) + float3(held.scattering)) * taken - scattering, scattering, float3(held.emission)};
    }

    // --- [BETWEEN_TWO_PLACES]

    auto burned(const uint index, const Ray sight, const float first, const float width) const -> Burning_sheet {
        const device Volume_matter& held = matter[index];
        const effect_flame flame = held.flame;
        const float3 foot = flame_foot * float3(held.size);
        const auto standing = [&](const float place) { return held.box.share(sight.origin + sight.direction * place) * float3(held.size) - foot; };
        return burning_sheet(flame, standing(first), standing(first + width), metal::fma(footprint.y, first + width, footprint.x), held.air);
    }

    auto between(const uint index, const Ray sight, const float first, const float width, const float place) const -> shading::Medium<> {
        const device Volume_matter& held = matter[index];
        const float3 point = sight.origin + sight.direction * place;
        const Fire_glow fire{glow, index * uint(effect_fire_rows), held.hottest};
        const auto flaming = [&] {
            const Burning_sheet sheet = burned(index, sight, first, width);
            const auto medium = stained(held, point);
            return with<&shading::Medium<>::emission>(medium * sheet.soot, sheet.soot * fire.soot(sheet.temperatures) + sheet.burning * fire.reaction());
        };
        const auto filled = [&] {
            const float level = density(held, sight, first, width, place, true);
            const auto hot = [&](const float along) { return held.temperature.value(sight.origin + sight.direction * along, read); };
            const float3 glowing = held.temperature.slot != 0U && level > 0.0F ? level * fire.soot(float2(hot(first), hot(first + width))) : float3(0.0F);
            const float3 reacting = held.burning.slot != 0U ? metal::max(held.burning.value(point, read), 0.0F) * fire.reaction() : float3(0.0F);
            const auto medium = level > 0.0F ? stained(held, point) * level : shading::Medium<>{};
            return with<&shading::Medium<>::emission>(medium, medium.emission + glowing + reacting);
        };
        return held.form == effect_volume_form_flame ? flaming() : filled();
    }

    auto mixed(const Volume_spans spans, const Ray sight, const float first, const float width, const float place) const -> Volume_mixture {
        struct Summed {
            Volume_mixture mixture;
            float strongest;
        };

        const Summed summed = fold(Steps<effect_volume_most>(count), Summed{{{}, {matter, {}, count}, 0U}, 0.0F}, [&](const uint index, Summed held) {
            const auto [near, far] = spans.held[index];
            const auto added = [&] {
                const shading::Medium<> own = between(index, sight, first, width, place);
                const float scattered = shading::channel_mean(own.scattering);
                const shading::Medium<> before = held.mixture.medium;
                held.mixture.medium = {before.absorption + own.absorption, before.scattering + own.scattering, before.emission + own.emission};
                held.mixture.phase.shares[index] = scattered;
                held.mixture.densest = scattered > held.strongest ? index : held.mixture.densest;
                held.strongest = metal::max(held.strongest, scattered);
                return held;
            };
            return place >= near && place <= far ? added() : held;
        });
        const float whole = shading::channel_mean(summed.mixture.medium.scattering);
        Volume_mixture mixture = summed.mixture;
        each(Steps<effect_volume_most>(count), [&](const uint index) { mixture.phase.shares[index] = safe_div(mixture.phase.shares[index], whole); });
        return mixture;
    }

    auto standing(const float3 point) const -> Volume_mixture {
        const Ray here{point, float3(0.0F, 0.0F, 1.0F)};
        return mixed(spans(here, INFINITY), here, 0.0F, 0.0F, 0.0F);
    }

    auto slowest() const -> float {
        return fold(Steps<effect_volume_most>(count), 1.0F, [&](const uint index, const float held) {
            const shading::Medium<> medium{float3(matter[index].absorption), float3(matter[index].scattering), float3(0.0F)};
            const float3 transport = shading::diffusion_of(medium, metal_phase_parameters(matter[index].phase).asymmetry()).transport;
            return metal::min(held, metal::min3(transport.x, transport.y, transport.z));
        });
    }

    // --- [RAYS]

    auto spans(const Ray sight, const float farthest) const -> Volume_spans {
        Volume_spans held{{}, count};
        each(Steps<effect_volume_most>(count), [&](const uint index) {
            const auto [first, last] = matter[index].box.crossed(sight);
            held.held[index] = {first, metal::min(last, farthest)};
        });
        return held;
    }

    auto depth(const float3 point, const float3 toward, const float distance, const uint samples, const float growth, const float offset) const -> float3 {
        const Ray sight{point, toward};
        return fold(Steps<effect_volume_most>(count), float3(0.0F), [&](const uint index, const float3 held) {
            const auto [first, last] = matter[index].box.crossed(sight);
            const auto media = [&](const float place, const float width) {
                const device Volume_matter& own = matter[index];
                const float3 at = point + toward * place;
                const float from = metal::fma(-offset, width, place);
                const float level = own.form == effect_volume_form_flame ? burned(index, sight, from, width).soot : density(own, sight, from, width, place, false);
                return level > 0.0F ? stained(own, at) * level : shading::Medium<>{};
            };
            return held + shading::optical_depth(shading::Ray_path{{first, metal::min(last, distance)}}, Steps<effect_volume_most_shadow_samples>(samples), growth, offset, media);
        });
    }
};

template <typename Read>
Volumes(const device Volume_matter*, uint, metal_table_texture, float2, Read) -> Volumes<Read>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint Most, typename Mixture, typename Source>
[[gnu::always_inline]] static inline auto marched_through(
    const shading::Traversal<> held, const Volume_spans spans, const uint samples, const metal_march_parameters march, const float2 draws, const Mixture mixture, const Source source)
    -> shading::Traversal<> {
    struct Walk {
        shading::Traversal<> held;
        float place;
        float travelled;
    };

    constexpr float resolved = 1.0e-5F;
    const float crossed = spans.crossed();
    const auto stepped = [&](const uint index, const Walk at, const float first) {
        const auto stretch = spans.stretch(first);
        const float wanted = crossed * shading::step_edge(metal::min(float(index + 1U) / float(samples), 1.0F), march.growth);
        const float last = metal::min(first + metal::max(wanted - at.travelled, resolved * crossed) / stretch.share, stretch.last);
        const auto taken = [&] {
            const float width = last - first;
            const float place = metal::fma(width, draws.x, first);
            const Volume_mixture here = mixture(first, width, place);
            const auto lit = [&](const auto, const auto segment) { return source(here, segment); };
            return Walk{at.held.through(here.medium, first, place, width, golden_sequence(index, draws.y), lit), last, at.travelled + width * stretch.share};
        };
        return last > first ? taken() : at;
    };
    const auto advanced = [&](const uint index, const Walk at) {
        const float first = spans.entered(at.place);
        return metal::isfinite(first) ? stepped(index, at, first) : Walk{at.held, at.place, crossed};
    };
    const auto continuing = [&, open = shading::unfinished(march.cutoff)](const Walk at) { return at.travelled < (1.0F - resolved) * crossed && open(at.held); };
    return fold(Steps<Most>(crossed > 0.0F ? samples + 2U * spans.count : 0U), Walk{held, 0.0F, 0.0F}, advanced, continuing).held;
}

#endif
