#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"

#include "field.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"

#include "noise.h"
#include "repeats.h"
#include "shapes.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_scatter_levels = 16, shading_scatter_layers = 16, shading_scatter_visits = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) shading_scatter_attitude {
    packed_float3 turn PARAMETER(parameter_unit_radian, -__FLT_MAX__, __FLT_MAX__, "Heading in the plane, tilt out of it and spin about the element's own axis") USUAL(-3.1415927F, 3.1415927F)
        LANES("heading", "tilt", "spin");
    packed_float3 spread PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Farthest an element departs from each angle to either side") LANES("heading", "tilt", "spin");
    packed_float3 rate PARAMETER(parameter_unit_radian_per_second, 0.0F, __FLT_MAX__, "Fastest tumble about each axis") LANES("heading", "tilt", "spin");
} shading_scatter_attitude;

typedef struct SUBJECT(pattern) shading_scatter_settings {
    float density PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of cells that hold an element. Few elements over fine cells fall at random, a full lattice is even. Where a field gives it, the radius or the light, it takes these for the most");
    float size PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Radius a draw of 1 takes");
    float gain PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Light or weight a draw of 1 takes") USUAL(0.0F, 4.0F);
    float attractor PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Follows the field from 0 to 1 that pulls elements up its slope, 0 for none");
    shading_random_distribution size_spread MEANING("Law of radii");
    shading_random_distribution gain_spread MEANING("Law of light or weight");
    shading_texture_table sites MEANING("Periodic tile of relaxed offsets and ranks in place of hashed ones");
    shading_texture_table stream MEANING("Directions elements align to, over the frame");
    shading_scatter_attitude attitude;
    packed_float4 ranks PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Correlation of size, gain, tint and phase with rank. Wider cells hold the rarer ranks") LANES("size", "gain", "tint", "phase");
    shading_random_seed seed;
    packed_float2 variation PARAMETER(parameter_unit_stop, 0.0F, __FLT_MAX__, "Farthest an element departs in radius and in gain, whatever its rank") USUAL(0.0F, 4.0F) LANES("size", "gain");
    packed_float2 travel PARAMETER(parameter_unit_drawing, -__FLT_MAX__, __FLT_MAX__, "Distance the field has moved");
    packed_float2 fall PARAMETER(parameter_unit_drawing, -__FLT_MAX__, __FLT_MAX__, "Distance a constant acceleration carries an element over its life");
    float spacing PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Distance between cells of the finest level") PER_PIECE;
    float separation PARAMETER(
        parameter_unit_drawing, 0.0F, __FLT_MAX__, "Least distance between two elements of a level. At the spacing they stand still in the middle of their cells, counted from the origin");
    float evenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of chance taken out of which cells hold an element");
    float attraction PARAMETER(parameter_unit_drawing, -__FLT_MAX__, __FLT_MAX__, "Farthest an element moves toward the attractor, or away from it when negative");
    float alignment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stream's direction an element's heading takes");
    float launch PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Distance an element flies along its heading over its life");
    float wander PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Farthest an element drifts about its place");
    float wander_rate PARAMETER(parameter_unit_hertz, 0.0F, __FLT_MAX__, "Turns that drift takes a second");
    float lifetime PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time before another element takes the place, 0 for never");
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its life an element takes to appear, the rest spent fading");
    float time PARAMETER(parameter_unit_second, -__FLT_MAX__, __FLT_MAX__, "Moment evaluated");
    float fade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Range of density over which an element appears");
    float zoom PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Levels the view has flown past");
    float parallax PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Doublings of travel from one level to the next");
    float recession PARAMETER(parameter_unit_one, 1.0F, __FLT_MAX__, "Distance of each layer over the one before it");
    uint32_t levels PARAMETER(parameter_unit_one, 0, shading_scatter_levels, "Levels of cells, each twice as wide as the level before it and holding a quarter of its elements");
    uint32_t layers PARAMETER(parameter_unit_one, 0, shading_scatter_layers, "Copies of the field in depth, each farther, smaller and slower");
    uint32_t flying MEANING("Levels wrap as the view flies past them");
} shading_scatter_settings;

typedef enum __attribute__((enum_extensibility(closed))) field_scatter_reading : uint32_t {
    field_scatter_reading_covered MEANING("Share of the pixel elements cover, each as far as its gain, then the gain, draw and age of the one on top"),
    field_scatter_reading_within MEANING("Place inside the element on top along its own axes, in shares of its radius from its middle, then its draw and its radius, all 0 where none stands")
} field_scatter_reading;

typedef struct SUBJECT(pattern) field_scatter {
    shading_scatter_settings elements MEANING("Elements over the plane of its place, in the lengths of its basis. Its time is added to that of the field");
    field_placement place SUBJECT(pattern);
    uint32_t clock FIELD("Field whose seconds the elements live by, counted from 1, 0 for the time of the picture");
    packed_float2 drift PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Length the elements travel a second") LANES("across", "up") SUBJECT(motion);
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius over which the rim of an element fades") SUBJECT(form);
    field_scatter_reading reading;
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(const Field_site& at, const Read& read) const -> Field_sample;
#endif
} field_scatter;

static_assert(sizeof(shading_scatter_attitude) == 36U && alignof(shading_scatter_attitude) == 4U);
static_assert(sizeof(shading_scatter_settings) == 256U && alignof(shading_scatter_settings) == 8U);
static_assert(sizeof(field_scatter) == 304U && alignof(field_scatter) == 8U && __builtin_offsetof(field_scatter, clock) == 284U);

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Scatter_lattice {
    float2 origin;
    int2 shift;
    float cell;
    float depth;
    float share;
    int layer;
    float scale = 1.0F;
    float margin = 0.0F;
    float pitch = 0.0F;
};

struct Scatter_element {
    float4 draw;
    float2 site;
    float size;
    float gain;
    float magnitude;
    float share;
    float age;
    uint key;

    auto disc(const float2 offset, const float softness, const float pixel) const -> float {
        return pixel > 0.0F ? soft_disc_coverage(size, offset, softness, float2(pixel)) : float(metal::length(offset) < size);
    }
};

struct Scatter_numbers {
    float density;
    float size;
    float gain;
    float attractor;
};

struct Scatter_plain {
    auto operator()(const shading_scatter_settings& scatter, const float2) const -> Scatter_numbers { return {scatter.density, scatter.size, scatter.gain, scatter.attractor}; }

    auto operator()(const shading_texture_table, const float2) const -> float2 { return float2(0.0F); }
};

struct Facing {
    float4 attitude;
    float3 axis;
    float2 lean;
    float squeeze;

    Facing(const float4 turn, const float thinness)
        : attitude(turn), axis(rotated(turn, float3(0.0F, 0.0F, 1.0F))), lean(safe_normalize(axis.xy, FLT_EPSILON)), squeeze(metal::max3(metal::abs(axis.z), thinness, FLT_EPSILON)) {}

    auto upright() const -> bool { return squeeze >= 1.0F; }

    auto local(const float2 offset) const -> float2 {
        const float3 lifted(offset, -metal::dot(offset, axis.xy) / metal::copysign(squeeze, axis.z));
        return graphics::shading::inverse_rotated(attitude, lifted).xy;
    }

    template <typename Distance>
    auto steepness(const Distance distance, const float2 offset, const float pixel) const -> float {
        return upright() ? 1.0F : metal::max(metal::length(central_difference(distance, offset, 0.5F * pixel)) / pixel, 1.0F);
    }
};

struct Scatter {
    static constexpr constant uint strata_limit = uint(shading_scatter_levels + 1) * uint(shading_scatter_layers);
    static constexpr constant uint cell_limit = 64U;
    static constexpr constant uint crowd = 8U;

    struct Cohort {
        uint index = 0U;
        float phase = 0.0F;
    };

    struct Even {
        auto operator()(const float2 place) const -> float2 { return place; }

        auto share(const float2) const -> float { return 1.0F; }
    };

    struct Band {
        Scatter_lattice lattice;
        Cell_window<2> window;
        float2 target;
        float slope;
        float across;
        bool major_x;
        uint width;
        uint count;

        auto cell(const uint index) const -> int2 {
            const int2 step = cell_at(index, uint2(width, cell_limit));
            const int column = window.low.x + step.y;
            const auto swept = [&] {
                const float low = metal::ceil(metal::nextafter(metal::fma(float(column) - target.x, slope, target.y) - across, -INFINITY));
                return low > float(window.low.y) ? metal::max(window.low.y, int(low)) : window.low.y;
            };
            const int2 found(column, (metal::isfinite(across) ? swept() : window.low.y) + step.x);
            return major_x ? found : found.yx;
        }
    };

    shading_scatter_settings settings;
    Distribution size;
    Distribution gain;
    float jitter;
    uint field;
    Cohort cohort;
    int2 period MEANING("Cells of the finest level after which its places repeat, 0 for never") = int2(0);

    [[gnu::always_inline]] Scatter(const shading_scatter_settings given)
        : settings(given),
          size(given.size_spread),
          gain(given.gain_spread),
          jitter(metal::is_null_texture(given.sites) ? 1.0F - metal::saturate(safe_div(given.separation, given.spacing)) : 2.0F),
          field(branch(seeded(given.seed), 1U)),
          cohort(timed(given.time, given.lifetime)) {}

    static auto even_rank(const float random, const int3 cell, const uint stream, const float evenness) -> float {
        return evenness > 0.0F ? trapezoid_cdf(metal::mix(random, even_strata(as_type<uint2>(cell.xy), branch(stream, as_type<uint>(cell.z))), evenness), float2(1.0F - evenness, evenness)) : random;
    }

    // --- [LATTICES]

    auto levels() const -> uint { return metal::min(settings.levels, uint(shading_scatter_levels)); }

    auto layers() const -> int { return int(metal::min(metal::max(settings.layers, 1U), uint(shading_scatter_layers))); }

    auto phase() const -> float { return settings.flying != 0U ? metal::fract(settings.zoom) : 0.0F; }

    auto start() const -> int { return -int(phase() > 0.0F); }

    auto strata() const -> uint {
        const bool held = settings.levels > 0U && settings.spacing > 0.0F && settings.density > 0.0F;
        return held ? uint((int(levels()) - start()) * layers()) : 0U;
    }

    auto recession(const int behind) const -> float { return behind > 0 ? metal::powr(settings.recession, -float(behind)) : 1.0F; }

    auto margin() const -> float { return metal::abs(settings.attraction) + settings.wander + (settings.lifetime > 0.0F ? settings.launch + metal::length(float2(settings.fall)) : 0.0F); }

    auto lattice(const int stratum) const -> Scatter_lattice {
        const int strata = int(levels()) - start();
        const int behind = layers() > 1 ? layers() - 1 - (stratum - start()) / strata : 0;
        const int level = layers() > 1 ? start() + (stratum - start()) % strata : stratum;
        const float zoom = settings.flying != 0U ? settings.zoom : 0.0F;
        const float depth = float(level) + phase();
        const float scale = recession(behind);
        const float cell = settings.spacing * metal::fast::exp2(depth) * scale;
        const int layer = as_type<int>(uint(level) - wrap_hash_cell<uint>(metal::floor(zoom)) + (uint(behind) << 16U));
        const float2 shift = settings.separation < settings.spacing ? unit_draws(int4(layer, 0, 0, 0), branch(seeded(settings.seed), 0U)).xy : float2(0.0F);
        const Lattice<2> point = lattice_at(float2(settings.travel), metal::fast::exp2(settings.parallax * depth) * scale / cell).shifted(-shift);
        const float share = metal::select(1.0F - phase() * float(level + 1 == int(levels())), phase(), level < 0);
        return {point.local * cell, point.cell, cell, depth, share, layer, scale, scale * margin(), cell};
    }

    // --- [ELEMENTS]

    template <typename Read, typename Place = Even>
    [[gnu::always_inline]] auto element(const Scatter_lattice level, const int2 cell, const float finest, const Read read, const Place place = {}) const -> Scatter_element {
        const int2 shifted = as_type<int2>(as_type<uint2>(cell) - as_type<uint2>(level.shift));
        const int3 key = int3(metal::any(period > 0) ? wrapped_cell<true>(shifted, int2(metal::rint(float2(period) * (settings.spacing / level.cell)))) : shifted, level.layer);
        const bool living = settings.lifetime > 0.0F;
        const float turn = living ? cohort.phase + unit_draws(int4(key, -1), field).x : 0.0F;
        const float cycle = metal::floor(turn);
        const float age = turn - cycle;
        const uint4 words = hashed(int4(key, as_type<int>(cohort.index + uint(int(cycle)))), field);
        const float4 draws = unit_draws(words);
        const float3 offset = metal::is_null_texture(settings.sites) ? float3(jitter * (draws.xy - 0.5F), even_rank(draws.z, key, field, settings.evenness))
                                                                     : texel(settings.sites, key.xy, shading_texture_wrap_periodic, shading_texture_wrap_periodic).xyz;
        const float2 raw = metal::fma(float2(level.cell), float2(cell) + 0.5F + offset.xy, level.origin);
        const float open = offset.z < settings.density ? place.share(raw) : 0.0F;
        const auto entered = [&] {
            const float2 placed = place(raw);
            const auto moved = [&] {
                const float2 launched = living && settings.launch > 0.0F ? (settings.launch * age) * bearing(heading(stream(read, placed), unit_draws(words.x, 0U, 1U).x)) : float2(0.0F);
                const float2 wandered = settings.wander > 0.0F ? settings.wander * wandering(settings.time, settings.wander_rate, words.x) : float2(0.0F);
                return placed + level.scale * (pulled(read, placed) + launched + (living ? age * age * float2(settings.fall) : float2(0.0F)) + wandered);
            };
            const float2 site = level.margin == 0.0F ? placed : moved();
            const Scatter_numbers there = read(settings, site);
            const float excess = there.density * open - offset.z;
            const auto standing = [&]() -> Scatter_element {
                const float2 ends = tails(level.depth);
                const float tail = metal::mix(ends.x, ends.y, draws.w);
                const uint4 second = pcg(words);
                const float4 draw = unit_draws(second);
                const float4 ranks(settings.ranks);
                const float4 own = metal::any(metal::abs(ranks.xy) < 1.0F) || metal::any(float2(settings.variation) != 0.0F) ? unit_draws(pcg(second)) : float4(0.5F);
                const float2 values = metal::max(float2(there.size, there.gain), 0.0F) * metal::fast::exp2((2.0F * own.zw - 1.0F) * float2(settings.variation));
                const float4 places = correlated(tail, float4(own.xy, 1.0F - draw.xy), ranks);
                const float2 scaled = values * float2(size(places.x) * level.scale, gain(places.y));
                const float radius = metal::max(scaled.x, finest);
                const float kept = radius > 0.0F ? scaled.x / radius : 0.0F;
                const float onset = metal::saturate(settings.onset);
                const float envelope = !living ? 1.0F : age < onset ? metal::sinpi(0.5F * age / onset) : onset < 1.0F ? metal::cospi(0.5F * (age - onset) / (1.0F - onset)) : 1.0F;
                const float held = settings.fade > 0.0F ? metal::saturate(excess / settings.fade) : 1.0F;
                return {float4(1.0F - places.zw, draw.zw), site, radius, scaled.y * kept * kept, -0.5F * metal::log2(tail), held * envelope * level.share, age, words.x};
            };
            return excess > 0.0F ? standing() : Scatter_element{};
        };
        return open > 0.0F ? entered() : Scatter_element{};
    }

    template <typename Read>
    [[gnu::always_inline]] auto element(const float2 point, const float rank, const float finest, const Read read) const -> Scatter_element {
        const float most = float(levels());
        const float level = metal::min(-0.5F * metal::log2(1.0F - rank * (1.0F - metal::exp2(-2.0F * most))), most - 1.0F);
        const Scatter_lattice held = lattice(int(level));
        return element(held, int2(metal::floor((point - held.origin) / held.cell)), finest, read);
    }

    template <typename Read>
    [[gnu::always_inline]] auto attitude(const Scatter_element element, const Read read) const -> float4 {
        const shading_scatter_attitude held = settings.attitude;
        const float3 draw = unit_draws(element.key, 0U, 1U).xyz;
        const float3 pace = unit_draws(element.key, 0U, 2U).xyz;
        const float2 still = float3(held.turn).yz + (2.0F * draw.yz - 1.0F) * float3(held.spread).yz;
        return attitude_of(float3(heading(stream(read, element.site), draw.x), still) + settings.time * (2.0F * pace - 1.0F) * float3(held.rate));
    }

    // --- [EXPECTATIONS]

    auto most(const Scatter_lattice level) const -> float2 {
        const float2 ends = tails(level.depth);
        const auto largest = [&](const Distribution& law, const float correlation) { return law(correlation >= 1.0F ? ends.x : correlation <= -1.0F ? 1.0F - ends.y : 0.0F); };
        const float2 limits = metal::max(float2(settings.size, settings.gain), 0.0F) * metal::exp2(metal::abs(float2(settings.variation)));
        return limits * float2(largest(size, settings.ranks.x), largest(gain, settings.ranks.y)) * float2(level.scale, 1.0F);
    }

    auto present(const float dense) const -> float {
        const float2 filled = metal::max(float2(dense, dense - 1.0F), 0.0F);
        const float2 rim = metal::min(filled, settings.fade);
        const float2 risen = filled - rim * (1.0F - 0.5F * safe_div(rim, float2(settings.fade)));
        return (risen.x - risen.y) * (settings.lifetime > 0.0F ? M_2_PI_F : 1.0F);
    }

    auto moments(const Scatter_lattice level) const -> float2 {
        const float2 stops = M_LN2_F * float2(2.0F, 1.0F) * float2(settings.variation);
        const float2 spread = safe_div(metal::sinh(stops), stops, float2(1.0F));
        const auto ranked = [&](const float tail) {
            const float area = correlated_mean(tail, settings.ranks.x, [&](const float at) {
                const float radius = size(at);
                return radius * radius;
            });
            return float2(area, area * correlated_mean(tail, settings.ranks.y, gain));
        };
        const float2 sums = ranked_mean(level.depth, metal::all(float4(settings.ranks).xy == 0.0F), ranked);
        return spread * float2(sums.x * level.scale * level.scale, safe_div(sums.y, sums.x));
    }

    template <typename Tint>
    [[gnu::always_inline]] auto tint(const Scatter_lattice level, const Tint color) const -> decltype(color(0.0F)) {
        return ranked_mean(level.depth, settings.ranks.z == 0.0F, [&](const float tail) { return correlated_mean(tail, settings.ranks.z, [&](const float at) { return color(1.0F - at); }); });
    }

    auto facing() const -> float {
        const float turned = settings.attitude.turn.y;
        const float spread = metal::abs(settings.attitude.spread.y) + metal::abs(settings.time * settings.attitude.rate.y);
        const auto swept = [](const float tilt) {
            const float turns = metal::rint(tilt * M_1_PI_F);
            return 2.0F * turns + metal::sin(tilt - M_PI_F * turns);
        };
        return spread > metal::sqrt(FLT_EPSILON) ? (swept(turned + spread) - swept(turned - spread)) / (2.0F * spread) : metal::abs(metal::cos(turned));
    }

    // --- [TRAVERSAL]

    static auto window(const Scatter_lattice level, const float2 at, const float2 low, const float2 high, const float jitter, const float2 axis = float2(0.0F), const float width = 0.0F) -> Band {
        const float2 point = (at - level.origin) / level.cell - 0.5F;
        const float margin = 0.5F * jitter + level.margin / level.cell;
        const int2 first = int2(metal::ceil(metal::nextafter(point + low / level.cell - margin, float2(-INFINITY))));
        const int2 last = int2(metal::floor(metal::nextafter(point + high / level.cell + margin, float2(INFINITY))));
        const bool swept = metal::any(axis != 0.0F);
        const bool major_x = !swept || metal::abs(axis.x) > metal::abs(axis.y);
        const float2 major = major_x ? axis : axis.yx;
        const float across = swept ? (width / level.cell + margin * (metal::abs(axis.x) + metal::abs(axis.y))) / metal::abs(major.x) : INFINITY;
        const auto cells = Cell_window<2>::between(major_x ? first : first.yx, major_x ? last : last.yx, cell_limit);
        const uint wide = metal::min(cells.extent.y, Steps<cell_limit>(2.0F * across + 2.0F).count);
        return {level, cells, major_x ? point : point.yx, swept ? major.y / major.x : 0.0F, across, major_x, wide, level.share > 0.0F ? cells.extent.x * wide : 0U};
    }

    template <typename Reach>
    [[gnu::always_inline]] auto window(const Scatter_lattice level, const float2 at, const Reach reach, const float finest) const -> Band {
        const float2 limits = most(level);
        const float spread = reach(metal::max(limits.x, finest), limits.y, level);
        return window(level, at, float2(-spread), float2(spread), jitter);
    }

    template <typename T, typename Read, typename Paint, typename Place = Even>
    [[gnu::always_inline]] auto visited(const Band plan, const uint index, const float2 at, const float finest, const Read read, const T held, const Paint paint, const Place place = {}) const -> T {
        const Scatter_element found = element(plan.lattice, plan.cell(index), finest, read, place);
        return found.share > 0.0F ? paint(held, found, at - found.site, plan.lattice) : held;
    }

    template <uint Most = shading_scatter_visits, typename T, typename Reach, typename Read, typename Paint>
    [[gnu::always_inline]] auto fold(const float2 at, const Reach reach, const float finest, const Read read, const T initial, const Paint paint, const float area = 0.0F) const -> T {
        const auto opened = [&](const uint stratum) {
            const Scatter_lattice whole = lattice(start() + int(stratum));
            return window(with<&Scatter_lattice::share>(whole, whole.share * resolved(whole, area)), at, reach, finest);
        };
        return fold_groups(Steps<Most>(), strata(), initial, opened, [&](const Band plan, const uint index, const T held) __attribute__((always_inline)) {
            return visited(plan, index, at, finest, read, held, paint);
        });
    }

    template <typename T, typename Average>
    [[gnu::always_inline]] auto averaged(const float area, const T initial, const Average average) const -> T {
        const float finest = metal::ldexp(settings.spacing, start()) * recession(layers() - 1);
        return ::fold(Steps<strata_limit>(area > float(crowd) * finest * finest ? strata() : 0U), initial, [&](const uint stratum, const T held) __attribute__((always_inline)) {
            const Scatter_lattice level = lattice(start() + int(stratum));
            const float unseen = level.share * (1.0F - resolved(level, area));
            return unseen > 0.0F ? average(held, level, unseen * present(settings.density) / (level.cell * level.cell)) : held;
        });
    }

private:
    static auto timed(const float time, const float lifetime) -> Cohort {
#pragma METAL fp math_mode(safe)
        constexpr int bits = metal::numeric_limits<uint>::digits / 2;
        const auto turned = [&] {
            const float epoch = metal::ldexp(lifetime, bits);
            const float whole = coordinate_remainder(metal::abs(time), metal::ldexp(epoch, bits));
            const float partial = coordinate_remainder(whole, epoch);
            const float remainder = coordinate_remainder(partial, lifetime);
            const uint turn = (uint(metal::rint((whole - partial) / epoch)) << bits) + uint(metal::rint((partial - remainder) / lifetime));
            return Cohort{time < 0.0F ? 0U - turn : turn, metal::copysign(remainder / lifetime, time)};
        };
        return lifetime > 0.0F && metal::isfinite(time) ? turned() : Cohort{};
    }

    [[gnu::noinline]] static auto even_strata(const uint2 cell, const uint stream) -> float { return sample_sequence(cell, 0U, stream)(0U).square.x; }

    [[gnu::noinline]] static auto wandering(const float time, const float rate, const uint key) -> float2 {
        const auto phase = lattice_at(time, rate);
        return metal::clamp(float2(perlin_noise(phase, key), perlin_noise(phase, ~key)), -M_SQRT1_2_F, M_SQRT1_2_F);
    }

    template <typename Value>
    static auto correlated_mean(const float tail, const float correlation, const Value value) -> decltype(value(0.0F)) {
        return metal::abs(correlation) >= 1.0F ? value(correlated(tail, tail, correlation)) : tail_mean(float2(0.0F, 1.0F), [&](const float own) { return value(correlated(tail, own, correlation)); });
    }

    template <typename Ranked>
    auto ranked_mean(const float depth, const bool independent, const Ranked ranked) const -> decltype(ranked(0.5F)) {
        return independent ? ranked(0.5F) : tail_mean(tails(depth), ranked);
    }

    auto resolved(const Scatter_lattice level, const float area) const -> float { return metal::saturate(2.0F - area / (float(crowd) * level.cell * level.cell)); }

    auto tails(const float depth) const -> float2 {
        const float rarest = metal::exp2(-2.0F * float(metal::max(levels(), 1U)));
        return metal::saturate((metal::exp2(-2.0F * (depth + float2(1.0F, 0.0F))) - rarest) / (1.0F - rarest));
    }

    template <typename Read>
    auto stream(const Read& read, const float2 site) const -> float2 {
        return settings.alignment > 0.0F && !metal::is_null_texture(settings.stream) ? read(settings.stream, site) : float2(0.0F);
    }

    auto heading(const float2 along, const float draw) const -> float {
        const bool aligned = settings.alignment > 0.0F && metal::any(along != 0.0F);
        const float spread = (2.0F * draw - 1.0F) * settings.attitude.spread.x;
        return settings.attitude.turn.x + (aligned ? metal::precise::atan2(along.y, along.x) + (1.0F - settings.alignment) * spread : spread);
    }

    template <typename Read>
    [[gnu::always_inline]] auto pulled(const Read read, const float2 site) const -> float2 {
        const auto drawn = [&] {
            const float2 slope = central_difference([&](const float2 at) { return read(settings, at).attractor; }, site, settings.spacing) / (2.0F * settings.spacing);
            const float steep = metal::length(slope);
            const float level = steep > 0.0F ? read(settings, site).attractor : 0.0F;
            const float remaining = settings.attraction > 0.0F ? 1.0F - level : level;
            return steep > 0.0F ? slope * (metal::copysign(metal::min(metal::abs(settings.attraction), remaining / steep), settings.attraction) / steep) : float2(0.0F);
        };
        return settings.attraction != 0.0F && settings.attractor != 0.0F ? drawn() : float2(0.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
[[gnu::always_inline]] inline auto field_scatter::operator()(const Field_site& at, const Read& read) const -> Field_sample {
    struct Topmost {
        Scatter_element element;
        Dual<2> bare;
    };

    const auto evaluated = [&]() __attribute__((always_inline)) -> Field_sample {
        const Field_site laid = place(read.placed(read.timed(at, clock), place.basis));
        const float widest = elements.spacing * metal::exp2(float(metal::clamp(elements.levels, 1U, uint(shading_scatter_levels)) - 1U));
        const Lattice_repeat repeat = Lattice_repeat::fitted(laid.period().xy, float2(widest));
        const float2 stretch = widest / repeat.pitch;
        const metal::float2x2 steps(laid.dx.xy * stretch, laid.dy.xy * stretch);
        const float2 here = laid.point.xy * stretch;
        const float pixel = metal::max(metal::length(steps[0]), metal::length(steps[1]));
        const shading_scatter_settings moved =
            with<&shading_scatter_settings::time, &shading_scatter_settings::travel>(elements, elements.time + laid.time, packed_float2(float2(elements.travel) + laid.time * float2(drift) * stretch));
        const Scatter drawn = with<&Scatter::period>(Scatter(moved), int2(repeat.count * (widest / elements.spacing)));
        const auto dual2 = [](const float2 value, const metal::float2x2 rate) -> Dual_vector<2, 2> {
            const metal::float2x2 transposed = metal::transpose(rate);
            return {{{Dual<2>(value.x, transposed[0]), Dual<2>(value.y, transposed[1])}}};
        };
        const bool covering = reading == field_scatter_reading_covered;
        const float area = covering ? pixel * pixel : 0.0F;
        const Topmost empty{Scatter_element{}, Dual<2>(1.0F)};
        const Topmost beneath = covering
                                    ? drawn.averaged(area,
                                          empty,
                                          [&](const Topmost& held, const Scatter_lattice level, const float count) {
                                              const float2 moments = drawn.moments(level);
                                              const float gain = moments.y * metal::max(elements.gain, 0.0F);
                                              const float side = metal::max(elements.size, 0.0F);
                                              const float cover = -expm1(-M_PI_F * soft_disc_share(softness) * count * moments.x * side * side * metal::saturate(gain));
                                              return Topmost{
                                                  with<&Scatter_element::draw, &Scatter_element::gain, &Scatter_element::share, &Scatter_element::age>(held.element, float4(0.5F), gain, 1.0F, 0.5F),
                                                  held.bare * (1.0F - cover)
                                              };
                                          })
                                    : empty;
        const Topmost found = drawn.fold<3U * shading_scatter_visits>(
            here,
            [=](const float size, const float, const Scatter_lattice) { return size + M_SQRT1_2_F * pixel; },
            0.0F,
            Scatter_plain{},
            beneath,
            [&](const Topmost& held, const Scatter_element element, const float2 offset, const Scatter_lattice) {
                const float covered = element.disc(offset, softness, pixel);
                const auto taken = [&] {
                    const float width = softness * element.size;
                    const Dual<2> rim =
                        (1.0F - smoothstep(element.size - width - 0.5F * pixel, element.size + 0.5F * pixel, length(dual2(offset, steps)))) * metal::saturate(safe_div(element.size, pixel, 1.0F));
                    const Dual<2> shaped = with<&Dual<2>::value, &Dual<2>::variance>(rim, covered, covered * (1.0F - covered) * metal::saturate(1.0F - safe_div(width, pixel)));
                    return Topmost{element, held.bare * (1.0F - shaped * metal::saturate(element.gain * element.share))};
                };
                return covered > 0.0F ? (covering ? taken() : Topmost{element, held.bare}) : held;
            },
            area);
        switch (reading) {
        case field_scatter_reading_covered:
            return Field_sample(beyond_slope(1.0F - found.bare), Dual<2>(found.element.gain * found.element.share), Dual<2>(found.element.draw.z), Dual<2>(found.element.age));
        case field_scatter_reading_within: {
            const Facing facing(drawn.attitude(found.element, Scatter_plain{}), 0.0F);
            const float share = safe_div(1.0F, found.element.size);
            const auto local = dual2(share * facing.local(here - found.element.site), metal::float2x2(share * facing.local(steps[0]), share * facing.local(steps[1])));
            return Field_sample(local[0], local[1], Dual<2>(found.element.draw.z), Dual<2>(found.element.size));
        }
        }
    };
    return elements.spacing > 0.0F ? evaluated() : Field_sample();
}

#endif
