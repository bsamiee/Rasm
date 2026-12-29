#include <metal_stdlib>

#include "domain.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "padding.h"
#include "regions.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float normal_steps = 1024.0F;
constexpr constant uint region_numbered = 1U << 30U;
constexpr constant uint region_linked = 1U << 31U;
constexpr constant uint region_continued = region_linked | region_numbered;
constexpr constant uint region_empty MEANING("A continuation from the bottom right texel cannot occur") = ~0U;
constexpr constant uint region_side = uint(imaging_relief_side);

static_assert(region_side * region_side == region_numbered);

// --- [RESOURCES]

constant bool meshed_stated [[function_constant(imaging_region_constant_meshed)]];
constant bool repeats_stated [[function_constant(imaging_region_constant_repeats)]];
constant bool searched_stated [[function_constant(imaging_region_constant_searched)]];
constant bool sites_stated [[function_constant(imaging_region_constant_sites)]];

constant imaging_relief_domain* constant domain [[buffer(1)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Member {
    float value;
    uint element;
    uint chart;
};

struct Region_textures {
    metal::texture2d<float, metal::access::read> values [[texture(0)]];
    metal::texture2d<uint, metal::access::read> elements [[texture(1)]];
    metal::texture2d<float, metal::access::read> coverage [[texture(3)]];
    metal::texture2d<uint, metal::access::read> charts [[texture(4)]];

    static auto of(const float value, const float4 share, const uint4 element, const uint4 chart) -> Member { return {share.a > 0.0F ? value : NAN, element.x, chart.x}; }

    auto member(const uint2 at, const uint channel) const -> Member {
        return of(values.read(at)[channel], read_or(coverage, at, float4(1.0F)), read_or(elements, at, uint4(0U)), read_or(charts, at, uint4(0U)));
    }

    auto members(const uint2 at, const int2 offset, const uint channel) const -> metal::array<Member, 2> {
        const auto pair = [&]<typename Texture, typename Pixel>(const Texture image, const Pixel absent) {
            const auto read = [&] {
                const auto [left, right] = clamped_pair<2, 1>(image, int2(at), offset);
                return metal::array<Pixel, 2>{{left, right}};
            };
            return metal::is_null_texture(image) ? metal::array<Pixel, 2>{{absent, absent}} : read();
        };
        const auto value = pair(values, float4(0.0F));
        const auto share = pair(coverage, float4(1.0F));
        const auto element = pair(elements, uint4(0U));
        const auto chart = pair(charts, uint4(0U));
        return collected<2>([&](const uint side) { return of(value[side][channel], share[side], element[side], chart[side]); });
    }
};

struct Region_link {
    uint piece MEANING("Piece the link leads to");
    packed_int2 turn MEANING("Tile turns that move this piece beside the other");
};

struct Region_piece {
    Region_link region MEANING("Piece that stands for the whole region");
    uint seam MEANING("Number of the link to another piece over a seam, 0 for none");
    uint endless MEANING("Axes along which the piece was found to meet itself");
    uint key MEANING("First texel of the piece, column in the low 16 bits and row above them");
};

static_assert(sizeof(Region_link) == sizeof(uint) * imaging_region_link_words && sizeof(Region_piece) == sizeof(uint) * imaging_region_piece_words);

template <uint Count>
struct Moments {
    uint sums[Count][2];
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LABELS]

inline auto inside(const imaging_region_rule rule, const Member at) -> bool { return at.value >= rule.low && at.value <= rule.high; }

inline auto goes_on(const imaging_region_rule rule, const Member a, const Member b) -> bool {
    return inside(rule, a) && inside(rule, b) && metal::abs(a.value - b.value) <= rule.step && a.element == b.element;
}

inline auto joined(const imaging_region_rule rule, const Member a, const Member b) -> bool { return goes_on(rule, a, b) && a.chart == b.chart; }

inline auto reading_order(const uint2 at) -> uint { return at.y * region_side + at.x; }

inline auto link_to(const uint2 at) -> uint { return region_linked | (metal::reverse_bits(reading_order(at.yx)) >> 2U); }

inline auto linked_texel(const uint label) -> uint2 {
    const uint order = metal::reverse_bits(label << 2U);
    return uint2(order / region_side, order % region_side);
}

inline auto piece_number(const metal::texture2d<uint, metal::access::read> labels, const uint label) -> uint {
    const auto followed = [&](const uint held) { return held >= region_linked && held != region_empty ? labels.read(linked_texel(held)).x : held; };
    const uint root = followed(followed(label));
    return root == region_empty ? 0U : root - region_numbered + 1U;
}

inline auto join(const metal::texture2d<uint, metal::access::read_write> labels, const uint2 from, const uint2 to) -> void {
    const auto start = [&](const uint2 at) { return labels.atomic_load(at).x & ~region_numbered; };
    const auto ordered = [](const uint a, const uint b) { return uint2(metal::max(a, b), metal::min(a, b)); };
    fold(
        Steps<region_numbered>(),
        ordered(start(from), start(to)),
        [&](const uint, const uint2 ends) {
            const uint prior = labels.atomic_fetch_min(linked_texel(ends.x), uint4(ends.y)).x;
            return prior == ends.x ? ends.yy : ordered(prior, ends.y);
        },
        [](const uint2 ends) { return ends.x != ends.y; });
}

template <typename Visit>
inline auto each_piece(const metal::texture2d<uint, metal::access::read> labels, const uint row, const Visit visit) -> void {
    const auto label = [&](const uint column, const uint before) {
        const uint held = labels.read(uint2(column, row)).x;
        return held >= region_continued && held != region_empty ? before : held;
    };
    each_run(labels.get_width(), label, [&](const uint held, const uint start, const uint length) {
        const uint number = piece_number(labels, held);
        number != 0U ? visit(number, uint2(start, row), length) : void();
    });
}

// --- [PIECES]

template <typename Links>
inline auto crossed(const Links links, const uint seam, const Region_link held) -> Region_link {
    return seam == 0U ? held : Region_link{links[seam - 1U].piece, packed_int2(int2(held.turn) + int2(links[seam - 1U].turn))};
}

inline auto region_place(const device Region_piece* const pieces, const uint number) -> Region_link {
    const Region_link region = pieces[number].region;
    const int2 open = ~(int2(int(pieces[region.piece].endless)) >> int2(0, 1)) & 1;
    return {region.piece, packed_int2(open * int2(region.turn))};
}

// --- [MOMENTS]

MEANING("Square meters one unit of weight stands for") inline auto region_cell() -> float { return domain->texel_size.x * domain->texel_size.y / (meshed_stated ? 256.0F : 1.0F); }

MEANING("Meters from one whole number of a mesh place to the next") inline auto mesh_pitch(const uint2 extent) -> float {
    constexpr float finest = 6.0F;
    constexpr float free_bits = 27.0F;
    const float halvings = metal::min(finest, free_bits - 2.0F * metal::ceil(metal::log2(float(metal::max(extent.x, extent.y)))));
    return metal::sqrt(domain->texel_size.x * domain->texel_size.y) * metal::exp2(-halvings);
}

template <size_t Count>
inline auto add_moments(device uint (&words)[Count][2], const metal::array<long, Count> sums) -> void {
    each(Steps<uint(Count)>(), [&](const uint index) { return add_wide(words[index], sums[index]); });
}

template <uint Count, typename Term>
inline auto add_surface_moments(device uint (&words)[Count][2],
    const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<uint, metal::access::read> charts,
    const uint2 first,
    const uint length,
    const Term term) -> void {
    const float unit = region_cell();
    add_moments(words, fold(Steps<imaging_relief_side>(length), metal::array<long, Count>{}, [&](const uint step, const metal::array<long, Count> held) {
        const Surface_location own = surface_steps(positions, charts, uint2(first.x + step, first.y));
        const metal::array<long, Count> part = term(own, long(metal::clamp(metal::rint(metal::length(metal::cross(own.dx, own.dy)) / unit), 1.0F, 0x1p20F)));
        return collected<Count>([&](const uint index) { return held[index] + part[index]; });
    }));
}

MEANING("The mean place and the mean normal of a region, set on the surface where that normal meets it, with axes any chart gives alike") inline auto rolled_about(
    const device Moments<imaging_region_middle_sums>& middle, const float pitch) -> imaging_region {
    const auto sum = [&](const uint index) { return wide_sum(middle.sums[index]); };
    const long weight = sum(0U);
    const long3 places(sum(1U), sum(2U), sum(3U));
    const long3 normals(sum(4U), sum(5U), sum(6U));
    const long3 whole = places / weight;
    const float3 share = float3(places - whole * weight) / float(weight);
    const long3 leaning = whole * normals;
    const float steps = float(weight) * normal_steps;
    const float rise = (float(sum(7U) - leaning.x - leaning.y - leaning.z) - metal::dot(share, float3(normals))) / (steps + metal::length(float3(normals)));
    const metal::float3x3 frame = graphics::shading::basis(float3(normals), float3(1.0F));
    return {.centroid = packed_float3((float3(whole) + share + 0.5F + rise * frame[2]) * pitch), .axis = packed_float3(frame[0]), .across = packed_float3(-frame[1])};
}

inline auto gram_determinant(const long3 moments) -> float {
    const auto product = [](const long a, const long b) { return ulong2(ulong(a) * ulong(b), ulong(metal::mulhi(a, b))); };
    const ulong2 squares = product(moments.x, moments.z);
    const ulong2 mixed = product(moments.y, moments.y);
    return float(squares.y - mixed.y - ulong(squares.x < mixed.x)) * 0x1p64F + float(squares.x - mixed.x);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [LABELS]

[[kernel]] void region_runs(
    const Region_textures seen, metal::texture2d<uint, metal::access::write> labels [[texture(2)]], constant imaging_region_rule& rule [[buffer(0)]], device uint* counts [[buffer(2)]]) {
    struct Run {
        Member last;
        uint start;
    };

    const uint row = grid_position().x;
    counts[row] = 0U;
    fold(Steps<imaging_relief_side>(seen.values.get_width()), Run{{NAN, 0U, 0U}, region_empty}, [&](const uint column, const Run run) {
        const uint2 at(column, row);
        const Member member = seen.member(at, rule.channel);
        const bool continued = joined(rule, run.last, member);
        const uint start = continued ? run.start : inside(rule, member) ? link_to(at) : region_empty;
        labels.write(uint4(continued ? start | region_continued : start), at);
        return Run{member, start};
    });
}

[[kernel]] void region_joins(const Region_textures seen, metal::texture2d<uint, metal::access::read_write> labels [[texture(2)]], constant imaging_region_rule& rule [[buffer(0)]]) {
    const uint2 at = grid_position() + uint2(0U, 1U);
    const auto own = seen.members(at, int2(-1, 0), rule.channel);
    const auto connected = [&] {
        const auto above = seen.members(at, int2(-1, -1), rule.channel);
        const bool left = at.x > 0U;
        const bool straight = joined(rule, own[1], above[1]);
        const auto corner = [&](const Member member, const int column) {
            (joined(rule, own[1], member) && !(straight && joined(rule, above[1], member))) ? join(labels, at, uint2(int2(at) + int2(column, -1))) : void();
        };
        (straight && !(left && joined(rule, own[0], own[1]) && joined(rule, own[0], above[0]) && joined(rule, above[0], above[1]))) ? join(labels, at, at - uint2(0U, 1U)) : void();
        (rule.diagonal != 0U && left) ? corner(above[0], -1) : void();
        (rule.diagonal != 0U && at.x + 1U < seen.values.get_width()) ? corner(seen.member(uint2(at.x + 1U, at.y - 1U), rule.channel), 1) : void();
    };
    inside(rule, own[1]) ? connected() : void();
}

[[kernel]] void region_continuations(const Region_textures seen,
    metal::texture2d<uint, metal::access::read_write> labels [[texture(2)]],
    constant imaging_region_rule& rule [[buffer(0)]],
    const device packed_ushort2* sites [[buffer(2)]],
    const device imaging_continuation* rows [[buffer(3)]]) {
    const uint2 line = grid_position();
    const int index = int(line.y) - 2;
    const int2 step = rule.diagonal != 0U ? int2(uint2(line.y % 3U, line.y / 3U)) - 1 : int2(index % 2, index / 2);
    const uint2 extent = texture_extent(seen.values);
    const imaging_continuation row = rows[line.x];
    const uint2 past(row.at.x, row.at.y);
    const uint2 near = past + uint2(step);
    const Covered_texels there = metal::all(past < extent && near < extent) ? Covered_sites{sites, extent}.beyond(row) : Covered_texels{};
    const auto met = [&] {
        const uint2 target = there.closest();
        const Member own = seen.member(near, rule.channel);
        (own.chart == read_or(seen.charts, past, uint4(0U)).x && goes_on(rule, own, seen.member(target, rule.channel))) ? join(labels, near, target) : void();
    };
    there.total() > 0.0F ? met() : void();
}

[[kernel]] void region_roots(metal::texture2d<uint, metal::access::read_write> labels [[texture(2)]], device metal::atomic_uint* counts [[buffer(2)]]) {
    const uint2 at = grid_position();
    const uint own = labels.atomic_load(at).x;
    const uint order = reading_order(at);
    const auto rooted = [&] {
        const uint root = fold(
            Steps<region_numbered>(),
            uint2(link_to(at), own),
            [&](const uint, const uint2 held) { return uint2(held.y, labels.atomic_load(linked_texel(held.y)).x); },
            [](const uint2 held) {
                return held.y != held.x && held.y >= region_linked;
            }).x;
        const uint prior = labels.atomic_fetch_min(linked_texel(root), uint4(order)).x;
        const auto added = [&](const uint row, const uint amount) { metal::atomic_fetch_add_explicit(&counts[row], amount, metal::memory_order_relaxed); };
        const bool shifted = order < prior && (prior >= region_linked || prior / region_side != at.y);
        shifted ? added(at.y, 1U) : void();
        (shifted && prior < region_linked) ? added(prior / region_side, ~0U) : void();
        root != link_to(at) ? void(labels.atomic_fetch_min(at, uint4(root))) : void();
    };
    (own & region_numbered) == 0U ? rooted() : void();
}

[[kernel]] void region_numbers(metal::texture2d<uint, metal::access::read_write> labels [[texture(2)]],
    constant imaging_region_rule& rule [[buffer(0)]],
    const device uint* above [[buffer(2)]],
    device Region_piece* pieces [[buffer(3)]]) {
    const uint row = grid_position().x;
    fold(Steps<imaging_relief_side>(labels.get_width()), above[row] + 1U, [&](const uint column, const uint next) {
        const uint2 at(column, row);
        const uint own = labels.atomic_load(at).x;
        const uint2 root = own >= region_linked ? linked_texel(own) : at;
        const auto numbered = [&] {
            const bool fits = next < rule.capacity;
            fits ? void(pieces[next] = Region_piece{{next, packed_int2(0)}, 0U, 0U, as_type<uint>(ushort2(at))}) : void();
            labels.atomic_store(uint4(fits ? region_numbered + next - 1U : region_empty), root);
            return next + 1U;
        };
        return (own & region_numbered) == 0U && (own < region_linked ? own : labels.atomic_load(root).x) == reading_order(at) ? numbered() : next;
    });
}

// --- [SEAMS]

[[kernel]] void region_seams(const Region_textures seen,
    metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    constant imaging_region_rule& rule [[buffer(0)]],
    coherent(device) device Region_piece* pieces [[buffer(3)]],
    coherent(device) device Region_link* links [[buffer(4)]]) {
    struct Meeting {
        uint2 pieces;
        int2 turn;
    };

    const uint2 at = grid_position();
    const int2 extent = int2(texture_extent(seen.values));
    const uint2 sides = uint2(extent.yx) * uint2(wraps(*domain, shading_texture_wrap_periodic));
    const uint slot = at.y * (sides.x + sides.y) + at.x;
    const int2 step(int(at.x < sides.x), int(at.x >= sides.x));
    const int2 from = (extent - 1) * step + (int(at.x) - step.y * int(sides.x)) * step.yx;
    const int2 beyond = from + step + ((int(at.y) + 1) % 3 - 1) * step.yx;
    const int2 turn = int2(beyond >= extent) - int2(beyond < 0);
    const int2 to = beyond - turn * extent;
    const auto number = [&](const int2 texel) { return piece_number(labels, labels.read(uint2(texel)).x); };
    const auto atomic_of = [](coherent(device) device uint& value) { return reinterpret_cast<coherent(device) device metal::atomic_uint*>(&value); };
    const auto seam = [&](const uint piece) { return metal::atomic_load_explicit(atomic_of(pieces[piece].seam), metal::memory_order_acquire, metal::mem_flags::mem_device); };
    const auto closed = [&](const Meeting held) {
        const uint axes = uint(held.turn.x != 0) | (uint(held.turn.y != 0) << 1U);
        metal::atomic_fetch_or_explicit(atomic_of(pieces[held.pieces.x].endless), axes, metal::memory_order_relaxed);
        return Meeting{};
    };
    const auto linked = [&](const Meeting held) {
        const bool forward = metal::reverse_bits(held.pieces.x) > metal::reverse_bits(held.pieces.y);
        const uint2 ends = metal::select(held.pieces.yx, held.pieces, forward);
        links[slot].piece = ends.y;
        links[slot].turn = packed_int2(metal::select(held.turn, -held.turn, forward));
        uint unlinked = 0U;
        return metal::atomic_compare_exchange_weak_explicit(
                   atomic_of(pieces[ends.x].seam), &unlinked, slot + 1U, metal::memory_order_release, metal::memory_order_relaxed, metal::mem_flags::mem_device)
                   ? Meeting{}
                   : held;
    };
    const auto walked = [&](const Meeting held, const uint2 seams) {
        const Region_link first = crossed(links, seams.x, Region_link{held.pieces.x, packed_int2(held.turn)});
        const Region_link second = crossed(links, seams.y, Region_link{held.pieces.y, packed_int2(0)});
        return Meeting{uint2(first.piece, second.piece), int2(first.turn) - int2(second.turn)};
    };
    const bool meets = metal::all(turn == 0 || sides != 0U) && joined(rule, seen.member(uint2(from), rule.channel), seen.member(uint2(to), rule.channel));
    fold(
        Steps<region_numbered>(),
        Meeting{meets ? uint2(number(from), number(to)) : uint2(0U), meshed_stated ? int2(0) : turn},
        [&](const uint, const Meeting held) {
            const uint2 seams(seam(held.pieces.x), seam(held.pieces.y));
            return metal::any(seams != 0U) ? walked(held, seams) : held.pieces.x == held.pieces.y ? closed(held) : linked(held);
        },
        [](const Meeting held) { return metal::all(held.pieces != 0U); });
}

[[kernel]] void region_places(metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(4), function_constant(meshed_stated)]],
    metal::texture2d<float, metal::access::read> positions [[texture(5), function_constant(meshed_stated)]],
    device Region_piece* pieces [[buffer(3), function_constant(repeats_stated)]],
    const device Region_link* links [[buffer(4), function_constant(repeats_stated)]],
    device Moments<imaging_region_middle_sums>* middles [[buffer(6), function_constant(meshed_stated)]]) {
    const float pitch = meshed_stated ? mesh_pitch(texture_extent(labels)) : 1.0F;
    const auto atomic_of = [](device uint& value) { return reinterpret_cast<device metal::atomic_uint*>(&value); };
    each_piece(labels, grid_position().x, [&](const uint number, const uint2 first, const uint length) {
        const Region_link region = fold(
            Steps<region_numbered>(repeats_stated ? region_numbered : 0U),
            Region_link{number, packed_int2(0)},
            [&](const uint, const Region_link held) { return crossed(links, pieces[held.piece].seam, held); },
            [&](const Region_link held) { return repeats_stated && pieces[held.piece].seam != 0U; });
        const auto placed = [&] {
            pieces[number].region = region;
            metal::atomic_fetch_or_explicit(
                atomic_of(pieces[region.piece].endless), metal::atomic_load_explicit(atomic_of(pieces[number].endless), metal::memory_order_relaxed), metal::memory_order_relaxed);
            metal::atomic_fetch_min_explicit(atomic_of(pieces[region.piece].key), pieces[number].key, metal::memory_order_relaxed);
        };
        (repeats_stated && region.piece != number && pieces[number].key == as_type<uint>(ushort2(first))) ? placed() : void();
        meshed_stated ? add_surface_moments(middles[region.piece].sums,
                            positions,
                            charts,
                            first,
                            length,
                            [&](const Surface_location& own, const long weight) {
                                const long3 place = long3(metal::floor(own.point / pitch));
                                const long3 normal = long3(metal::rint(own.normal() * (float(weight) * normal_steps)));
                                const long3 moment = weight * place;
                                const long3 leaning = place * normal;
                                return metal::array<long, imaging_region_middle_sums>{{weight, moment.x, moment.y, moment.z, normal.x, normal.y, normal.z, leaning.x + leaning.y + leaning.z}};
                            })
                      : void();
    });
}

// --- [MEASURES]

[[kernel]] void region_measures(metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(4), function_constant(meshed_stated)]],
    metal::texture2d<float, metal::access::read> positions [[texture(5), function_constant(meshed_stated)]],
    const device Region_piece* pieces [[buffer(3)]],
    const device Moments<imaging_region_middle_sums>* middles [[buffer(6), function_constant(meshed_stated)]],
    device Moments<imaging_region_spread_sums>* spreads [[buffer(7)]]) {
    const uint2 extent = texture_extent(labels);
    const float pitch = meshed_stated ? mesh_pitch(extent) : 1.0F;
    each_piece(labels, grid_position().x, [&](const uint number, const uint2 first, const uint length) {
        const Region_link region = region_place(pieces, number);
        const auto flat = [&] {
            const long count = long(length);
            const long2 origin = long2(first) + long2(int2(region.turn)) * long2(extent);
            const long pairs = count * (count - 1L) / 2L;
            const long across = count * origin.x + pairs;
            return metal::array<long, imaging_region_spread_sums>{
                {count, across, count * origin.y, origin.x * (across + pairs) + pairs * (2L * count - 1L) / 3L, across * origin.y, count * origin.y * origin.y}
            };
        };
        const auto meshed = [&] {
            const imaging_region about = rolled_about(middles[region.piece], pitch);
            add_surface_moments(spreads[region.piece].sums, positions, charts, first, length, [&](const Surface_location& own, const long weight) {
                const long2 place = long2(metal::floor(about.laid(own).point.xy / pitch));
                const long2 moment = weight * place;
                return metal::array<long, imaging_region_spread_sums>{{weight, moment.x, moment.y, moment.x * place.x, moment.x * place.y, moment.y * place.y}};
            });
        };
        meshed_stated ? meshed() : add_moments(spreads[region.piece].sums, flat());
    });
}

[[kernel]] void region_shapes(metal::texture2d<uint, metal::access::read> labels [[texture(2), function_constant(meshed_stated)]],
    const device uint& found [[buffer(2)]],
    const device Region_piece* pieces [[buffer(3)]],
    device imaging_region* regions [[buffer(5)]],
    const device Moments<imaging_region_middle_sums>* middles [[buffer(6), function_constant(meshed_stated)]],
    const device Moments<imaging_region_spread_sums>* spreads [[buffer(7)]]) {
    const uint number = grid_position().x;
    const auto shaped = [&] {
        const auto sum = [&](const uint index) { return wide_sum(spreads[number].sums[index]); };
        const long weight = sum(0U);
        const long2 sums(sum(1U), sum(2U));
        const long2 middle = sums / weight;
        const float2 share = float2(sums - middle * weight) / float(weight);
        const long3 centered(
            sum(3U) + middle.x * (weight * middle.x - 2 * sums.x), sum(4U) + middle.x * (weight * middle.y - sums.y) - middle.y * sums.x, sum(5U) + middle.y * (weight * middle.y - 2 * sums.y));
        const float2 texel(domain->texel_size);
        const float2 pitch = meshed_stated ? float2(mesh_pitch(texture_extent(labels))) : texel;
        const float2 texel_variance = meshed_stated ? (texel * texel / (pitch * pitch) - 1.0F) / 12.0F : float2(1.0F / 12.0F);
        const float3 spread = float3(centered) / float(weight) - float3(share.x * share, share.y * share.y) + float3(texel_variance.x, 0.0F, texel_variance.y);
        const float3 covariance = spread * float3(pitch.x * pitch, pitch.y * pitch.y);
        const float drift = metal::dot(float3(centered), float3(share.y * share.y, -2.0F * share.x * share.y, share.x * share.x));
        const float determinant = (gram_determinant(centered) / float(weight) - drift) / float(weight) + metal::dot(texel_variance.yx, spread.xz) - texel_variance.x * texel_variance.y;
        const float2 difference(0.5F * (covariance.x - covariance.z), covariance.y);
        const float longest = 0.5F * (covariance.x + covariance.z) + metal::length(difference);
        const float2 scales(pitch.x * pitch.y, metal::min(texel.x, texel.y));
        const float shortest = metal::max(determinant * (scales.x * scales.x) / longest, scales.y * scales.y / 12.0F);
        const float2 along = bearing(metal::any(difference != 0.0F) ? 0.5F * metal::precise::atan2(difference.y, difference.x) : 0.0F);
        const imaging_region about = meshed_stated ? rolled_about(middles[number], pitch.x) : imaging_region{.axis = packed_float3(1.0F, 0.0F, 0.0F), .across = packed_float3(0.0F, 1.0F, 0.0F)};
        const auto lifted = [&](const float2 way) { return float3(about.axis) * way.x + float3(about.across) * way.y; };
        return imaging_region{
            packed_float3(float3(about.centroid) + lifted((float2(middle) + share + 0.5F) * pitch)),
            packed_float3(lifted(along)),
            packed_float3(lifted(float2(-along.y, along.x))),
            packed_float2(metal::sqrt(3.0F * float2(longest, shortest))),
            float(weight) * region_cell(),
            pieces[number].key,
            pieces[number].endless
        };
    };
    regions[number] = (number > 0U && number <= found && pieces[number].region.piece == number) ? shaped() : imaging_region{};
}

[[kernel]] void imaging_region_texels(metal::texture2d<uint, metal::access::write> numbers [[texture(0)]],
    metal::texture2d<uint, metal::access::write> entries [[texture(1)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    metal::texture2d<float, metal::access::write> indices [[texture(3)]],
    const device Region_piece* pieces [[buffer(3), function_constant(searched_stated)]],
    const device packed_ushort2* sites [[buffer(6), function_constant(sites_stated)]]) {
    const uint2 pixel = grid_position();
    const uint4 label = labels.read(Covered_sites{sites_stated ? sites : nullptr, texture_extent(labels)}.nearest(pixel));
    const auto placed = [&] {
        const uint number = piece_number(labels, label.x);
        const auto entry = [&] {
            const Region_link region = region_place(pieces, number);
            return uint4(region.piece, as_type<uint2>(int2(region.turn)), pieces[region.piece].key + 1U);
        };
        return number != 0U ? entry() : uint4(0U);
    };
    const uint4 value = searched_stated ? placed() : label;
    write_bound(numbers, value, pixel);
    write_bound(entries, value, pixel);
    write_bound(indices, float4(float(value.x)), pixel);
}

[[kernel]] void region_frames(metal::texture2d<float, metal::access::write> places [[texture(0)]],
    metal::texture2d<float, metal::access::write> cuts [[texture(1)]],
    metal::texture2d<float, metal::access::write> lifts [[texture(2)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(3)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(4), function_constant(meshed_stated)]],
    metal::texture2d<float, metal::access::read> positions [[texture(5), function_constant(meshed_stated)]],
    const device imaging_region* regions [[buffer(0)]],
    constant imaging_region_stock& stock [[buffer(2)]],
    constant uint& capacity [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const uint4 entry = numbers.read(pixel);
    const bool held = entry.x > 0U && entry.x < capacity && (!meshed_stated || positions.read(pixel).a != 0.0F);
    const imaging_region region = held ? regions[entry.x] : imaging_region{};
    const auto flat = [&] {
        const float2 place = (graphics::shading::sample_position(pixel) + float2(as_type<int2>(entry.yz)) * float2(texture_extent(numbers))) * float2(domain->texel_size);
        const metal::float2x2 basis(float3(region.axis).xy, float3(region.across).xy);
        return Surface_location{float3((place - float3(region.centroid).xy) * basis, 0.0F), float3(basis[0].x, basis[1].x, 0.0F), float3(basis[0].y, basis[1].y, 0.0F), 1.0F};
    };
    const Surface_location at = held ? (meshed_stated ? region.laid(surface_steps(positions, charts, pixel)) : flat()) : Surface_location{};
    const float2 local = at.point.xy;
    const auto emit = [&](const metal::texture2d<float, metal::access::write> target, const float4 absent, const auto value) {
        !metal::is_null_texture(target) ? target.write(held ? value() : absent, pixel) : void();
    };
    emit(places, float4(0.0F), [&] { return float4(local, safe_div(local, float2(region.half_extent))); });
    emit(cuts, float4(0.0F), [&] {
        const float4 draws = normal_draws(int4(int(region.key), 0, 0, 0), stock.seed);
        return float4(float3(rotation(stock.turn * draws.w) * local, 0.0F) + draws.xyz * float3(stock.spread), 1.0F);
    });
    emit(lifts, float4(0.0F, 0.0F, 0.0F, 1.0F), [&] {
        const float3 laid = normal_draws(int4(int(region.key), 1, 0, 0), stock.seed).xyz;
        const float2 lean = stock.tilt * laid.xy;
        return float4(metal::dot(local, lean) + stock.rise * laid.z, metal::dot(lean, safe_normalize(at.dx.xy)), metal::dot(lean, safe_normalize(at.dy.xy)), 1.0F);
    });
}
