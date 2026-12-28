#include <metal_stdlib>

#include "domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "outlines.h"
#include "regions.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint region_numbered = 1U << 30U;
constexpr constant uint region_linked = 1U << 31U;
constexpr constant uint region_continued = region_linked | region_numbered;
constexpr constant uint region_side = uint(relief_side);

static_assert(region_side * region_side == region_numbered);

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Member {
    float value;
    uint element;
};

struct Joining {
    metal::texture2d<float, metal::access::read> values;
    metal::texture2d<uint, metal::access::read> elements;
    metal::texture2d<float, metal::access::read> coverage;
    Region_rule rule;

    auto member(const uint2 at) const -> Member { return {read_or(coverage, at, float4(1.0F)).a > 0.0F ? values.read(at)[rule.channel] : NAN, read_or(elements, at, uint4(0U)).x}; }

    auto members(const uint2 at, const int2 offset) const -> metal::array<Member, 2> {
        const auto [first, second] = clamped_pair<2, 1>(values, int2(at), offset);
        const auto kinds = [&] {
            const auto [left, right] = clamped_pair<2, 1>(elements, int2(at), offset);
            return uint2(left.x, right.x);
        };
        const auto shares = [&] {
            const auto [left, right] = clamped_pair<2, 1>(coverage, int2(at), offset);
            return float2(left.a, right.a);
        };
        const uint2 element = metal::is_null_texture(elements) ? uint2(0U) : kinds();
        const bool2 covered = metal::is_null_texture(coverage) ? bool2(true) : shares() > 0.0F;
        const float2 value = metal::select(float2(NAN), float2(first[rule.channel], second[rule.channel]), covered);
        return {{{value.x, element.x}, {value.y, element.y}}};
    }

    auto inside(const Member at) const -> bool { return at.value >= rule.low && at.value <= rule.high; }

    auto joined(const Member a, const Member b) const -> bool { return inside(a) && inside(b) && metal::abs(a.value - b.value) <= rule.step && a.element == b.element; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LABELS]

inline auto reading_order(const uint2 at) -> uint { return at.y * region_side + at.x; }

inline auto link_to(const uint2 at) -> uint { return region_linked | (metal::reverse_bits(reading_order(at.yx)) >> 2U); }

inline auto linked_texel(const uint label) -> uint2 {
    const uint order = metal::reverse_bits(label << 2U);
    return uint2(order / region_side, order % region_side);
}

inline auto piece_number(const metal::texture2d<uint, metal::access::read> labels, const uint label) -> uint {
    const auto followed = [&](const uint held) { return held >= region_linked ? labels.read(linked_texel(held)).x : held; };
    return followed(followed(label)) ^ region_numbered;
}

// --- [PIECES]

template <typename Links>
inline auto crossed(const Links links, const uint seam, const Region_link held) -> Region_link {
    return seam == 0U ? held : Region_link{links[seam - 1U].piece, held.across + links[seam - 1U].across, held.down + links[seam - 1U].down};
}

inline auto region_place(const device Region_piece* const pieces, const uint number) -> Region_link {
    const Region_link region = pieces[number].region;
    const int2 open = ~(int2(int(pieces[region.piece].endless)) >> int2(0, 1)) & 1;
    return {region.piece, open.x * region.across, open.y * region.down};
}

inline auto added(device uint& word, const uint amount) -> uint {
    return amount > 0U ? metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_uint*>(&word), amount, metal::memory_order_relaxed) : 0U;
}

// --- [SHAPES]

inline auto gram_determinant(const long3 moments) -> float {
    const auto product = [](const long a, const long b) { return ulong2(ulong(a) * ulong(b), ulong(metal::mulhi(a, b))); };
    const ulong2 squares = product(moments.x, moments.z);
    const ulong2 mixed = product(moments.y, moments.y);
    return float(squares.y - mixed.y - ulong(squares.x < mixed.x)) * 0x1p64F + float(squares.x - mixed.x);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [LABELS]

[[kernel]] void region_runs(metal::texture2d<float, metal::access::read> values [[texture(0)]],
    metal::texture2d<uint, metal::access::read> elements [[texture(1)]],
    metal::texture2d<uint, metal::access::write> labels [[texture(2)]],
    metal::texture2d<float, metal::access::read> coverage [[texture(3)]],
    constant Region_rule& rule [[buffer(0)]],
    device uint* counts [[buffer(2)]]) {
    struct Run {
        Member last;
        uint start;
    };

    const uint row = grid_position().x;
    const Joining joining{values, elements, coverage, rule};
    counts[row] = 0U;
    fold(Steps<relief_side>(values.get_width()), Run{{NAN, 0U}, region_numbered}, [&](const uint column, const Run run) {
        const uint2 at(column, row);
        const Member member = joining.member(at);
        const bool continued = joining.joined(run.last, member);
        const uint start = continued ? run.start : joining.inside(member) ? link_to(at) : region_numbered;
        labels.write(uint4(continued ? start | region_continued : start), at);
        return Run{member, start};
    });
}

[[kernel]] void region_joins(metal::texture2d<float, metal::access::read> values [[texture(0)]],
    metal::texture2d<uint, metal::access::read> elements [[texture(1)]],
    metal::texture2d<uint, metal::access::read_write> labels [[texture(2)]],
    metal::texture2d<float, metal::access::read> coverage [[texture(3)]],
    constant Region_rule& rule [[buffer(0)]]) {
    const uint2 at = grid_position();
    const Joining joining{values, elements, coverage, rule};
    const auto own = joining.members(at, int2(-1, 0));
    const auto above = joining.members(at, int2(-1, -1));
    const bool2 open = at > 0U;
    const bool straight = open.y && joining.joined(own[1], above[1]);
    const bool repeated = open.x && joining.joined(own[0], own[1]) && joining.joined(own[0], above[0]) && joining.joined(above[0], above[1]);
    const auto joined_to = [&](const int column) {
        const auto start = [&](const int2 offset) { return labels.atomic_load(uint2(int2(at) + offset)).x & ~region_numbered; };
        const auto ordered = [](const uint a, const uint b) { return uint2(metal::max(a, b), metal::min(a, b)); };
        fold(
            Steps<region_numbered>(),
            ordered(start(int2(0)), start(int2(column, -1))),
            [&](const uint, const uint2 ends) {
                const uint prior = labels.atomic_fetch_min(linked_texel(ends.x), uint4(ends.y)).x;
                return prior == ends.x ? ends.yy : ordered(prior, ends.y);
            },
            [](const uint2 ends) { return ends.x != ends.y; });
    };
    const auto corner = [&](const Member member, const int column) { joining.joined(own[1], member) && !(straight && joining.joined(above[1], member)) ? joined_to(column) : void(); };
    const auto corners = [&] {
        open.x ? corner(above[0], -1) : void();
        at.x + 1U < values.get_width() ? corner(joining.members(at, int2(0, -1))[1], 1) : void();
    };
    straight && !repeated ? joined_to(0) : void();
    rule.diagonal != 0U && open.y ? corners() : void();
}

[[kernel]] void region_roots(metal::texture2d<uint, metal::access::read_write> labels [[texture(2)]], device uint* counts [[buffer(2)]]) {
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
        const bool first = order < prior;
        const bool replaced = first && prior < region_linked;
        added(counts[at.y], uint(first));
        replaced ? void(added(counts[prior / region_side], ~0U)) : void();
        root != link_to(at) ? void(labels.atomic_fetch_min(at, uint4(root))) : void();
    };
    (own & region_numbered) == 0U ? rooted() : void();
}

[[kernel]] void region_numbers(metal::texture2d<uint, metal::access::read_write> labels [[texture(2)]],
    constant Region_rule& rule [[buffer(0)]],
    const device uint* above [[buffer(2)]],
    device Region_piece* pieces [[buffer(3)]],
    device Region* regions [[buffer(5)]]) {
    const uint row = grid_position().x;
    fold(Steps<relief_side>(labels.get_width()), above[row] + 1U, [&](const uint column, const uint next) {
        const uint2 at(column, row);
        const uint own = labels.atomic_load(at).x;
        const uint2 root = own >= region_linked ? linked_texel(own) : at;
        const auto opened = [&] {
            pieces[next] = Region_piece{};
            regions[next] = Region{.key = as_type<uint>(ushort2(at))};
            return next;
        };
        const auto numbered = [&] {
            labels.atomic_store(uint4(region_numbered | (next < rule.capacity ? opened() : 0U)), root);
            return next + 1U;
        };
        return labels.atomic_load(root).x == reading_order(at) ? numbered() : next;
    });
}

// --- [SEAMS]

[[kernel]] void region_seams(metal::texture2d<float, metal::access::read> values [[texture(0)]],
    metal::texture2d<uint, metal::access::read> elements [[texture(1)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    metal::texture2d<float, metal::access::read> coverage [[texture(3)]],
    constant Region_rule& rule [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    coherent(device) device Region_piece* pieces [[buffer(3)]],
    coherent(device) device Region_link* links [[buffer(4)]]) {
    struct Meeting {
        uint2 pieces;
        int2 turn;
    };

    const uint2 at = grid_position();
    const int2 extent = int2(texture_extent(values));
    const uint slot = at.y * uint(metal::max(extent.x, extent.y)) + at.x;
    const Joining joining{values, elements, coverage, rule};
    const int2 step = int2(int(at.y + 1U), int(at.y)) & 1;
    const int2 from = (extent - 1) * step + int(at.x) * step.yx;
    const int2 beyond = from + step + ((int(at.y / 2U) + 1) % 3 - 1) * step.yx;
    const int2 turn = int2(beyond >= extent) - int2(beyond < 0);
    const int2 to = beyond - turn * extent;
    const auto number = [&](const int2 texel) { return piece_number(labels, labels.read(uint2(texel)).x); };
    const auto word = [&](const uint piece) { return reinterpret_cast<coherent(device) device metal::atomic_uint*>(&pieces[piece].seam); };
    const auto seam = [&](const uint piece) { return metal::atomic_load_explicit(word(piece), metal::memory_order_acquire, metal::mem_flags::mem_device); };
    const auto closed = [&](const Meeting held) {
        const uint axes = uint(held.turn.x != 0) | (uint(held.turn.y != 0) << 1U);
        coherent(device) device metal::atomic_uint* const endless = reinterpret_cast<coherent(device) device metal::atomic_uint*>(&pieces[held.pieces.x].endless);
        metal::atomic_fetch_or_explicit(endless, axes, metal::memory_order_relaxed);
        return Meeting{};
    };
    const auto linked = [&](const Meeting held) {
        const uint2 rank = metal::reverse_bits(held.pieces);
        const bool forward = rank.x > rank.y;
        const uint2 ends = metal::select(held.pieces.yx, held.pieces, forward);
        const int2 toward = metal::select(held.turn, -held.turn, forward);
        links[slot].piece = ends.y;
        links[slot].across = toward.x;
        links[slot].down = toward.y;
        uint unlinked = 0U;
        return metal::atomic_compare_exchange_weak_explicit(word(ends.x), &unlinked, slot + 1U, metal::memory_order_release, metal::memory_order_relaxed, metal::mem_flags::mem_device) ? Meeting{}
                                                                                                                                                                                        : held;
    };
    const auto walked = [&](const Meeting held, const uint2 seams) {
        const Region_link first = crossed(links, seams.x, Region_link{held.pieces.x, held.turn.x, held.turn.y});
        const Region_link second = crossed(links, seams.y, Region_link{held.pieces.y, 0, 0});
        return Meeting{uint2(first.piece, second.piece), int2(first.across - second.across, first.down - second.down)};
    };
    const bool meets = metal::all(from < extent) && (at.y < 2U || rule.diagonal != 0U) && metal::all(turn == 0 || wraps(domain, metal_wrap_mode_code_periodic))
                       && joining.joined(joining.member(uint2(from)), joining.member(uint2(to)));
    fold(
        Steps<region_numbered>(),
        Meeting{meets ? uint2(number(from), number(to)) : uint2(0U), turn},
        [&](const uint, const Meeting held) {
            const uint2 seams(seam(held.pieces.x), seam(held.pieces.y));
            return metal::any(seams != 0U) ? walked(held, seams) : held.pieces.x == held.pieces.y ? closed(held) : linked(held);
        },
        [](const Meeting held) { return metal::all(held.pieces != 0U); });
}

[[kernel]] void region_places(const device uint& found [[buffer(2)]], device Region_piece* pieces [[buffer(3)]], const device Region_link* links [[buffer(4)]], device Region* regions [[buffer(5)]]) {
    const uint number = grid_position().x;
    const auto placed = [&] {
        const Region_link region = fold(
            Steps<region_numbered>(),
            Region_link{number, 0, 0},
            [&](const uint, const Region_link held) { return crossed(links, pieces[held.piece].seam, held); },
            [&](const Region_link held) { return pieces[held.piece].seam != 0U; });
        const auto endless = [&](const uint piece) { return reinterpret_cast<device metal::atomic_uint*>(&pieces[piece].endless); };
        device metal::atomic_uint* const key = reinterpret_cast<device metal::atomic_uint*>(&regions[region.piece].key);
        pieces[number].region = region;
        metal::atomic_fetch_or_explicit(endless(region.piece), metal::atomic_load_explicit(endless(number), metal::memory_order_relaxed), metal::memory_order_relaxed);
        region.piece != number ? void(metal::atomic_fetch_min_explicit(key, regions[number].key, metal::memory_order_relaxed)) : void();
    };
    number > 0U && number <= found ? placed() : void();
}

// --- [MEASURES]

[[kernel]] void region_measures(metal::texture2d<uint, metal::access::read> labels [[texture(2)]], device Region_piece* pieces [[buffer(3)]]) {
    struct Run {
        uint label;
        uint start;
    };

    const uint row = grid_position().x;
    const uint2 extent = texture_extent(labels);
    const auto closed = [&](const Run run, const uint end) {
        const uint number = piece_number(labels, run.label);
        const auto summed = [&] {
            const Region_link region = region_place(pieces, number);
            const long2 first = long2(uint2(run.start, row)) + long2(int2(region.across, region.down)) * long2(extent);
            const long count = long(end - run.start);
            const long pairs = count * (count - 1) / 2;
            const long across = count * first.x + pairs;
            const long squared = first.x * (across + pairs) + pairs * (2 * count - 1) / 3;
            const metal::array<long, region_sums> sums{{count, across, count * first.y, squared, across * first.y, count * first.y * first.y}};
            each(Steps<region_sums>(), [&](const uint index) { return add_wide(pieces[region.piece].sums[index], sums[index]); });
        };
        number != 0U ? summed() : void();
    };
    const Run last = fold(Steps<relief_side>(extent.x), Run{region_numbered, 0U}, [&](const uint column, const Run run) {
        const uint held = labels.read(uint2(column, row)).x;
        const auto opened = [&] {
            closed(run, column);
            return Run{held, column};
        };
        return held >= region_continued ? run : opened();
    });
    closed(last, extent.x);
}

[[kernel]] void region_shapes(
    constant Relief_domain& domain [[buffer(1)]], const device uint& found [[buffer(2)]], const device Region_piece* pieces [[buffer(3)]], device Region* regions [[buffer(5)]]) {
    const uint number = grid_position().x;
    const device Region_piece& piece = pieces[number];
    const auto shaped = [&] {
        const auto sum = [&](const uint index) { return wide_sum(piece.sums[index]); };
        const long texels = sum(0U);
        const long2 sums(sum(1U), sum(2U));
        const long2 middle = sums / texels;
        const float2 share = float2(sums - middle * texels) / float(texels);
        const long3 centered(
            sum(3U) + middle.x * (texels * middle.x - 2 * sums.x), sum(4U) + middle.x * (texels * middle.y - sums.y) - middle.y * sums.x, sum(5U) + middle.y * (texels * middle.y - 2 * sums.y));
        constexpr float texel_variance = 1.0F / 12.0F;
        const float2 texel_size = domain.texel_size;
        const float3 spread = float3(centered) / float(texels) - float3(share.x * share, share.y * share.y) + float3(texel_variance, 0.0F, texel_variance);
        const float3 covariance = spread * float3(texel_size.x * texel_size, texel_size.y * texel_size.y);
        const float drift = metal::dot(float3(centered), float3(share.y * share.y, -2.0F * share.x * share.y, share.x * share.x));
        const float determinant = (gram_determinant(centered) / float(texels) - drift) / float(texels) + texel_variance * (spread.x + spread.z - texel_variance);
        const float area = texel_size.x * texel_size.y;
        const float least = metal::min(texel_size.x, texel_size.y);
        const float mean = 0.5F * (covariance.x + covariance.z);
        const float2 difference(0.5F * (covariance.x - covariance.z), covariance.y);
        const float reach = metal::length(difference);
        const float longest = mean + reach;
        const float angle = reach > 0.0F ? 0.5F * metal::precise::atan2(difference.y, difference.x) : 0.0F;
        regions[number] = Region{
            packed_float2((float2(middle) + share + 0.5F) * texel_size),
            packed_float2(bearing(angle)),
            packed_float2(metal::sqrt(3.0F * float2(longest, metal::max(determinant * area * area / longest, texel_variance * least * least)))),
            float(texels) * area,
            regions[number].key,
            piece.endless
        };
    };
    const bool whole = number > 0U && number <= found && piece.region.piece == number;
    whole ? shaped() : void();
}

[[kernel]] void imaging_region_texels(metal::texture2d<uint, metal::access::write> output [[texture(0)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    const device Region_piece* pieces [[buffer(3)]],
    const device Region* regions [[buffer(5)]],
    const device packed_ushort2* sites [[buffer(6)]]) {
    const uint2 pixel = grid_position();
    const uint number = piece_number(labels, labels.read(Covered_nearest{sites, labels.get_width()}(pixel)).x);
    const auto placed = [&] {
        const Region_link region = region_place(pieces, number);
        return uint4(region.piece, as_type<uint2>(int2(region.across, region.down)), regions != nullptr ? regions[region.piece].key + 1U : 0U);
    };
    output.write(number != 0U ? placed() : uint4(0U), pixel);
}

[[kernel]] void region_frames(metal::texture2d<float, metal::access::write> places [[texture(0)]],
    metal::texture2d<float, metal::access::write> cuts [[texture(1)]],
    metal::texture2d<float, metal::access::write> lifts [[texture(2)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(3)]],
    const device Region* regions [[buffer(0)]],
    constant Region_stock& stock [[buffer(1)]],
    constant Relief_domain& domain [[buffer(2)]]) {
    struct Frame {
        float4 place;
        float4 cut;
        float3 lift;
    };

    const uint2 pixel = grid_position();
    const uint4 entry = numbers.read(pixel);
    const auto framed = [&]() -> Frame {
        const Region region = regions[entry.x];
        const float2 at = shading::sample_position(pixel) + float2(as_type<int2>(entry.yz) * int2(texture_extent(numbers)));
        const float2 offset = at * float2(domain.texel_size) - float2(region.centroid);
        const float2 local = offset * rotation(float2(region.axis));
        const float4 draws = normal_draws(int4(int(region.key), 0, 0, 0), stock.seed);
        const float3 cut = float3(rotation(stock.turn * draws.w) * local, 0.0F) + draws.xyz * float3(stock.spread);
        const float3 laid = normal_draws(int4(int(region.key), 1, 0, 0), stock.seed).xyz;
        const float2 lean = stock.tilt * laid.xy;
        return {float4(local, local / float2(region.half_extent)), float4(cut, 1.0F), float3(metal::dot(offset, lean) + stock.rise * laid.z, lean)};
    };
    const Frame frame = entry.x != 0U ? framed() : Frame{};
    write_bound(places, frame.place, pixel);
    write_bound(cuts, frame.cut, pixel);
    write_bound(lifts, float4(frame.lift, 1.0F), pixel);
}
