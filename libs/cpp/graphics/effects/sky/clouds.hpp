#pragma once

#include "air.h"
#include "clouds.h"
#include "data/outcomes/borrowed.hpp"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "picture.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/patterns/density.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/weather.h"
#else
#include <cmath>
#include <cstdint>
#include <expected>
#include <span>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET float cloud_lobe_datum = 0.25F;
PRESET float cloud_lobe_widest = 0.85F;
PRESET float cloud_lifting = 0.3F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Cloud_row {
    effect_cloud_deck deck;
    metal_table_texture_3d grid;
    metal_table_texture places MEANING("Coverage, base, depth and water over the ground, then refinement beside them. None where the deck follows no field");
    packed_float2 heights MEANING("Least and greatest height any of its matter reaches");
    packed_float2 travel MEANING("Meters from the ground under the eye to the origin of the deck");
    packed_float2 carried MEANING("Meters the wind has carried that origin over the ground of the scene");
    packed_float2 shaded MEANING("Place of the deck in the middle of the volume that holds its shade");
    packed_float2 placed MEANING("Place of the scene in the middle of the picture of places");
    float scale MEANING("Meters from the middle of both over which their cells double");
    float span MEANING("Doublings from the middle to the side");
    float reach MEANING("Farthest its matter stands from the body before billows");
    float spacing MEANING("Mean distance between its clouds");
    float filled MEANING("Share of the ground under them where every place holds one");
    float standing MEANING("Mean height of them over the tallest");
    float transport MEANING("Share of its optical depth that turns light back");
    float time MEANING("Seconds on the clock its clouds live by");
    float boiled MEANING("Meters its billows have climbed");
};

struct Cloud_march {
    uint32_t count;
    uint32_t bodies;
    uint32_t samples;
    uint32_t octaves;
    uint32_t near_steps;
    uint32_t lamps;
    uint32_t frame;
    float reach;
};

struct Cloud_shade {
    packed_float3 toward MEANING("Unit direction toward each light, y up")[effect_sky_most_bodies];
    uint32_t bodies;
    uint32_t steps;
    float ground MEANING("Radius of the planet");
    float reach;
};

struct Cloud_frame {
    effect_sky_lens lens MEANING("Camera over the ground under the eye");
    packed_float3 travel MEANING("Meters from the ground under the eye to the origin of each deck")[effect_cloud_most_decks];
    float ground;
};

static_assert(sizeof(Cloud_row) == sizeof(effect_cloud_deck) + 96U && alignof(Cloud_row) == 8U && __builtin_offsetof(Cloud_row, places) == sizeof(effect_cloud_deck) + 8U
              && __builtin_offsetof(Cloud_row, scale) == sizeof(effect_cloud_deck) + 56U);
static_assert(sizeof(Cloud_march) == 32U && sizeof(Cloud_shade) == 64U && sizeof(Cloud_frame) == sizeof(effect_sky_lens) + 100U);

#ifdef __METAL_VERSION__

struct Cloud_grid {
    float scale;
    float span;

    static auto of(const device Cloud_row& row) -> Cloud_grid { return {row.scale, row.span}; }

    auto place(const float2 share) const -> float2 {
        const float2 centered = 2.0F * share - 1.0F;
        return metal::copysign(scale * (metal::exp2(metal::abs(centered) * span) - 1.0F), centered);
    }

    auto share(const float2 place) const -> float2 { return 0.5F + 0.5F * metal::copysign(metal::log2(1.0F + metal::abs(place) / scale) / span, place); }

    auto pitch(const float2 place, const float cells) const -> float2 { return (2.0F * M_LN2_F * span / cells) * (scale + metal::abs(place)); }
};

struct Cloud_place {
    float coverage;
    float base;
    float depth;
    float water;
    float refinement;
    float share MEANING("What the group leaves of its clouds there");

    [[gnu::always_inline]] static auto of(const device Cloud_row& row, const float2 place) -> Cloud_place {
        constexpr float faintest = 0.05F;
        const float extent = row.deck.extent;
        const float held = extent > 0.0F ? metal::exp(-metal::length_squared((place - float2(row.deck.center)) / extent)) : 1.0F;
        const float share = held > faintest ? held : 0.0F;
        const metal_table_texture places = row.places;
        const auto stated = [&] { return Cloud_place{row.deck.coverage, row.deck.base_height, row.deck.depth, row.deck.matter.water, row.deck.edge.refinement, share}; };
        const auto followed = [&] {
            const float cells = float(places.get_height());
            const float2 at = metal::clamp(Cloud_grid::of(row).share(place + float2(row.carried) - float2(row.placed)) * cells, 0.5F, cells - 0.5F);
            const float4 answers = bilinear(places, at);
            return Cloud_place{answers.x, answers.y, answers.z, answers.w, bilinear(places, at + float2(cells, 0.0F)).x, share};
        };
        return metal::is_null_texture(places) ? stated() : followed();
    }

    auto fullness(const float chance) const -> float {
        constexpr float edge = 0.05F;
        return share * metal::saturate((coverage * (1.0F + edge) - chance) / edge);
    }
};

struct Cloud_age {
    float fullness;
    float ended;
    float elapsed MEANING("Share of its life behind it, below 0 for a cloud without one");
    uint cycle;

    static auto of(const device Cloud_row& row, const float draw) -> Cloud_age {
        constexpr float ripe = 0.6F;
        const effect_cloud_life life = row.deck.life;
        const bool renewed = life.renewed != 0U && life.lasting > 0.0F;
        const float since = row.time - life.begun - life.staggered * draw;
        const float cycle = renewed ? metal::floor(since / life.lasting) : 0.0F;
        const float age = since - cycle * life.lasting;
        const float risen = life.growing > 0.0F ? metal::saturate(age / life.growing) : 1.0F;
        const float passed = life.lasting > 0.0F ? age / life.lasting : life.growing > 0.0F ? age / (age + life.growing) : -1.0F;
        const float broken = life.lasting > 0.0F ? metal::smoothstep(ripe, 1.0F, passed) : 0.0F;
        const bool alive = (renewed || since >= 0.0F) && broken < 1.0F;
        return {alive ? risen * (2.0F - risen) : 0.0F, broken, passed, as_type<uint>(int(cycle))};
    }

    auto field(const uint seed) const -> uint { return cycle == 0U ? seed : branch(seed, cycle); }
};

struct Cloud_traits {
    float base;
    float top;
    float weakness MEANING("How readily dry air mixes in");
    float ragged MEANING("Unevenness of the base in meters");
    float water MEANING("Most the matter holds");
    float refinement;
    float billowing MEANING("Height of its billows over the stated one");
    float openness MEANING("Depth and share of the dry air over the stated ones");
    float3 at MEANING("Where its billows are read");

    auto smooth(const float softer, const float calmer) const -> Cloud_traits { return with<&Cloud_traits::weakness, &Cloud_traits::ragged, &Cloud_traits::billowing>(*this, softer, 0.0F, calmer); }

    friend auto operator*(const float share, const Cloud_traits held) -> Cloud_traits {
        return {
            share * held.base, share * held.top, share * held.weakness, share * held.ragged, share * held.water, share * held.refinement, share * held.billowing, share * held.openness, share * held.at
        };
    }

    friend auto operator+(const Cloud_traits a, const Cloud_traits b) -> Cloud_traits {
        return {
            a.base + b.base,
            a.top + b.top,
            a.weakness + b.weakness,
            a.ragged + b.ragged,
            a.water + b.water,
            a.refinement + b.refinement,
            a.billowing + b.billowing,
            a.openness + b.openness,
            a.at + b.at
        };
    }
};

struct Cloud_surface {
    float distance;
    float across MEANING("Width of the body there, infinite where it goes on");
    Cloud_traits traits;

    [[gnu::always_inline]] static auto of(const Shape_join<Cloud_traits> join) -> Cloud_surface {
        const Shape_contour contour = join.contour();
        return {contour.distance, contour.width, join.mixed()};
    }

    static auto none() -> Cloud_surface { return {INFINITY, 0.0F, Cloud_traits{}}; }
};

struct Cloud_form {
    Cloud_traits traits;
    float across;
    float distance MEANING("To the edge of the billows, below 0 inside");
    float layer MEANING("Depth over which water rises from there");
    float air MEANING("Depth of the dry air that has mixed in");
    float mixed;
    float risen MEANING("0 at the base, 1 at the top");

    auto clearance() const -> float { return distance - layer; }
};

struct Cloud_sample {
    float water MEANING("Over the part of the pixel the matter covers");
    float covered;
    float chord MEANING("Way through the matter there");
    float clearance MEANING("Distance to the nearest matter, below 0 inside");
    float risen;
    float dust MEANING("Share of its dust the matter holds there");
    float rain MEANING("Light lost to rain along a meter");

    auto mixed(const Cloud_sample next, const float share) const -> Cloud_sample {
        const float4 first = metal::mix(float4(water, covered, chord, clearance), float4(next.water, next.covered, next.chord, next.clearance), share);
        return {first.x, first.y, first.z, first.w, metal::mix(risen, next.risen, share), metal::mix(dust, next.dust, share), rain};
    }

    auto present() const -> bool { return water > 0.0F || dust > 0.0F; }

    auto seen(const shading::Medium<> medium) const -> shading::Medium<> {
        const auto shared = [&] {
            const float depth = shading::channel_mean(medium.extinction()) * chord;
            return medium * safe_div(-log1p(covered * expm1(-depth)), depth, covered);
        };
        return covered < 1.0F ? shared() : medium;
    }
};

struct Ink_ramp {
    const device effect_cloud_ink* inks;
    uint count;
    uint flatness MEANING("Texels of one color, 1 to run each into the next");

    auto get_width() const -> uint { return flatness * count; }

    auto read(const uint2 at) const -> float4 { return float4(float3(inks[at.x / flatness].color), 1.0F - inks[at.x / flatness].clearness); }
};

enum class Cloud_stream : uint { patches = 11U, moisture = 13U, billows = 20U, eddies = 41U, shreds = 50U, cells = 60U, pouches = 61U, crests = 62U, heads = 63U, births = 64U };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DRAWS]

static inline auto table_missing(const Ink_ramp ramp) -> bool { return ramp.count == 0U; }

template <typename Item>
static inline auto listed(const device Cloud_row& row, const uint offset) -> const device Item* {
    return reinterpret_cast<const device Item*>(reinterpret_cast<const device uchar*>(&row) + offset);
}

template <typename T>
static inline auto signed_draw(const T draw) -> T {
    return 2.0F * draw - 1.0F;
}

static inline auto stream_of(const device Cloud_row& row, const Cloud_stream stream) -> uint { return row.deck.seed + uint(stream); }

static inline auto cloud_site(const int2 cell, const float2 draw) -> float2 { return float2(cell) + 0.25F + 0.5F * draw; }

static inline auto cloud_age(const device Cloud_row& row, const int2 cell) -> Cloud_age {
    return Cloud_age::of(row, row.deck.life.staggered > 0.0F ? unit_draws(int3(cell, 0), stream_of(row, Cloud_stream::births)).x : 0.0F);
}

template <typename Point>
static inline auto cloud_wave(const device Cloud_row& row, const Point at, const Cloud_stream stream) -> float {
    return gradient_noise(at, branch(0U, stream_of(row, stream)));
}

struct Lobe {
    float height;
    float vigor;
};

static inline auto lobes(const float3 point, const uint field) -> Lobe {
    constexpr float narrowest = 0.45F;
    const Lattice<3> lattice = lattice_at(point);
    constexpr uint4 x(0U, 1U, 0U, 1U);
    constexpr uint4 y(0U, 0U, 1U, 1U);
    const uint3 cell = as_type<uint3>(lattice.cell);
    const uint4 columns = mixed_word(mixed_word(cell_root(field) + cell.x + x) + cell.y + y);
    const auto plane = [&](const uint z) {
        const uint4 words = mixed_word(columns + cell.z + z);
        const auto draw = [&](const int lane) { return unit_draws(cell_word(words, lane)); };
        const float4 radius = metal::mix(float4(narrowest), float4(cloud_lobe_widest), draw(3));
        const float4 up = draw(1);
        const auto squared = [&](const float4 offset, const float4 direction) {
            const float4 away = offset - (1.0F - radius) * signed_draw(direction);
            return away * away;
        };
        const float4 reach = squared(lattice.local.x - float4(x), draw(0)) + squared(lattice.local.y - float4(y), up) + squared(float4(lattice.local.z - float(z)), draw(2));
        const float4 height = radius * metal::saturate(1.0F - reach / (radius * radius));
        const float4 square = height * height;
        const float4 share = square * square * square;
        const float2 peaks = metal::max(height.xy, height.zw);
        return float3(metal::max(peaks.x, peaks.y), metal::dot(share, up), metal::dot(share, float4(1.0F)));
    };
    const float3 low = plane(0U);
    const float3 high = plane(1U);
    const float2 energy = low.yz + high.yz + float2(0.5F, 1.0F) * FLT_EPSILON;
    return {metal::max(low.x, high.x), energy.x / energy.y};
}

// --- [BODIES]

static inline auto uneven_base(const device Cloud_row& row, const float2 place, const float size) -> float {
    return row.deck.base_spread > 0.0F ? row.deck.base_spread * cloud_wave(row, place / size, Cloud_stream::moisture) : 0.0F;
}

[[gnu::always_inline]] static inline auto updrafts(const float3 point, const device Cloud_row& row) -> Cloud_surface {
    constexpr float joint = 0.3F;
    constexpr float smallest = 0.55F;
    constexpr float least = 0.0025F;
    constexpr float crown_share = 0.6F;
    constexpr float widest = 0.8F;

    struct Crowd {
        Shape_join<Cloud_traits> towers;
        float cap;
    };

    const effect_cloud_updrafts body = row.deck.updrafts;
    const float leeward = row.deck.edge.leeward;
    const bool lives = row.deck.life.lasting + row.deck.life.growing > 0.0F;
    const float2 slant(row.deck.lean);
    const float2 downwind = safe_normalize(slant);
    const float2 place = point.xz - slant * (point.y - row.deck.base_height);
    const int2 home = int2(metal::floor(place / body.spacing));
    const float gap = 0.4F * row.deck.edge.turbulence * row.deck.edge.protrusion + body.cap;
    const Crowd found = neighborhood<2>(Crowd{{joint * body.radius, {}}, INFINITY}, [&](const Crowd held, const int2 offset) {
        const int2 cell = home + offset;
        const Cloud_age age = cloud_age(row, cell);
        const uint field = age.field(row.deck.seed);
        const float4 draw = unit_draws(int3(cell, 0), field);
        const float2 site = cloud_site(cell, draw.xy) * body.spacing;
        const Cloud_place here = Cloud_place::of(row, site);
        const float stature = age.fullness * here.fullness(draw.z);
        const auto risen = [&] {
            const float4 rise = unit_draws(int3(cell, 1), field);
            const float top = here.depth * stature * (1.0F - body.depth_spread * rise.x);
            const float low = body.radius * metal::mix(smallest, 1.0F, draw.w) * metal::sqrt(stature) * (1.0F - 0.4F * age.ended);
            const float high = metal::min(crown_share * low + body.widening * top, widest * body.spacing);
            const float level = here.base + signed_draw(rise.w) * row.deck.base_spread + cloud_lifting * age.ended * top;
            const float up = point.y - level;
            const float3 turn = math_tau * (up / (body.succession * low) + float3(rise.yz, draw.w));
            const float2 phase = math_tau * rise.yz;
            const float2 bent = body.wander * signed_draw(rise.yz) * metal::max(up, 0.0F);
            const float2 sway = body.drift * low * float2(metal::sin(turn.x) - metal::sin(phase.x), metal::cos(turn.y) - metal::cos(phase.y));
            const float2 away = place - site - bent + sway;
            const float across = metal::length(away);
            const auto swelled = capsule(float2(0.0F), float2(0.0F, metal::max(top - high, 0.3F * low)), low, high)(across, up);
            const float side = metal::dot(away, downwind) / metal::max(across, low);
            const Cloud_traits tower{
                .base = level,
                .top = level + here.depth,
                .weakness = metal::mix(rise.x, 1.0F, age.ended),
                .ragged = row.deck.base_spread,
                .water = here.water * (1.0F - age.ended),
                .refinement = here.refinement,
                .billowing = 1.0F,
                .openness = 1.0F + leeward * ((lives ? age.elapsed : 1.0F - rise.x) * (1.0F + side) - 1.0F),
                .at = point
            };
            const auto shed = [&](const Shape_join<Cloud_traits> under) {
                constexpr float longer = 1.3F;
                const float reach = metal::min(body.anvil * low * metal::smoothstep(0.5F, 0.9F, top / here.depth), 0.75F * body.spacing);
                const float2 beside = away - (0.35F * reach) * downwind;
                const float out = metal::length(beside - (metal::dot(beside, downwind) * (1.0F - 1.0F / longer)) * downwind);
                const float half_depth = 0.5F * body.anvil_depth * metal::mix(1.0F, 0.35F, metal::saturate(out / metal::max(reach, FLT_MIN)));
                const auto fibered = [&] {
                    const float2 heading = safe_normalize(away - (0.35F * across * across / reach) * downwind);
                    const float2 axis = point.xz - away + low * heading;
                    return float3(axis.x, point.y + (across - low) / body.anvil_strand, axis.y);
                };
                const Cloud_traits spread = with<&Cloud_traits::at>(tower.smooth(0.6F, 0.3F), reach > low && body.anvil_strand > 1.0F ? fibered() : point);
                const float anvil = corner_distance(out - reach, metal::abs(up - top + body.overshoot + half_depth) - half_depth);
                return reach > low ? under.joined({anvil, float2(0.0F), 2.0F * reach}, spread) : under;
            };
            const auto veiled = [&] {
                const float sphere = body.cap_width * (high + gap);
                const float crown = up - top - gap + sphere;
                const float share = across / sphere;
                return metal::max(metal::abs(metal::length(float2(across, crown)) - sphere) - 0.5F * body.cap * (1.0F - 1.2F * share * share), -crown);
            };
            const auto grown = held.towers.joined({swelled.distance - body.pulse * low * metal::cos(turn.z), float2(0.0F), swelled.width}, tower);
            return Crowd{body.anvil > 0.0F ? shed(grown) : grown, body.cap > 0.0F ? metal::min(held.cap, veiled()) : held.cap};
        };
        return stature > least ? risen() : held;
    });
    const Cloud_surface towers = Cloud_surface::of(found.towers);
    const auto capped = [&] {
        constexpr float calm = 0.05F;
        const float own = metal::smoothstep(0.0F, gap, found.cap - towers.distance);
        const Cloud_traits under = with<&Cloud_traits::billowing>(towers.traits, towers.traits.billowing * metal::mix(calm, 1.0F, own));
        return found.cap < towers.distance ? Cloud_surface{found.cap, towers.across, towers.traits.smooth(0.0F, calm)} : Cloud_surface{towers.distance, towers.across, under};
    };
    return body.cap > 0.0F ? capped() : towers;
}

[[gnu::always_inline]] static inline auto sheet(const float3 point, const device Cloud_row& row) -> Cloud_surface {
    struct Cell {
        float2 offset;
        int2 index;
        float chance;
    };

    struct Layer {
        float side;
        float across;
        float swell;
        int2 cell;
    };

    const effect_cloud_sheet body = row.deck.sheet;
    const float2 place = point.xz - float2(row.deck.lean) * (point.y - row.deck.base_height);
    const Cloud_place here = Cloud_place::of(row, place);
    const bool walls = body.cells == effect_cloud_cells_open;
    const auto celled = [&] {
        const uint field = stream_of(row, Cloud_stream::cells);
        const metal::float2x2 frame = rotation(body.heading);
        const float2 size = body.cell * float2(body.roll, 1.0F);
        const float2 local = place * frame / size;
        const int2 home = int2(metal::floor(local));
        const auto cell_at = [&](const int2 offset) {
            const int2 cell = home + offset;
            const float4 draw = unit_draws(int3(cell, 0), field);
            return Cell{cloud_site(cell, draw.xy) - local, cell, draw.z};
        };
        const auto held_by = [&](const Cell cell) { return Cloud_place::of(row, frame * ((local + cell.offset) * size)).fullness(cell.chance); };
        const Cell nearest = neighborhood<2>(Cell{float2(FLT_MAX, 0.0F), home, 1.0F}, [&](const Cell held, const int2 offset) {
            const Cell next = cell_at(offset);
            return metal::length_squared(next.offset) < metal::length_squared(held.offset) ? next : held;
        });
        const float own = held_by(nearest);
        const float clear = 0.5F * metal::mix(1.0F, body.gap, own);
        const float2 edges = neighborhood<2>(float2(1.0F), [&](const float2 held, const int2 offset) {
            const Cell next = cell_at(offset);
            const auto measured = [&] {
                const float reach = 0.5F * metal::dot(nearest.offset + next.offset, metal::normalize(next.offset - nearest.offset));
                const bool bounding = own > 0.0F ? clear > 0.0F || held_by(next) <= 0.0F : held_by(next) > 0.0F;
                return float2(metal::min(held.x, reach), bounding ? metal::min(held.y, reach) : held.y);
            };
            return metal::any(next.index != nearest.index) ? measured() : held;
        });
        const float wall = (0.5F - 0.5F * body.gap) * own;
        const float inside = walls ? edges.x - wall : clear - edges.y;
        const float part = metal::saturate(walls ? 1.0F - safe_div(edges.x, wall, 1.0F) : safe_div(edges.x - clear, 0.5F - clear, 1.0F));
        return Layer{
            (own > 0.0F ? inside : edges.y + (walls ? 0.0F : 0.5F * body.gap)) * body.cell,
            edges.y < 1.0F ? (1.0F - body.gap) * body.cell : INFINITY,
            metal::mix(1.0F, metal::sqrt(part * (2.0F - part)), body.swelling),
            nearest.index
        };
    };
    const metal_table_texture places = row.places;
    const bool whole = !walls && body.gap <= 0.0F && body.swelling <= 0.0F && here.coverage >= 1.0F && here.share >= 1.0F && metal::is_null_texture(places);
    const Layer layer = whole ? Layer{-body.cell, INFINITY, 1.0F, int2(0)} : celled();
    const Cloud_age age = cloud_age(row, layer.cell);
    const auto crested = [&] {
        const float wander = 0.2F * cloud_wave(row, place / (4.0F * body.wavelength), Cloud_stream::crests);
        const float leant = body.breaking * (point.y - here.base) / here.depth;
        const float crest = 0.5F + 0.5F * metal::cospi(2.0F * (metal::dot(place, bearing(body.wave_heading)) / body.wavelength + wander - leant));
        return metal::mix(1.0F, metal::smoothstep(0.1F, 0.9F, crest), body.wave);
    };
    const float crest = body.wave > 0.0F ? crested() : 1.0F;
    const float side = body.wave > 0.0F ? metal::max(layer.side, M_1_PI_F * (0.5F - crest) * body.wavelength) : layer.side;
    const float pouched = body.hanging > 0.0F ? body.hanging * lobes(float3(place.x, 0.5F * body.pouch, place.y) / body.pouch, stream_of(row, Cloud_stream::pouches)).height : 0.0F;
    const float thickness = here.depth * age.fullness * layer.swell;
    const float low = here.base + uneven_base(row, place, 3.0F * body.cell) + body.underside * thickness * (1.0F - crest) - pouched;
    const float half_depth = 0.5F * thickness * crest;
    const Cloud_traits traits{
        .base = low - row.deck.base_spread,
        .top = low + here.depth,
        .weakness = age.ended,
        .ragged = row.deck.base_spread,
        .water = here.water * (1.0F - age.ended),
        .refinement = here.refinement,
        .billowing = 1.0F,
        .openness = 1.0F,
        .at = point
    };
    return half_depth > 0.0F ? Cloud_surface{corner_distance(side, metal::abs(point.y - low - half_depth) - half_depth), layer.across, traits} : Cloud_surface::none();
}

[[gnu::always_inline]] static inline auto streaks(const float3 point, const device Cloud_row& row) -> Cloud_surface {
    const effect_cloud_streaks body = row.deck.streaks;
    const float2 slant(body.slant);
    const float2 bend(body.bend);
    const auto trailed = [&](const float drop, const float fall) { return point.xz - drop * (slant + (0.5F * drop / fall) * bend); };
    const auto strand = [&](const float2 offset, const float level, const float radius, const Cloud_place here, const Cloud_age age) {
        const float drop = metal::max(level - point.y, 0.0F);
        const float fallen = metal::saturate(drop / here.depth);
        const float size = radius * metal::mix(1.0F, body.thinning, fallen);
        const float upright = metal::rsqrt(1.0F + metal::length_squared(slant + fallen * bend));
        const float round = metal::length(float2(metal::length(offset), metal::max(point.y - level, 0.0F))) - size;
        const float2 beside = trailed(drop, here.depth);
        const Cloud_traits traits{
            .base = level - here.depth,
            .top = level + radius,
            .weakness = metal::mix(0.3F, 1.0F, metal::max(fallen, age.ended)),
            .ragged = 0.0F,
            .water = here.water * (1.0F - body.fading * fallen) * (1.0F - age.ended),
            .refinement = here.refinement,
            .billowing = 1.0F - 0.7F * fallen,
            .openness = 1.0F,
            .at = float3(beside.x, point.y / body.strand, beside.y)
        };
        return Cloud_surface{metal::max(drop > 0.0F ? round * upright : round, drop - here.depth), 2.0F * size, traits};
    };
    const auto scattered = [&] {
        const uint stream = stream_of(row, Cloud_stream::heads);
        const metal::float2x2 frame = rotation(body.heading);
        const int2 home = int2(metal::floor(trailed(metal::max(row.deck.base_height + row.deck.depth - point.y, 0.0F), row.deck.depth) / body.spacing));
        return Cloud_surface::of(neighborhood<2>(Shape_join<Cloud_traits>{0.5F * body.radius, {}}, [&](const Shape_join<Cloud_traits> held, const int2 offset) {
            const int2 cell = home + offset;
            const Cloud_age age = cloud_age(row, cell);
            const float4 draw = unit_draws(int3(cell, 0), age.field(stream));
            const float2 site = cloud_site(cell, draw.xy) * body.spacing;
            const Cloud_place here = Cloud_place::of(row, site);
            const float stature = age.fullness * here.fullness(draw.z);
            const auto headed = [&] {
                const float level = here.base + here.depth + signed_draw(unit_draws(int3(cell, 1), age.field(stream)).x) * row.deck.base_spread;
                const float radius = body.radius * metal::mix(0.55F, 1.0F, draw.w) * metal::sqrt(stature);
                const float2 local = (trailed(metal::max(level - point.y, 0.0F), here.depth) - site) * frame / float2(body.roll, 1.0F);
                const Cloud_surface next = strand(local, level, radius, here, age);
                return held.joined({next.distance, float2(0.0F), next.across}, next.traits);
            };
            return stature > 0.0F ? headed() : held;
        }));
    };
    const auto drawn = [&] {
        struct Nearest {
            float away;
            float3 place;
            float radius;
            float along;
        };

        const device effect_cloud_station* const stations = listed<effect_cloud_station>(row, body.path.offset);
        const float fall = row.deck.depth;
        const Nearest met = fold(Steps<effect_cloud_most_stations>(metal::subsat(body.path.count, 1U)), Nearest{INFINITY, float3(0.0F), 0.0F, 0.0F}, [&](const uint index, const Nearest held) {
            const float3 from(stations[index].place);
            const float3 to(stations[index + 1U].place);
            const float2 run = to.xz - from.xz;
            const float share = metal::saturate(safe_div(metal::dot(trailed(metal::max(from.y - point.y, 0.0F), fall) - from.xz, run), metal::length_squared(run)));
            const float3 place = metal::mix(from, to, share);
            const float radius = metal::mix(stations[index].radius, metal::abs(stations[index + 1U].radius), share);
            const float away = metal::length(float2(metal::distance(trailed(metal::max(place.y - point.y, 0.0F), fall), place.xz), metal::max(point.y - place.y, 0.0F))) - radius;
            return stations[index].radius > 0.0F && away < held.away ? Nearest{away, place, radius, float(index) + share} : held;
        });
        const Cloud_place here = with<&Cloud_place::depth>(Cloud_place::of(row, met.place.xz), fall);
        const Cloud_age age = Cloud_age::of(row, met.along / float(body.path.count));
        const float stature = age.fullness * here.fullness(0.0F);
        const float2 offset = trailed(metal::max(met.place.y - point.y, 0.0F), fall) - met.place.xz;
        return met.away < INFINITY && stature > 0.0F ? strand(offset, met.place.y, met.radius * metal::sqrt(stature), here, age) : Cloud_surface::none();
    };
    return body.path.count > 1U ? drawn() : scattered();
}

[[gnu::always_inline]] static inline auto gridded(const float3 point, const device Cloud_row& row) -> Cloud_surface {
    constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const effect_cloud_volume body = row.deck.volume;
    const Cloud_place here = Cloud_place::of(row, point.xz);
    const Cloud_age age = Cloud_age::of(row, 0.0F);
    const float2 across = (point.xz - float2(row.deck.center)) * rotation(body.turn);
    const float3 size(body.size[0], here.depth, body.size[1]);
    const float3 local(across.x, point.y - here.base - 0.5F * here.depth, across.y);
    const metal_table_texture_3d grid = row.grid;
    const float held = grid.sample(bounded, local / size + 0.5F, metal::level(0.0F)).r;
    const float inside = body.kind == effect_cloud_grid_distance ? held : body.softness * (1.0F - held / body.threshold);
    const float outside = metal::length(metal::max(metal::abs(local) - 0.5F * size, 0.0F));
    const float water = here.coverage * here.share * here.water * (1.0F - age.ended);
    const Cloud_traits traits{
        .base = here.base, .top = here.base + here.depth, .weakness = age.ended, .ragged = 0.0F, .water = water, .refinement = here.refinement, .billowing = 1.0F, .openness = 1.0F, .at = point
    };
    return age.fullness > 0.0F && water > 0.0F ? Cloud_surface{outside > 0.0F ? outside + metal::max(inside, 0.0F) : inside, INFINITY, traits} : Cloud_surface::none();
}

[[gnu::always_inline]] static inline auto drifting(const float3 point, const float width, const device Cloud_row& row) -> Cloud_surface {
    const effect_cloud_noise body = row.deck.noise;
    const Cloud_place here = Cloud_place::of(row, point.xz);
    const Cloud_age age = Cloud_age::of(row, 0.0F);
    const float low = here.base + uneven_base(row, point.xz, body.scale);
    const float half_depth = 0.5F * here.depth * age.fullness;
    const float2 carried = float2(row.deck.lean) * (point.y - low) + float2(row.deck.center);
    const float3 place = (point - float3(carried.x, low, carried.y)) / body.scale;
    const Density_sample found = body.density(body.upright != 0U ? place : place.xzy, metal::float2x2(width / body.scale));
    const float level = found.density * found.kept * metal::saturate(here.coverage * here.share);
    const Cloud_traits traits{
        .base = low - row.deck.base_spread,
        .top = low + here.depth,
        .weakness = age.ended,
        .ragged = row.deck.base_spread,
        .water = metal::saturate(2.0F * level) * here.water * (1.0F - age.ended),
        .refinement = here.refinement,
        .billowing = 1.0F,
        .openness = 1.0F,
        .at = point
    };
    const float distance = metal::max(body.softness * (1.0F - 2.0F * level), metal::abs(point.y - low - half_depth) - half_depth);
    return level > 0.0F && half_depth > 0.0F ? Cloud_surface{distance, INFINITY, traits} : Cloud_surface::none();
}

[[gnu::always_inline]] static inline auto cloud_surface(const float3 point, const float width, const device Cloud_row& row) -> Cloud_surface {
    switch (row.deck.body) {
    case effect_cloud_body_updrafts:
        return updrafts(point, row);
    case effect_cloud_body_sheet:
        return sheet(point, row);
    case effect_cloud_body_streaks:
        return streaks(point, row);
    case effect_cloud_body_volume:
        return gridded(point, row);
    case effect_cloud_body_noise:
        return drifting(point, width, row);
    }
}

// --- [BILLOWS]

template <uint Octaves>
[[gnu::always_inline]] static inline auto billowed(
    const float3 point, const float distance, const float finest, const thread effect_cloud_edge& edge, const uint seed, const float height, const float refined, const float layer) -> float {
    constexpr metal::float3x3 turn(float3(0.80F, 0.36F, -0.48F), float3(0.0F, 0.80F, 0.60F), float3(0.60F, -0.48F, 0.64F));
    constexpr float buried = 3.0F;
    const float gain = metal::exp2(-edge.roughness) * (1.0F + 0.4F * refined);

    struct Octave {
        float3 at;
        float size;
        float height;
        float distance;
    };

    const auto risen = [&](const uint index, const Octave held) {
        const float3 at = turn * held.at;
        const Lobe lobe = lobes(at / held.size, seed + index);
        const float rise = frequency_clamp(finest / held.size) * held.height * (lobe.height - cloud_lobe_datum);
        return Octave{at, 0.5F * held.size, held.height * gain * (1.0F + edge.intermittency * signed_draw(lobe.vigor)), held.distance - rise};
    };
    const auto open = [&](const Octave held) {
        return held.size > finest && held.distance < held.height + 2.0F * layer && held.distance > -held.height * cloud_lobe_datum / (1.0F - gain) - buried * layer;
    };
    return fold(Steps<Octaves>(), Octave{point, edge.turbulence, height, distance}, risen, open).distance;
}

template <uint Octaves>
[[gnu::always_inline]] static inline auto shredded(const float3 point, const float finest, const thread effect_cloud_edge& edge, const uint seed) -> float {
    const float size = 0.45F * edge.turbulence;
    const float3 at = point / (size * float3(edge.stretch, 1.0F, edge.stretch));
    const float kept = edge.curl * frequency_clamp(finest / size);
    const auto eddy = [&](const uint index) { return perlin_noise<float4>(at, branch(0U, seed + uint(Cloud_stream::eddies) + index)).xyz; };
    const auto carried = [&] { return at + kept * metal::cross(eddy(0U), eddy(1U)); };
    const float3 place = kept > 0.0F ? carried() : at;

    struct Octave {
        float frequency;
        float height;
        float level;
    };

    const auto stirred = [&](const uint index, const Octave held) {
        const float air = lobes(place * held.frequency, seed + uint(Cloud_stream::shreds) + index).height - cloud_lobe_datum;
        return Octave{2.0F * held.frequency, 0.62F * held.height, held.level + frequency_clamp(finest * held.frequency / size) * held.height * air};
    };
    return fold(Steps<Octaves - 1U>(), Octave{1.0F, 1.24F, 0.0F}, stirred, [&](const Octave held) { return finest * held.frequency < size; }).level;
}

template <uint Octaves = 8U>
[[gnu::always_inline]] static inline auto cloud_form(const float3 point, const float width, const device Cloud_row& row) -> Cloud_form {
    const effect_cloud_edge edge = row.deck.edge;
    const float finest = metal::max(2.0F * width, 0.5F * edge.finest);
    const Cloud_surface body = cloud_surface(point, width, row);
    const Cloud_traits traits = with<&Cloud_traits::at>(body.traits, body.traits.at - float3(0.0F, row.boiled, 0.0F));
    const float risen = metal::saturate(safe_div(point.y - traits.base, traits.top - traits.base));
    const auto formed = [&] {
        const float billow = edge.turbulence * edge.protrusion * traits.billowing;
        const float exposed = metal::saturate(edge.mixing * traits.openness);
        const auto patch = [&] {
            const float level = cloud_wave(row, point / (1.7F * edge.turbulence), Cloud_stream::patches);
            return metal::smoothstep(-1.0F, 1.0F, level + 3.0F * signed_draw(exposed) + traits.weakness - 0.5F);
        };
        const float detached = billow > 0.0F ? metal::smoothstep(0.30F, 0.55F, body.distance / billow) : 0.0F;
        const float mixed = metal::max(exposed > 0.0F ? patch() : 0.0F, detached);
        const float refined = traits.refinement * risen;
        const float air = mixed * edge.mixing_depth * traits.openness;
        const float layer = edge.interface * (1.0F - 0.5F * refined) + air;
        const float height = billow * metal::mix(1.0F, 0.5F, mixed) * (1.0F - 0.5F * refined);
        const float distance = height > 0.0F ? billowed<Octaves>(traits.at, body.distance, finest, edge, stream_of(row, Cloud_stream::billows), height, refined, layer) : body.distance;
        return Cloud_form{traits, body.across, distance, layer, air, mixed, risen};
    };
    const float outside = body.distance - row.reach;
    return outside < 0.5F * width ? formed() : Cloud_form{traits, body.across, metal::min(outside, 0.25F * row.spacing), 0.0F, 0.0F, 0.0F, risen};
}

// --- [WATER]

static inline auto disc_share(const float widths) -> float {
    return widths < 1.0F ? 6.0F * widths * widths / ((1.0F + widths) * (1.0F + widths) * (1.0F + widths)) : 1.0F / (1.0F + 1.0F / (3.0F * widths * widths));
}

[[gnu::always_inline]] static inline auto resolved_cloud(const float3 point, const float width, const device Cloud_row& row) -> Cloud_sample {
    const effect_cloud_edge edge = row.deck.edge;
    const effect_cloud_matter matter = row.deck.matter;
    const Cloud_form form = cloud_form(point, width, row);
    const float pixel = row.deck.body == effect_cloud_body_noise ? 0.0F : metal::min(width, form.traits.top - form.traits.base);
    const auto condensed = [&] {
        constexpr float torn = 2.5F;
        const float finest = metal::max(2.0F * width, 0.5F * edge.finest);
        const auto shred = [&] { return form.air * shredded<8U>(form.traits.at, finest, edge, row.deck.seed); };
        const float surface = form.distance + (form.air > 0.0F && form.distance > -torn * form.layer ? shred() : 0.0F);
        const float inside = form.layer - surface;
        const float covered = pixel > 0.0F ? metal::saturate(inside / pixel + 0.5F) * disc_share(form.across / pixel) : float(inside > 0.0F);
        const float buried = metal::max(2.0F * inside >= pixel ? inside : 0.5F * (inside + 0.5F * pixel), 0.0F);
        const float dry = 0.72F * form.mixed * metal::smoothstep(-torn * form.layer, 0.0F, surface);
        const float height = point.y - form.traits.base;
        const float ragged = height < 3.0F * form.traits.ragged ? 0.6F * form.traits.ragged * cloud_wave(row, point / (0.25F * row.spacing), Cloud_stream::moisture) : 0.0F;
        const float held = metal::clamp(matter.condensate * (height + ragged), 0.0F, form.traits.water);
        const float share = -expm1(-buried / form.layer) * (1.0F - dry);
        const float water = metal::max(metal::mix(-matter.deficit, held, share), 0.0F);
        const float chord = metal::min(form.traits.top - form.traits.base, 2.0F * metal::sqrt(edge.turbulence * pixel));
        return Cloud_sample{water, covered, chord, -inside - 0.5F * pixel, form.risen, height + ragged > 0.0F ? share : 0.0F, 0.0F};
    };
    return form.layer > 0.0F && form.clearance() < 0.6F * form.layer + 0.5F * pixel ? condensed()
                                                                                    : Cloud_sample{0.0F, 0.0F, 0.0F, metal::max(form.clearance() - 0.5F * pixel, 0.0F), form.risen, 0.0F, 0.0F};
}

[[gnu::always_inline]] static inline auto crowded_cloud(const float3 point, const float width, const device Cloud_row& row) -> Cloud_sample {
    const Cloud_place here = Cloud_place::of(row, point.xz - float2(row.deck.lean) * (point.y - row.deck.base_height));
    const float depth = here.depth * row.standing;
    const float height = point.y - here.base;
    const float inside = metal::min(height, depth - height);
    const float water = metal::clamp(row.deck.matter.condensate * height, 0.0F, here.water);
    const float covered = inside > 0.0F ? metal::saturate(here.coverage * here.share * row.filled) : 0.0F;
    return {water, covered, depth, -inside, metal::saturate(height / here.depth), height > 0.0F ? 1.0F : 0.0F, 0.0F};
}

[[gnu::always_inline]] static inline auto cloud_sample(const float3 point, const float width, const device Cloud_row& row) -> Cloud_sample {
    const float crowded = row.filled > 0.0F ? metal::smoothstep(0.5F, 1.5F, width / row.spacing) : 0.0F;
    const auto whole = [&] { return crowded_cloud(point, width, row); };
    const auto apart = [&] {
        const Cloud_sample resolved = resolved_cloud(point, width, row);
        return crowded > 0.0F ? resolved.mixed(whole(), crowded) : resolved;
    };
    return crowded < 1.0F ? apart() : whole();
}

static inline auto cloud_rain(const float3 point, const device Cloud_row& row) -> float {
    const effect_cloud_matter matter = row.deck.matter;
    const float drop = row.deck.base_height - point.y;
    const float fallen = drop / matter.rain_reach;
    const auto falling = [&] {
        const float above = drop + 0.25F * row.deck.edge.turbulence;
        const float2 across = above * float2(matter.rain_slant);
        const float inside = metal::saturate(-2.0F * cloud_surface(point + float3(-across.x, above, -across.y), 0.0F, row).distance / row.deck.edge.turbulence);
        return inside > 0.0F ? shading_weather_extinction({.rate = matter.rain * inside * (1.0F - fallen) * (1.0F - fallen)}) : 0.0F;
    };
    return drop > 0.0F && fallen < 1.0F ? falling() : 0.0F;
}

// --- [MATTER]

[[gnu::always_inline]] static inline auto cloud_ice(const effect_cloud_matter matter, const float height) -> float {
    return smootherstep(matter.freezing, matter.freezing + matter.glaciation, height);
}

[[gnu::always_inline]] static inline auto cloud_medium(const effect_cloud_matter matter, const float ice) -> shading::Medium<> {
    constexpr float undiffracted = 0.5F;
    const shading::Medium<> drops = shading::medium_of(
        {.code = metal_medium_code_droplets,
            .droplets = {.diameter = matter.diameter, .content = 1.0F, .liquid_density = 1000.0F, .liquid_ior = 1.333F, .liquid_absorption = {0.264F, 0.0565F, 0.0101F}}});
    const shading::Medium<> crystals = shading::medium_of(
        {.code = metal_medium_code_droplets, .droplets = {.diameter = matter.crystal, .content = 1.0F, .liquid_density = 917.0F, .liquid_ior = 1.31F, .liquid_absorption = {0.2F, 0.06F, 0.015F}}});
    return {metal::mix(drops.absorption, crystals.absorption, ice), metal::mix(drops.scattering, undiffracted * crystals.scattering, ice), float3(0.0F)};
}

struct Cloud_phase {
    float3 toward;
    float3 lean;

    auto operator()(const float) const -> float3 { return toward; }

    auto asymmetry() const -> float3 { return lean; }

    auto mixed(const Cloud_phase next, const float share) const -> Cloud_phase { return {metal::mix(toward, next.toward, share), metal::mix(lean, next.lean, share)}; }

    static auto of(const metal_phase_parameters lobes, const float cosine) -> Cloud_phase { return {float3(lobes(cosine)), float3(lobes.asymmetry())}; }

    static auto of(const metal_table_texture table, const float diameter, const float cosine) -> Cloud_phase {
        const shading::Tabulated_phase drops{table};
        return metal::is_null_texture(table) ? of(shading::droplet_phase(diameter), cosine) : Cloud_phase{drops(cosine), drops.asymmetry()};
    }

    static auto dust(const float cosine) -> Cloud_phase {
        return of(metal_phase_parameters{.first = {.asymmetry = 0.7F, .alpha = 0.0F}, .second = {.asymmetry = 0.0F, .alpha = 0.0F}, .share = 0.0F}, cosine);
    }

    static auto crystals(const float cosine) -> Cloud_phase {
        return of(metal_phase_parameters{.first = {.asymmetry = 0.88F, .alpha = 0.0F}, .second = {.asymmetry = 0.0F, .alpha = 0.0F}, .share = 0.13F}, cosine);
    }
};

template <typename Turned>
struct Turned_phase {
    Turned turned;
    float3 lean;

    auto operator()(const float cosine) const -> float3 { return turned(cosine); }

    auto asymmetry() const -> float3 { return lean; }
};

template <typename Turned>
Turned_phase(Turned, float3) -> Turned_phase<Turned>;

// --- [SHELL]

static inline auto cloud_level(const float3 point, const float ground) -> float3 {
    const float2 across = safe_normalize(point.xz) * (ground * metal::precise::atan2(metal::length(point.xz), ground + point.y));
    return float3(across.x, Air_level::of(point, float3(0.0F), ground).altitude, across.y);
}

static inline auto cloud_point(const float3 level, const float ground) -> float3 {
    const float arc = metal::length(level.xz);
    const float2 turn = bearing(arc / ground);
    const float half_turn = metal::sin(0.5F * arc / ground);
    const float2 across = safe_normalize(level.xz) * ((ground + level.y) * turn.y);
    return float3(across.x, level.y * turn.x - 2.0F * ground * half_turn * half_turn, across.y);
}

static inline auto cloud_path(const float2 shell, const float ground, const float3 point, const float3 toward, const float farthest) -> shading::Ray_path {
    const Air_level level = Air_level::of(point, toward, ground);
    const auto crossing = [&](const float height) { return level.crossing(height * metal::fma(2.0F, ground, height)); };
    const shading::Ray_interval outer = crossing(shell.y);
    const shading::Ray_interval inner = crossing(shell.x);
    const float first = metal::max(0.0F, outer.first);
    const float last = metal::min3(outer.last, farthest, level.landing());
    return inner.first <= inner.last ? shading::Ray_path{{first, metal::min(last, inner.first)}, {metal::max(first, inner.last), last}} : shading::Ray_path{{first, last}};
}

struct Cloud_decks {
    const device Cloud_row* rows;
    uint count;
    float ground;
    float farthest;
    float3 sun;
    float3 sight;
    float2 pixel;
    float2 heights;

    struct Strode {
        shading::Medium<> medium;
        float stride;
        float extinction;
        float ice;
        float2 beside MEANING("Parts of the scattering that rain and dust give");
        uint deck;
    };

    [[gnu::always_inline]] static auto around(
        const device Cloud_row* const rows, const uint count, const float ground, const float farthest, const float3 sun, const float3 sight = float3(0.0F), const float2 pixel = float2(0.0F))
        -> Cloud_decks {
        const float2 heights = fold(Steps<effect_cloud_most_decks>(count), float2(FLT_MAX, -FLT_MAX), [&](const uint index, const float2 held) {
            const float2 next(rows[index].heights);
            return float2(metal::min(held.x, next.x), metal::max(held.y, next.y));
        });
        return {rows, count, ground, farthest, sun, sight, pixel, heights};
    }

    auto path(const float3 point, const float3 toward, const float most) const -> shading::Ray_path { return cloud_path(heights, ground, point, toward, metal::min(most, farthest)); }

    auto placed(const uint index, const float3 level) const -> float3 { return level - float3(rows[index].travel[0], 0.0F, rows[index].travel[1]); }

    auto footprint(const float place) const -> float { return metal::fma(place, pixel.y, pixel.x); }

    auto apart(const uint index, const float height) const -> float {
        const float2 interval(rows[index].heights);
        return metal::max(interval.x - height, height - interval.y);
    }

    [[gnu::always_inline]] auto sampled(const uint index, const float3 level, const float width) const -> Cloud_sample {
        const device Cloud_row& row = rows[index];
        const float3 point = placed(index, level);
        const Cloud_sample here = cloud_sample(point, width, row);
        const bool dry = row.deck.matter.rain <= 0.0F || row.deck.matter.rain_reach <= 0.0F || here.present();
        return dry ? here : with<&Cloud_sample::rain>(here, cloud_rain(point, row));
    }

    auto dusty(const uint index, const Cloud_sample here) const -> shading::Medium<> {
        const effect_cloud_matter held = rows[index].deck.matter;
        return here.seen(shading::extinguishing(float3(held.dust * held.dust_extinction * here.dust), float3(held.dust_color)));
    }

    auto matter(const uint index, const Cloud_sample here, const float height) const -> shading::Medium<> {
        const effect_cloud_matter held = rows[index].deck.matter;
        const shading::Medium<> none{float3(0.0F), float3(0.0F), float3(0.0F)};
        const shading::Medium<> wet = here.water > 0.0F ? here.seen(cloud_medium(held, cloud_ice(held, height)) * here.water) : none;
        const shading::Medium<> dust = held.dust > 0.0F && here.dust > 0.0F ? dusty(index, here) : none;
        return {wet.absorption + dust.absorption, wet.scattering + dust.scattering + here.rain, wet.emission};
    }

    auto operator()(const float3 point, const float width) const -> shading::Medium<> {
        const float3 level = cloud_level(point, ground);
        return fold(Steps<effect_cloud_most_decks>(count), shading::Medium<>{float3(0.0F), float3(0.0F), float3(0.0F)}, [&](const uint index, const shading::Medium<> held) {
            const auto added = [&] {
                const shading::Medium<> next = matter(index, sampled(index, level, width), level.y);
                return shading::Medium<>{held.absorption + next.absorption, held.scattering + next.scattering, float3(0.0F)};
            };
            return apart(index, level.y) < 0.0F ? added() : held;
        });
    }

    auto facing(const uint index, const float3 level, const float3 toward, const float reach) const -> float {
        constexpr uint octaves = 5U;
        const auto clearance = [&](const float3 at) { return cloud_form<octaves>(placed(index, at), reach, rows[index]).clearance(); };
        return metal::clamp((clearance(level + reach * toward) - clearance(level)) / reach, -1.0F, 1.0F);
    }

    // --- [PAINT]

    auto painted(const uint index, const float3 level, const Cloud_sample here) const -> shading::Medium<> {
        constexpr uint flat = 64U;
        const effect_cloud_paint paint = rows[index].deck.paint;
        const float3 stated(paint.look.toward);
        const float3 toward = metal::any(stated != 0.0F) ? stated : sun * rows[index].deck.edge.turbulence;
        const float reach = metal::length(toward);
        const float share = metal::saturate(metal::max(here.water / metal::max(rows[index].deck.matter.water, FLT_MIN), rows[index].deck.matter.dust > 0.0F ? here.dust : 0.0F));
        const float shaded = reach > 0.0F && (paint.look.lit > 0.0F || paint.look.shadow != 0.0F) ? -facing(index, level, toward / reach, reach) : 0.0F;
        const auto ramp = [&](const effect_cloud_ink_rows inks, const uint flatness) { return Ink_ramp{listed<effect_cloud_ink>(rows[index], inks.offset), inks.count, flatness}; };
        const Density_tone tone{.density = share, .shaded = shaded, .height = here.risen, .cosine = metal::dot(sight, sun)};
        const Density_light found = paint.look(tone, ramp(paint.inks, paint.blended != 0U ? 1U : flat), ramp(paint.glow, 1U), paint.blended != 0U ? share : 1.0F);
        return here.seen(found.medium(rows[index].deck.edge.interface, paint.look.absorbed));
    }

    auto shows(const uint index, const float place) const -> bool {
        const float cutoff = rows[index].deck.paint.cutoff;
        return place >= rows[index].deck.paint.start && (cutoff <= 0.0F || place <= cutoff);
    }

    // --- [MARCH]

    auto strode(const float3 point, const float place, const float depth) const -> Strode {
        const float width = footprint(place);
        const float3 level = cloud_level(point, ground);
        const Air_level along = Air_level::of(point, sight, ground);
        const float climb = metal::max(metal::abs(along.projection) / (ground + level.y), 1.0e-3F);
        const auto coarsest = [&](const uint index) { return metal::min(0.5F * width, 0.25F * rows[index].deck.depth / climb); };
        const auto crossing = [&](const uint index) {
            const float2 interval(rows[index].heights);
            const auto met = [&](const float height) { return along.crossing(height * metal::fma(2.0F, ground, height)); };
            const float entry = level.y < interval.x ? met(interval.x).last : met(interval.y).first;
            return entry > 0.0F ? metal::min(entry, farthest) : farthest;
        };
        const Strode clear{{float3(0.0F), float3(0.0F), float3(0.0F)}, farthest, 0.0F, 0.0F, float2(0.0F), 0U};
        return fold(Steps<effect_cloud_most_decks>(count), clear, [&](const uint index, const Strode held) {
            const float gap = apart(index, level.y);
            const auto entered = [&] {
                const device Cloud_row& row = rows[index];
                const float edge = 0.3F * row.deck.edge.interface;
                const Cloud_sample here = sampled(index, level, width);
                const bool inked = row.deck.paint.inks.count > 0U;
                const shading::Medium<> medium = inked && here.present() ? painted(index, level, here) : matter(index, here, level.y);
                const float dust = !inked && row.deck.matter.dust > 0.0F ? shading::channel_mean(dusty(index, here).scattering) : 0.0F;
                const float extinction = metal::max(shading::channel_mean(medium.extinction()), shading::channel_mean(medium.emission) > 0.0F ? FLT_MIN : 0.0F);
                const float outside = metal::min(metal::max(0.28F * here.clearance, edge), here.rain > 0.0F ? 0.1F * row.deck.matter.rain_reach : INFINITY);
                const float inside = metal::min(metal::fma(0.35F, metal::max(-here.clearance, 0.0F), edge), safe_div(metal::fma(0.25F, depth, 0.8F), extinction, INFINITY));
                const bool denser = extinction > held.extinction;
                return Strode{
                    {held.medium.absorption + medium.absorption, held.medium.scattering + medium.scattering, held.medium.emission + medium.emission},
                    metal::min(held.stride, metal::max(extinction > 0.0F && here.clearance < 0.0F ? inside : outside, coarsest(index))),
                    denser ? extinction : held.extinction,
                    denser ? cloud_ice(row.deck.matter, level.y) : held.ice,
                    held.beside + float2(here.rain, dust),
                    denser ? index : held.deck
                };
            };
            const float beyond = gap < 0.0F ? farthest : metal::max(crossing(index), coarsest(index));
            return gap < 0.0F && shows(index, place) ? entered() : with<&Strode::stride>(held, metal::min(held.stride, beyond));
        });
    }

    auto foremost(const float3 point, const float width) const -> uint {
        struct Nearest {
            float clearance;
            uint deck;
        };

        const float3 level = cloud_level(point, ground);
        return fold(Steps<effect_cloud_most_decks>(count), Nearest{INFINITY, 0U}, [&](const uint index, const Nearest held) {
            const float gap = apart(index, level.y);
            const float clearance = count == 1U || gap >= 0.0F ? gap : cloud_form<5U>(placed(index, level), width, rows[index]).clearance();
            return clearance < held.clearance ? Nearest{clearance, index} : held;
        }).deck;
    }
};

// --- [SHADE]

template <typename Volumes>
struct Cloud_shades {
    const device Cloud_row* rows;
    uint count;
    uint bodies;
    float ground;
    float farthest;
    Volumes volumes;

    auto stored(const uint deck, const uint body, const float3 level) const -> float4 {
        constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const device Cloud_row& row = rows[deck];
        const auto volume = volumes(deck);
        const float2 heights(row.heights);
        const float slices = float(volume.get_height() / bodies);
        const float2 across = Cloud_grid::of(row).share(level.xz - float2(row.travel) - float2(row.shaded));
        const float rise = metal::clamp(slices * (level.y - heights.x) / (heights.y - heights.x), 0.5F, slices - 0.5F);
        return volume.sample(bounded, float3(across.x, (slices * float(body) + rise) / float(volume.get_height()), across.y), metal::level(0.0F));
    }

    auto pitch(const uint deck, const float3 level) const -> float {
        const device Cloud_row& row = rows[deck];
        const auto volume = volumes(deck);
        const float2 across = Cloud_grid::of(row).pitch(level.xz - float2(row.travel) - float2(row.shaded), float(volume.get_width()));
        return metal::max3(across.x, across.y, (row.heights[1] - row.heights[0]) * float(bodies) / float(volume.get_height()));
    }

    auto entered(const uint deck, const uint body, const float3 point, const float3 toward) const -> float {
        const shading::Ray_path path = cloud_path(float2(rows[deck].heights), ground, point, toward, farthest);
        return path.length() > 0.0F ? stored(deck, body, cloud_level(point + toward * path.at(0.0F), ground)).x : 0.0F;
    }

    auto before(const uint home, const uint body, const float3 point, const float3 toward) const -> float {
        return fold(Steps<effect_cloud_most_decks>(count), stored(home, body, cloud_level(point, ground)).x, [&](const uint index, const float held) {
            return index == home ? held : held + entered(index, body, point, toward);
        });
    }

    auto upright(const uint home, const float3 level) const -> float2 {
        return fold(Steps<effect_cloud_most_decks>(count), stored(home, 0U, level).zw, [&](const uint index, const float2 held) {
            const float2 heights(rows[index].heights);
            const auto beside = [&] {
                return stored(index, 0U, float3(level.x, metal::clamp(level.y, heights.x, heights.y), level.z)).zw * float2(level.y < heights.y ? 1.0F : 0.0F, level.y > heights.x ? 1.0F : 0.0F);
            };
            return index == home ? held : held + beside();
        });
    }

    auto passed(const float3 point, const float3 toward, const uint body) const -> float {
        return metal::exp(-fold(Steps<effect_cloud_most_decks>(count), 0.0F, [&](const uint index, const float held) {
            return metal::is_null_texture(volumes(index)) ? held : held + rows[index].transport * entered(index, body, point, toward);
        }));
    }
};

template <typename Volumes>
Cloud_shades(const device Cloud_row*, uint, uint, float, float, Volumes) -> Cloud_shades<Volumes>;

// --- [PICTURE]

template <typename Depth>
[[gnu::always_inline]] static inline auto clouds_before(const metal::texture2d<float> clouds, const uint2 position, const uint2 size, const uint2 bounds, const Depth depth) -> float4 {
    constexpr float same = 0.1F;

    struct Laid {
        float4 sum;
        float weight;
        float4 thinnest;
    };

    const uint2 extent = texture_extent(clouds);
    const auto behind = [&](const uint2 texel, const uint2 within) { return depth(metal::min(uint2(shading::sample_position(texel) * float2(bounds) / float2(within)), bounds - 1U)); };
    const float own = behind(position, size);
    const auto laid = [&] {
        const float2 at = shading::sample_position(position) * float2(extent) / float2(size) - 0.5F;
        const float2 first = metal::floor(at);
        const Laid found = fold(Steps<4U>(), Laid{float4(0.0F), 0.0F, float4(INFINITY)}, [&](const uint index, const Laid held) {
            const float2 corner(float(index & 1U), float(index >> 1U));
            const uint2 texel = uint2(metal::clamp(first + corner, float2(0.0F), float2(extent) - 1.0F));
            const float beside = behind(texel, extent);
            const float2 near = 1.0F - metal::abs(at - first - corner);
            const float weight = near.x * near.y * (own == beside ? 1.0F : 1.0F - metal::smoothstep(0.5F * same, same, metal::abs(own - beside) / metal::min(own, beside)));
            const float4 color = clouds.read(texel);
            return Laid{weight > 0.0F ? held.sum + weight * color : held.sum, held.weight + metal::max(weight, 0.0F), color.a < held.thinnest.a ? color : held.thinnest};
        });
        return found.weight > 0.01F ? found.sum / found.weight : metal::isfinite(own) ? found.thinnest : clouds.read(metal::min(uint2(at + 0.5F), extent - 1U));
    };
    return metal::all(extent == size) ? clouds.read(position) : laid();
}

#else

namespace graphics::effects {

// --- [TYPES] ---------------------------------------------------------------------------

struct Cloud_roles {
    std::uint32_t picture;
    std::uint32_t textures;
    std::uint32_t moments;
    std::uint32_t shades;
    std::uint32_t droplets;
    std::uint32_t crystals;
    std::uint32_t places;
    std::uint32_t rainbow;

    static constexpr auto from(std::uint32_t first) -> Cloud_roles {
        constexpr std::uint32_t decks{effect_cloud_most_decks};
        constexpr std::uint32_t own{effect_cloud_most_textures + 2U};
        return {
            .picture = first,
            .textures = first + 1U,
            .moments = first + own - 1U,
            .shades = first + own,
            .droplets = first + own + decks,
            .crystals = first + own + (2U * decks),
            .places = first + own + (3U * decks),
            .rainbow = first + own + (4U * decks)
        };
    }
};

struct Cloud_sky {
    effect_cloud_drawing clouds;
    effect_sky_lens lens;
    packed_float2 eye;
    float time;
    effect_sky_medium medium;
    effect_sky_sight sight;

    auto spacing() const -> std::uint16_t { return clouds.share > 0.0F ? static_cast<std::uint16_t>(std::ceil(1.0F / clouds.share)) : std::uint16_t{1}; }

    auto decks() const -> std::span<const effect_cloud_deck> { return data::outcomes::borrowed(clouds.decks, clouds.count); }
};

struct Cloud_air {
    scheduling::Resource depths;
    scheduling::Resource scattering;
    scheduling::Resource surfaces;
};

struct Cloud_shadows {
    std::vector<scheduling::Resource> volumes;
    std::vector<scheduling::Record> records;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drawable(const Cloud_sky& sky, const Cloud_roles& roles, const scheduling_request& request) -> std::expected<void, scheduling_refusal>;

auto shaded(scheduling::Plan& plan, const Cloud_sky& sky, const Cloud_roles& roles) -> Cloud_shadows;

auto drawn(scheduling::Plan& plan, const Cloud_sky& sky, const Cloud_roles& roles, const Cloud_shadows& shadows, std::uint32_t pair, const Cloud_air& air, const scheduling_request& request)
    -> scheduling::Resource;

}

#endif
