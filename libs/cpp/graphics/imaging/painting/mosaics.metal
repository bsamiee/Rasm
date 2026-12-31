#include <metal_stdlib>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hxx"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/print/sheet_light.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

#include "mosaics.h"
#include "sites.hxx"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Cut {
    float distance;
    float2 slope;

    static auto within(const float2 local, const float2 half_extent) -> Cut {
        const float2 left = half_extent - metal::abs(local);
        return left.x < left.y ? Cut{left.x, float2(-metal::copysign(1.0F, local.x), 0.0F)} : Cut{left.y, float2(0.0F, -metal::copysign(1.0F, local.y))};
    }

    auto nearer(const Cut other) const -> Cut { return other.distance < distance ? other : *this; }
};

struct Edge_bound {
    int2 ends MEANING("Steps of the run whose texels hold the line at that slope, in their order") = 0;
    int2 slope MEANING("Rise and run of the line, the rise counted downward for the steepest one. No run where nothing holds it") = int2(-1, 0);

    static auto steeper(const int2 first, const int2 second) -> int { return first.x * second.y - second.x * first.y; }

    auto rate() const -> float { return float(slope.x) / float(slope.y); }
};

struct Edge_run {
    static constexpr constant int longest = 64;
    static constexpr constant uint most = 2U * uint(longest) + 1U;
    static constexpr constant int absent = INT_MIN;

    int first;
    int last;
    Edge_bound flattest;
    Edge_bound steepest;
    bool2 open;

    auto count() const -> uint { return uint(last - first + 1); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Inside>
[[gnu::always_inline]] inline auto edge_beside(const float2 toward, const Cut rough, const Inside inside) -> Cut {
    const int2 along = metal::abs(toward.x) > metal::abs(toward.y) ? int2(0, 1) : int2(1, 0);
    const int2 out = int2(metal::sign(toward)) * (1 - along);
    const auto held_at = [&](const int step, const int height) { return inside(step * along + height * out); };
    const auto last_height = [&](const int step, const int beside) {
        return held_at(step, beside) ? (held_at(step, beside + 1) ? (!held_at(step, beside + 2) ? beside + 1 : Edge_run::absent) : beside)
                                     : (held_at(step, beside - 1) ? beside - 1 : Edge_run::absent);
    };
    metal::array<int, Edge_run::most> heights{};
    heights[Edge_run::longest] = last_height(0, 0);
    const auto extended = [&](const uint index, const Edge_run held) {
        const bool ahead = (index & 1U) != 0U;
        const int way = ahead ? 1 : -1;
        const int tip = ahead ? held.last : held.first;
        const int step = tip + way;
        const int height = (ahead ? held.open.y : held.open.x) ? last_height(step, heights[uint(Edge_run::longest + tip)]) : Edge_run::absent;
        const bool traced = height != Edge_run::absent;
        const auto bounded = [&](const Edge_bound own, const Edge_bound other, const int sense) {
            const auto against = [&](const int beside) { return int2(sense * way * (height - heights[uint(Edge_run::longest + beside)]) - 1, way * (step - beside)); };
            const int2 ends = ahead ? int2(own.ends.x, other.ends.y) : int2(own.ends.y, other.ends.x);
            const int2 one = against(ends.x);
            const int2 two = against(ends.y);
            const int lead = Edge_bound::steeper(one, two);
            const bool leads = lead > 0 || (lead == 0 && one.y < two.y);
            const int end = leads ? ends.x : ends.y;
            const int2 slope = leads ? one : two;
            return Edge_bound::steeper(slope, own.slope) > 0 ? Edge_bound{ahead ? int2(end, step) : int2(step, end), slope} : own;
        };
        const Edge_bound flattest = traced ? bounded(held.flattest, held.steepest, 1) : held.flattest;
        const Edge_bound steepest = traced ? bounded(held.steepest, held.flattest, -1) : held.steepest;
        heights[uint(Edge_run::longest + step)] = height;
        return traced && flattest.slope.x * steepest.slope.y + steepest.slope.x * flattest.slope.y <= 0 ? Edge_run{ahead ? held.first : step, ahead ? step : held.last, flattest, steepest, held.open}
                                                                                                        : with<&Edge_run::open>(held, held.open && bool2(ahead, !ahead));
    };
    const Edge_run run =
        fold(Steps<Edge_run::most - 1U>(heights[Edge_run::longest] == Edge_run::absent ? 0U : Edge_run::most - 1U), Edge_run{0, 0, {}, {}, bool2(true)}, extended, [](const Edge_run held) {
            return metal::any(held.open);
        });
    const auto lined = [&] {
        struct Fit {
            float2 band;
            float3 moments;
        };

        constexpr float straight = 0.3F;
        constexpr float curved = 0.6F;
        const float count = float(run.count());
        const float middle = 0.5F * float(run.first + run.last);
        const float slope = 0.5F * (run.flattest.rate() - run.steepest.rate());
        const Fit fit = fold(Steps<Edge_run::most>(run.count()), Fit{float2(-INFINITY, INFINITY), float3(0.0F)}, [&](const uint place, const Fit kept) {
            const int index = run.first + int(place);
            const float at = float(index);
            const float height = float(heights[uint(Edge_run::longest + index)]) + 0.5F;
            const float level = height - slope * at;
            const float centered = at - middle;
            return Fit{float2(metal::max(kept.band.x, level), metal::min(kept.band.y, level)), kept.moments + height * float3(1.0F, centered, centered * centered)};
        });
        const float squares = count * count;
        const float spread = count * (squares - 1.0F) / 12.0F;
        const float bend = safe_div(180.0F * (count * fit.moments.z - spread * fit.moments.x), squares * (squares - 1.0F) * (squares - 4.0F));
        const float rise = fit.moments.y / spread;
        const float2 bow((fit.moments.x - bend * spread) / count - middle * (rise - bend * middle), rise - 2.0F * bend * middle);
        const float sagitta = metal::abs(bend) * 0.25F * (count - 1.0F) * (count - 1.0F);
        const float2 line = metal::mix(float2(0.5F * (fit.band.x + fit.band.y), slope), bow, linearstep(straight, curved, sagitta));
        const float scale = metal::rsqrt(1.0F + line.y * line.y);
        return Cut{scale * line.x, scale * (float2(out) - line.y * float2(along))};
    };
    return run.first < run.last ? lined() : rough;
}

inline auto whole_extent(constant imaging_mosaic& mosaic) -> float2 { return float2(uint2(mosaic.whole.x, mosaic.whole.y)); }

inline auto whole_side(constant imaging_mosaic& mosaic) -> float { return float(metal::min(mosaic.whole.x, mosaic.whole.y)); }

inline auto whole_point(constant imaging_mosaic& mosaic, const uint2 position) -> float2 { return graphics::shading::sample_position(position + uint2(mosaic.origin.x, mosaic.origin.y)); }

inline auto contour_cut(const Contours contours, const Contours::Line line) -> Cut { return {line.distance() * contours.scale.x, metal::copysign(1.0F, line.way.x) * line.across}; }

inline auto region_at(constant imaging_mosaic& mosaic, const metal::texture2d<uint, metal::access::read> numbers, const int2 at) -> uint {
    const auto along = [](const uint repeats, const int index, const uint extent) {
        return uint(wrapped_index(repeats != 0U ? shading_texture_wrap_periodic : shading_texture_wrap_clamp, index, int(extent)));
    };
    const uint number = mosaic.leading.across == 0U && mosaic.leading.down == 0U
                            ? clamped(numbers, at).x
                            : numbers.read(uint2(along(mosaic.leading.across, at.x, numbers.get_width()), along(mosaic.leading.down, at.y, numbers.get_height()))).x;
    return number <= mosaic.numbers ? number : 0U;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [ARRANGEMENTS]

[[kernel]] void imaging_mosaic_lattice(
    metal::texture2d<uint, metal::access::write> pieces [[texture(0)]], metal::texture2d<float, metal::access::write> edges [[texture(1)]], constant imaging_mosaic& mosaic [[buffer(0)]]) {
    struct Cell {
        int2 at;
        Cut cut;
    };

    const uint2 position = grid_position();
    const uint2 count(mosaic.texels.x, mosaic.texels.y);
    const float2 rate = float2(count) / whole_extent(mosaic);
    const float2 point = whole_point(mosaic, position) * rate;
    const imaging_mosaic_cuts cuts = mosaic.cuts;
    const auto regular = [&] { return Cell{int2(metal::floor(point)), Cut::within((metal::fract(point) - 0.5F) / rate, 0.5F / rate)}; };
    const auto scattered = [&] {
        const uint field = seeded(cuts.seed);
        const auto place = placed(point, metal::float2x2(float2(rate.x, 0.0F), float2(0.0F, rate.y)));
        const auto stray = perlin_noise(branch(field, 0U)).vector(cuts.wander);
        const auto at = (cuts.wander > 0.0F ? place.moved(place.at + stray(place)) : place).branched(field);
        const auto found = Cells<Minkowski_norm>{{cuts.exponent}, cuts.scatter, 0.0F}(at);
        const auto wall = found.lifted(found.nearest_wall().gap);
        const float2 climb = wall.slope * rate;
        const float steepness = metal::length(climb);
        return Cell{found.first.cell, steepness > 0.0F ? Cut{wall.value / steepness, climb / steepness} : Cut{0.0F, float2(0.0F)}};
    };
    const Cell cell = cuts.scatter > 0.0F || cuts.wander > 0.0F ? scattered() : regular();
    const uint2 table = count + 2U * uint(imaging_mosaic_margin);
    const uint2 slot = uint2(cell.at + int(imaging_mosaic_margin));
    const float2 side = 1.0F / rate;
    const uint number = metal::all(slot < table) ? 1U + slot.y * table.x + slot.x : 0U;
    Mosaic_piece{number, cell.cut.distance, Mosaic_piece::visibility(metal::min(side.x, side.y)) * cell.cut.slope, 0.0F}.write(pieces, edges, position);
}

[[kernel]] void imaging_mosaic_settled(metal::texture2d<uint, metal::access::write> settled [[texture(0)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(1)]],
    metal::texture2d<float, metal::access::read> points [[texture(2)]],
    metal::texture2d<float> form [[texture(3)]],
    const device Numbered_sum* sums [[buffer(0)]],
    constant imaging_mosaic& mosaic [[buffer(1)]],
    constant Rectilinear_axes& ground [[buffer(2)]]) {
    constexpr float trusted = 0.05F;
    const uint2 position = grid_position();
    const Site_table table{texture_extent(settled), whole_extent(mosaic)};
    const auto inside = [&](const float2 point) { return present(point) && metal::all(point >= 0.0F && point <= table.whole); };
    const auto pointed = [&] {
        const float2 point = points.read(position).xy;
        const float2 half_extent = float(inside(point)) * 0.5F * table.side() * mosaic.size * float2(mosaic.proportion, 1.0F);
        return Laid_site{point, half_extent, bearing(mosaic.course.hand), pcg(uint3(position, 1U)).x >> 16U};
    };
    const auto moved = [&] {
        const Laid_site own = table.read(sites, position);
        const auto fitted = [&] {
            const float4 room = sums[table.index(position)].total();
            const float growth = metal::sqrt(room.w * ground.coarse.x * ground.coarse.y / (4.0F * own.half_extent.x * own.half_extent.y));
            return room.z > 0.0F ? Laid_site{metal::mix(own.middle, room.xy / room.z, mosaic.fitting.settled), metal::mix(1.0F, growth, mosaic.fitting.fitted) * own.half_extent, own.along, own.key}
                                 : own;
        };
        return own.laid() && inside(own.middle) ? fitted() : own;
    };
    const Laid_site stood = metal::is_null_texture(sites) ? pointed() : moved();
    const Orientation course =
        metal::is_null_texture(form) || !stood.laid() || !inside(stood.middle) ? Orientation{stood.along, 0.0F} : Orientation::of(form.sample(unit_linear, stood.middle / table.whole).xyz);
    settled.write(stood.laid() ? table.stored(with<&Laid_site::along>(stood, course.coherence > trusted ? course.along : stood.along)) : uint4(0U), position);
}

[[kernel]] void imaging_mosaic_tesserae(metal::texture2d<uint, metal::access::write> pieces [[texture(0)]],
    metal::texture2d<float, metal::access::write> edges [[texture(1)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(2)]],
    metal::texture2d<uint, metal::access::read> owners [[texture(3)]],
    metal::texture2d<float, metal::access::read> lines [[texture(4)]],
    constant imaging_mosaic& mosaic [[buffer(0)]],
    constant Site_ground& stated [[buffer(1)]]) {
    const uint2 position = grid_position();
    const Site_ground ground = stated;
    const Site_table table{texture_extent(sites), whole_extent(mosaic)};
    const Contours contours = Contours::over(lines, table.whole);
    const float2 point = whole_point(mosaic, position);
    const uint nearest = table.nearest(sites, contours, ground, point, [&](const uint2 at) { return owners.read(at).x; });
    const auto cut = [&] {
        constexpr uint sides = 4U;
        constexpr uint taps = 4U;
        constexpr float beyond = 1.4F;
        const Laid_site own = table.read(sites, nearest);
        const float2 from = point - own.middle;
        const Cut outline = contours.bound() ? contour_cut(contours, contours.nearest(point / contours.scale)) : Cut{INFINITY, float2(0.0F)};
        const Cut walls = fold(Steps<sides * taps>(), outline, [&](const uint index, const Cut held) {
            const uint side = index / taps;
            const float place = 0.8F * float(index % taps) - 1.2F;
            const float out = (side & 1U) != 0U ? beyond : -beyond;
            const float2 tap = own.middle + own.turned((side < 2U ? float2(out, place) : float2(place, out)) * own.half_extent);
            const uint number = clamped(owners, ground.cell(tap)).x;
            const auto met = [&] {
                const Laid_site other = table.read(sites, number);
                const float2 toward = other.middle - own.middle;
                const float ahead = own.apart(toward);
                const float behind = other.apart(toward);
                const float2 normal = safe_normalize(own.side_facing(toward) - other.side_facing(-toward));
                const Cut wall{metal::max(metal::dot(normal, behind / (ahead + behind) * toward - from), 0.0F), -normal};
                return wall.distance < held.distance && !contours.part(own.middle, other.middle) ? wall : held;
            };
            return number != 0U && number != nearest ? met() : held;
        });
        const Cut size = Cut::within(own.framed(from), (1.0F + mosaic.fitting.slack) * own.half_extent);
        const Cut kept = walls.nearer({size.distance, own.turned(size.slope)});
        const float seen = Mosaic_piece::visibility(2.0F * metal::min(own.half_extent.x, own.half_extent.y));
        const float mortar = metal::dot(metal::abs(own.framed(kept.slope)), float2(mosaic.fitting.parting) * own.half_extent);
        const float open = mortar + metal::clamp(walls.distance - size.distance, 0.0F, metal::max(own.half_extent.x, own.half_extent.y));
        return Mosaic_piece{nearest, kept.distance - mortar, seen * kept.slope, 2.0F * open};
    };
    (nearest != 0U ? cut() : Mosaic_piece{}).write(pieces, edges, position);
}

// --- [DRAWINGS]

[[kernel]] void imaging_mosaic_outlines(metal::texture2d<float, metal::access::write> outlines [[texture(0)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(1)]],
    metal::texture2d<float, metal::access::read> distances [[texture(2)]],
    constant imaging_mosaic& mosaic [[buffer(0)]]) {
    constexpr float reach = 0.75F;
    const uint2 position = grid_position();
    const auto lined = [&](const float ahead, const float2 across) { return metal::any(across != 0.0F) ? float4(1.0F, 1.0F, (2.0F + metal::clamp(ahead, -reach, reach)) * across) : float4(0.0F); };
    const bool stated = !metal::is_null_texture(distances);
    const float3 nearest = stated ? distances.read(position).xyz : float3(INFINITY, 0.0F, 0.0F);
    const auto traced = [&] {
        const auto beside = [&](const int2 step) { return region_at(mosaic, numbers, int2(position) + step); };
        const uint own = beside(int2(0));
        const auto meets = [&](const int2 step) {
            const uint other = beside(step);
            return other != own && (other != 0U || !stated);
        };
        const auto fitted = [&] {
            constexpr int around = 5;
            constexpr uint side = 2U * uint(around) + 1U;
            constexpr float deviation = 2.0F;
            const float4 sum = fold(Steps<side * side>(), float4(0.0F), [&](const uint index, const float4 held) {
                const int2 step = int2(uint2(index % side, index / side)) - around;
                const float weight = gaussian_weight(metal::length_squared(float2(step)), deviation);
                return held + weight * float4((beside(step) != own ? 1.0F : -1.0F) * float3(float2(step), 1.0F), 1.0F);
            });
            const Cut rough{-deviation * metal::sqrt(M_PI_2_F) * sum.z / sum.w, safe_normalize(sum.xy)};
            const Cut edge = metal::any(rough.slope != 0.0F) ? edge_beside(rough.slope, rough, [&](const int2 step) { return beside(step) == own; }) : rough;
            return lined(edge.distance, edge.slope);
        };
        return own != 0U && (meets(int2(1, 0)) || meets(int2(-1, 0)) || meets(int2(0, 1)) || meets(int2(0, -1))) ? fitted() : float4(0.0F);
    };
    outlines.write(metal::abs(nearest.x) <= reach ? lined(-nearest.x, safe_normalize(nearest.yz)) : traced(), position);
}

[[kernel]] void imaging_mosaic_drawing(metal::texture2d<uint, metal::access::write> pieces [[texture(0)]],
    metal::texture2d<float, metal::access::write> edges [[texture(1)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(2)]],
    metal::texture2d<float, metal::access::read> lines [[texture(3)]],
    constant imaging_mosaic& mosaic [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Contours contours = Contours::over(lines, whole_extent(mosaic));
    const float2 place = whole_point(mosaic, position) / contours.scale;
    const Contours::Line line = contours.nearest(place);
    const Cut edge = contour_cut(contours, line);
    const auto numbered = [&](const float2 at) { return region_at(mosaic, numbers, int2(metal::floor(at))); };
    const float2 texel = metal::floor(place) + 0.5F;
    const bool lined = metal::any(line.across != 0.0F);
    const bool across = lined && metal::dot(texel - place, edge.slope) < -metal::abs(line.way.x);
    const uint own = numbered(across ? texel + edge.slope : texel);
    const auto beyond = [&](const float texels) { return numbered(place - (metal::abs(line.way.x) + texels) * edge.slope); };
    const uint opposite = lined ? beyond(1.0F) : own;
    const float lead = mosaic.leading.line * whole_side(mosaic);
    const float away = metal::min(edge.distance, float(HALF_MAX));
    const auto leaded = [&] { return Mosaic_piece{away <= lead + 1.0F ? (opposite != 0U ? opposite : beyond(2.0F)) : 0U, -away, -edge.slope, lead}; };
    (own != 0U ? Mosaic_piece{own, away, edge.slope, opposite != 0U ? 0.0F : lead} : leaded()).write(pieces, edges, position);
}

// --- [COLORS]

[[kernel]] void imaging_mosaic_colors(metal::texture2d<float, metal::access::write> colors [[texture(0)]],
    metal::texture2d<float, metal::access::read> glasses [[texture(1)]],
    metal::texture2d<float, metal::access::read> borders [[texture(2)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(3)]],
    metal::texture2d<float, metal::access::read> lines [[texture(4)]],
    const device Numbered_sum* sums [[buffer(0)]],
    constant imaging_mosaic& mosaic [[buffer(1)]]) {
    struct Match {
        float missed;
        float share;
        uint glass;
    };

    const uint2 position = grid_position();
    const uint piece = position.y * colors.get_width() + position.x;
    const float4 light = piece < mosaic.numbers ? sums[piece].total() : float4(0.0F);
    const auto chosen = [&] {
        const float3 mean = safe_div(float3(light.rgb), float3(light.a));
        const Laid_site site = metal::is_null_texture(sites) ? with<&Laid_site::key>(Laid_site{}, piece) : Site_table{texture_extent(sites), whole_extent(mosaic)}.read(sites, position);
        const auto on_hand = [&] {
            const Steps<shading_grid_longest_side> hand(table_size(glasses));
            const float3 seen = rgb_to_oklab(mean);
            const auto matched = [&](const bool pair, const float3 held) {
                return fold(hand, Match{INFINITY, 0.0F, 0U}, [&](const uint index, const Match best) {
                    const float3 glass = table_entry(glasses, index).rgb;
                    const float3 way = glass - held;
                    const float share = pair ? metal::saturate(safe_div(metal::dot(mean - held, way), metal::dot(way, way))) : 0.0F;
                    const float missed = metal::distance_squared(seen, rgb_to_oklab(pair ? held + share * way : glass));
                    return missed < best.missed ? Match{missed, share, index} : best;
                });
            };
            const float4 nearest = table_entry(glasses, matched(false, float3(0.0F)).glass);
            const Match beside = mosaic.setting.mingling > 0.0F ? matched(true, nearest.rgb) : Match{INFINITY, 0.0F, 0U};
            return mosaic.setting.mingling > 0.0F && unit_draws(site.key, seeded(mosaic.setting.seed)).x < mosaic.setting.mingling * beside.share ? table_entry(glasses, beside.glass) : nearest;
        };
        const auto beside = [&] {
            const Contours contours = Contours::over(lines, whole_extent(mosaic));
            const Contours::Line line = contours.nearest(site.middle / contours.scale);
            const float row = site.laid() ? line.distance() * contours.scale.x / (2.0F * site.half_extent.y) : INFINITY;
            return uint2(uint(metal::min(row, float(shading_grid_longest_side))), metal::min(uint(line.way.x < 0.0F), borders.get_height() - 1U));
        };
        const bool bordered = !metal::is_null_texture(borders) && !metal::is_null_texture(sites) && !metal::is_null_texture(lines);
        const uint2 row = bordered ? beside() : uint2(0U);
        return bordered && row.x < borders.get_width() ? borders.read(row) : metal::is_null_texture(glasses) ? float4(mean, mosaic.setting.metal) : on_hand();
    };
    colors.write(light.a > 0.0F ? chosen() : float4(0.0F), position);
}

// --- [SETTING]

[[host_name("imaging_mosaic")]] [[kernel]] void mosaic_shown(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> surface [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    metal::texture2d<uint, metal::access::read> pieces [[texture(3)]],
    metal::texture2d<float, metal::access::read> edges [[texture(4)]],
    metal::texture2d<float, metal::access::read> colors [[texture(5)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(6)]],
    constant imaging_mosaic& mosaic [[buffer(0)]]) {
    struct Shown {
        float4 color;
        float4 surface;
    };

    const uint2 position = grid_position();
    const float4 source = picture.read(position);
    const Mosaic_piece piece = Mosaic_piece::read(pieces, edges, position);
    const auto set = [&] {
        const float2 extent = whole_extent(mosaic);
        const float side = whole_side(mosaic);
        const uint key = metal::is_null_texture(sites) ? piece.number : sites.read(Site_table{texture_extent(sites), extent}.texel(piece.number)).w >> 16U;
        const Set_piece held =
            Set_piece::of(with<&Mosaic_piece::number>(piece, key), mosaic.setting, table_entry(colors, piece.number - 1U), side, (whole_point(mosaic, position) - 0.5F * extent) / side);
        return Shown{!metal::is_null_texture(output) && source.a > 0.0F ? associated(float4(held.light(), source.a)) : source, held.surface()};
    };
    const Shown shown = piece.number - 1U < mosaic.numbers ? set() : Shown{source, float4(0.0F)};
    write_bound(output, shown.color, position);
    write_bound(surface, shown.surface, position);
}
