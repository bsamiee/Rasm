#include <metal_stdlib>

#include "graphics/imaging/relief/regions.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/hash.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint region_numbered = 1U << 31U;
constexpr constant uint region_member = 1U << 15U;
constexpr constant uint region_walk = 4U * uint(relief_side);
constexpr constant uint region_links = uint(region_seam_lines) * uint(relief_side);
constexpr constant uint region_seam_walk = 1U << 14U;

static_assert(uint(relief_side) <= region_member);

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Member {
    float value;
    uint element;
};

struct Joining {
    metal::texture2d<float, metal::access::read> values;
    metal::texture2d<uint, metal::access::read> elements;
    Region_rule rule;

    auto member(const uint2 at) const -> Member { return {values.read(at)[rule.channel], read_or(elements, at, uint4(0U)).x}; }

    auto members(const uint2 at, const int2 offset) const -> metal::array<Member, 2> {
        const auto [first, second] = clamped_pair<2, 1>(values, int2(at), offset);
        const auto kinds = [&] {
            const auto [left, right] = clamped_pair<2, 1>(elements, int2(at), offset);
            return uint2(left.x, right.x);
        };
        const uint2 element = metal::is_null_texture(elements) ? uint2(0U) : kinds();
        return {{{first[rule.channel], element.x}, {second[rule.channel], element.y}}};
    }

    auto inside(const Member at) const -> bool { return at.value >= rule.low && at.value <= rule.high; }

    auto joined(const Member a, const Member b) const -> bool { return inside(a) && inside(b) && metal::abs(a.value - b.value) <= rule.step && a.element == b.element; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LABELS]

inline auto label(const uint2 at) -> uint { return as_type<uint>(ushort2(at)); }

inline auto place(const uint held) -> uint2 { return uint2(as_type<ushort2>(held & ~region_member)); }

inline auto piece_number(const metal::texture2d<uint, metal::access::read> labels, const uint held) -> uint {
    const auto followed = [&](const uint link) { return (link & region_numbered) != 0U ? link : labels.read(place(link)).x; };
    const uint found = followed(followed(held));
    return metal::select(0U, found ^ region_numbered, (found & region_numbered) != 0U);
}

// --- [PIECES]

template <typename Links>
inline auto crossed(const Links links, const uint seam, const Region_link held) -> Region_link {
    return seam == 0U ? held : Region_link{links[seam - 1U].piece, held.across + links[seam - 1U].across, held.down + links[seam - 1U].down};
}

inline auto rank(const uint piece) -> uint { return nested_scramble(piece, 0U); }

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

[[kernel]] void region_runs(metal::texture2d<float, metal::access::read> values [[texture(0)]],
    metal::texture2d<uint, metal::access::read> elements [[texture(1)]],
    metal::texture2d<uint, metal::access::write> labels [[texture(2)]],
    constant Region_rule& rule [[buffer(0)]],
    device Region_tally* tallies [[buffer(2)]]) {
    struct Run {
        Member last;
        uint start;
    };

    const uint row = grid_position().x;
    const Joining joining{values, elements, rule};
    tallies[row + 1U] = Region_tally{};
    fold(Steps<relief_side>(values.get_width()), Run{{NAN, 0U}, region_numbered}, [&](const uint column, const Run run) {
        const uint2 at(column, row);
        const Member member = joining.member(at);
        const bool continued = joining.joined(run.last, member);
        const uint start = continued ? run.start : joining.inside(member) ? label(at) : region_numbered;
        labels.write(uint4(start | (region_member * uint(continued))), at);
        return Run{member, start};
    });
}

[[kernel]] void region_joins(metal::texture2d<float, metal::access::read> values [[texture(0)]],
    metal::texture2d<uint, metal::access::read> elements [[texture(1)]],
    metal::texture2d<uint, metal::access::read_write> labels [[texture(2)]],
    constant Region_rule& rule [[buffer(0)]],
    device Region_tally* tallies [[buffer(2)]]) {
    const uint2 at = grid_position();
    const Joining joining{values, elements, rule};
    const auto own = joining.members(at, int2(-1, 0));
    const auto above = joining.members(at, int2(-1, -1));
    const bool2 open = at > 0U;
    const bool straight = open.y && joining.joined(own[1], above[1]);
    const bool repeated = open.x && joining.joined(own[0], own[1]) && joining.joined(own[0], above[0]) && joining.joined(above[0], above[1]);
    const auto parent = [&](const int2 offset) { return labels.atomic_load(uint2(int2(at) + offset)).x & ~region_member; };
    const auto ordered = [](const uint a, const uint b) { return uint2(metal::max(a, b), metal::min(a, b)); };
    const auto cut = [&](const bool meets, const int column) {
        const uint2 left = fold(
            Steps<region_walk>(),
            meets ? ordered(parent(int2(0)), parent(int2(column, -1))) : uint2(0U),
            [&](const uint, const uint2 link) {
                const uint prior = labels.atomic_fetch_min(place(link.x), uint4(link.y)).x;
                return prior == link.x ? link.yy : ordered(prior, link.y);
            },
            [](const uint2 link) { return link.x != link.y; });
        return uint(left.x != left.y);
    };
    const auto corner = [&](const bool held, const Member member, const int column) { return cut(held && joining.joined(own[1], member) && !(straight && joining.joined(above[1], member)), column); };
    const auto corners = [&] { return corner(open.x, above[0], -1) + corner(at.x + 1U < values.get_width(), joining.members(at, int2(0, -1))[1], 1); };
    added(tallies[at.y + 1U].unfinished, cut(straight && !repeated, 0) + (open.y && rule.diagonal != 0U ? corners() : 0U));
}

[[kernel]] void region_roots(metal::texture2d<uint, metal::access::read_write> labels [[texture(2)]], device Region_tally* tallies [[buffer(2)]]) {
    struct Climb {
        uint column;
        uint child;
        uint at;
        uint regions;
    };

    const uint row = grid_position().x;
    const uint width = labels.get_width();
    const auto opened = [&](const uint column, const uint regions) {
        const uint own = label(uint2(column, row));
        return Climb{column, own, own, regions};
    };
    const Climb climbed = fold(
        Steps<region_walk>(),
        opened(0U, 0U),
        [&](const uint, const Climb held) {
            const uint own = label(uint2(held.column, row));
            const uint above = labels.atomic_load(place(held.at)).x;
            const bool start = (above & (region_numbered | region_member)) == 0U;
            const bool ended = !start || above == held.at;
            each(Steps<1U>(uint(start)), [&](const uint) { labels.atomic_fetch_min(place(ended ? own : held.child), uint4(above)); });
            return ended ? opened(held.column + 1U, held.regions + uint(above == own)) : Climb{held.column, held.at, above, held.regions};
        },
        [&](const Climb held) { return held.column < width; });
    tallies[row + 1U] = Region_tally{climbed.regions, tallies[row + 1U].unfinished + width - climbed.column};
}

[[kernel]] void region_offsets(metal::texture2d<uint, metal::access::read> labels [[texture(2)]], device Region_tally* tallies [[buffer(2)]]) {
    tallies[0] = fold(Steps<relief_side>(labels.get_height()), Region_tally{1U, 0U}, [&](const uint row, const Region_tally held) {
        const Region_tally own = tallies[row + 1U];
        tallies[row + 1U] = Region_tally{held.regions, 0U};
        return Region_tally{held.regions + own.regions, held.unfinished + own.unfinished};
    });
}

[[kernel]] void region_numbers(metal::texture2d<uint, metal::access::read_write> labels [[texture(2)]],
    constant Region_rule& rule [[buffer(0)]],
    const device Region_tally* tallies [[buffer(2)]],
    device Region_piece* pieces [[buffer(3)]],
    device Region* regions [[buffer(5)]]) {
    const uint row = grid_position().x;
    fold(Steps<relief_side>(labels.get_width()), tallies[row + 1U].regions, [&](const uint column, const uint next) {
        const uint2 at(column, row);
        const uint own = label(at);
        const auto opened = [&] {
            pieces[next] = Region_piece{};
            regions[next] = Region{.key = own};
            return next;
        };
        const auto numbered = [&] {
            labels.write(uint4(region_numbered | (next < rule.capacity ? opened() : 0U)), at);
            return next + 1U;
        };
        return labels.read(at).x == own ? numbered() : next;
    });
}

[[kernel]] void region_seams(metal::texture2d<float, metal::access::read> values [[texture(0)]],
    metal::texture2d<uint, metal::access::read> elements [[texture(1)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    constant Region_rule& rule [[buffer(0)]],
    device Region_tally* tallies [[buffer(2)]],
    coherent(device) device Region_piece* pieces [[buffer(3)]],
    coherent(device) device Region_link* links [[buffer(4)]]) {
    struct Meeting {
        uint2 pieces;
        int2 turn;
    };

    const uint2 at = grid_position();
    const int2 extent = int2(texture_extent(values));
    const uint slot = at.y * uint(metal::max(extent.x, extent.y)) + at.x;
    const Joining joining{values, elements, rule};
    const int2 step = int2(int(at.y + 1U), int(at.y)) & 1;
    const int2 from = (extent - 1) * step + int(at.x) * step.yx;
    const int2 beyond = from + step + ((int(at.y / 2U) + 1) % 3 - 1) * step.yx;
    const int2 turn = int2(beyond >= extent) - int2(beyond < 0);
    const int2 to = beyond - turn * extent;
    const auto number = [&](const int2 texel) { return piece_number(labels, labels.read(uint2(texel)).x); };
    const auto found = [&] {
        const uint2 met(number(from), number(to));
        return metal::all(met != 0U) ? Meeting{met, turn} : Meeting{};
    };
    const auto word = [&](const uint piece) { return reinterpret_cast<coherent(device) device metal::atomic_uint*>(&pieces[piece].seam); };
    const auto seam = [&](const uint piece) { return metal::atomic_load_explicit(word(piece), metal::memory_order_acquire, metal::mem_flags::mem_device); };
    const auto closed = [&](const Meeting held) {
        const uint axes = uint(held.turn.x != 0) | (uint(held.turn.y != 0) << 1U);
        coherent(device) device metal::atomic_uint* const endless = reinterpret_cast<coherent(device) device metal::atomic_uint*>(&pieces[held.pieces.x].endless);
        metal::atomic_fetch_or_explicit(endless, axes, metal::memory_order_relaxed);
        return Meeting{};
    };
    const auto linked = [&](const Meeting held) {
        const bool forward = rank(held.pieces.x) < rank(held.pieces.y);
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
    const bool meets = metal::all(from < extent) && (at.y < 2U || rule.diagonal != 0U) && metal::all(turn == 0 || wraps(rule.domain, metal_wrap_mode_code_periodic))
                       && joining.joined(joining.member(uint2(from)), joining.member(uint2(to)));
    const Meeting left = fold(
        Steps<region_seam_walk>(),
        meets ? found() : Meeting{},
        [&](const uint, const Meeting held) {
            const uint2 seams(seam(held.pieces.x), seam(held.pieces.y));
            return metal::any(seams != 0U) ? walked(held, seams) : held.pieces.x == held.pieces.y ? closed(held) : linked(held);
        },
        [](const Meeting held) { return held.pieces.x != 0U; });
    added(tallies->unfinished, uint(left.pieces.x != 0U));
}

[[kernel]] void region_places(
    constant Region_tally* tallies [[buffer(2)]], device Region_piece* pieces [[buffer(3)]], const device Region_link* links [[buffer(4)]], device Region* regions [[buffer(5)]]) {
    const uint number = grid_position().x;
    const auto placed = [&](const uint) {
        const Region_link region = fold(
            Steps<region_links>(),
            Region_link{number, 0, 0},
            [&](const uint, const Region_link held) { return crossed(links, pieces[held.piece].seam, held); },
            [&](const Region_link held) { return pieces[held.piece].seam != 0U; });
        const auto endless = [&](const uint piece) { return reinterpret_cast<device metal::atomic_uint*>(&pieces[piece].endless); };
        pieces[number].region = region;
        metal::atomic_fetch_or_explicit(endless(region.piece), metal::atomic_load_explicit(endless(number), metal::memory_order_relaxed), metal::memory_order_relaxed);
        each(Steps<1U>(uint(region.piece != number)),
            [&](const uint) { metal::atomic_fetch_min_explicit(reinterpret_cast<device metal::atomic_uint*>(&regions[region.piece].key), regions[number].key, metal::memory_order_relaxed); });
    };
    each(Steps<1U>(uint(number > 0U && tallies->regions > number)), placed);
}

[[kernel]] void region_measures(metal::texture2d<uint, metal::access::read> labels [[texture(2)]], device Region_piece* pieces [[buffer(3)]]) {
    struct Run {
        uint label;
        uint start;
    };

    const uint row = grid_position().x;
    const uint2 extent = texture_extent(labels);
    const auto closed = [&](const Run run, const uint end) {
        const uint number = piece_number(labels, run.label);
        const auto summed = [&](const uint) {
            const Region_link region = region_place(pieces, number);
            const long2 first = long2(uint2(run.start, row)) + long2(int2(region.across, region.down)) * long2(extent);
            const long count = long(end - run.start);
            const long pairs = count * (count - 1) / 2;
            const long across = count * first.x + pairs;
            const long squared = first.x * (across + pairs) + pairs * (2 * count - 1) / 3;
            const metal::array<long, region_sums> sums{{count, across, count * first.y, squared, across * first.y, count * first.y * first.y}};
            each(Steps<region_sums>(), [&](const uint index) {
                device uint(&words)[2] = pieces[region.piece].sums[index];
                const uint low = uint(sums[index]);
                const uint prior = added(words[0], low);
                added(words[1], uint(sums[index] >> 32) + uint(prior + low < prior));
            });
        };
        each(Steps<1U>(number), summed);
    };
    const Run last = fold(Steps<relief_side>(extent.x), Run{region_numbered, 0U}, [&](const uint column, const Run run) {
        const uint held = labels.read(uint2(column, row)).x;
        const auto opened = [&] {
            closed(run, column);
            return Run{held, column};
        };
        return (held & (region_numbered | region_member)) == region_member ? run : opened();
    });
    closed(last, extent.x);
}

[[kernel]] void region_shapes(
    constant Region_rule& rule [[buffer(0)]], constant Region_tally* tallies [[buffer(2)]], const device Region_piece* pieces [[buffer(3)]], device Region* regions [[buffer(5)]]) {
    const uint number = grid_position().x;
    const device Region_piece& piece = pieces[number];
    const auto shaped = [&](const uint) {
        const auto sum = [&](const uint index) { return as_type<long>(uint2(piece.sums[index][0], piece.sums[index][1])); };
        const long count = sum(0U);
        const long2 sums(sum(1U), sum(2U));
        const long2 middle = sums / count;
        const float2 share = float2(sums - middle * count) / float(count);
        const long3 centered(
            sum(3U) + middle.x * (count * middle.x - 2 * sums.x), sum(4U) + middle.x * (count * middle.y - sums.y) - middle.y * sums.x, sum(5U) + middle.y * (count * middle.y - 2 * sums.y));
        constexpr float texel_variance = 1.0F / 12.0F;
        const float2 texel_size = rule.domain.texel_size;
        const float3 spread = float3(centered) / float(count) - float3(share.x * share, share.y * share.y) + float3(texel_variance, 0.0F, texel_variance);
        const float3 covariance = spread * float3(texel_size.x * texel_size, texel_size.y * texel_size.y);
        const float drift = metal::dot(float3(centered), float3(share.y * share.y, -2.0F * share.x * share.y, share.x * share.x));
        const float determinant = (gram_determinant(centered) / float(count) - drift) / float(count) + texel_variance * (spread.x + spread.z - texel_variance);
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
            float(count) * area,
            regions[number].key,
            piece.endless
        };
    };
    const bool whole = number > 0U && tallies->regions > number && piece.region.piece == number;
    each(Steps<1U>(uint(whole)), shaped);
}

[[kernel]] void region_frames(metal::texture2d<uint, metal::access::write> charts [[texture(0)]],
    metal::texture2d<float, metal::access::write> locals [[texture(1)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    metal::texture2d<float, metal::access::write> positions [[texture(3)]],
    constant Region_stock& stock [[buffer(0)]],
    const device Region_piece* pieces [[buffer(3)]],
    const device Region* regions [[buffer(5)]]) {
    struct Frame {
        uint region;
        float4 local;
        float4 point;
    };

    const uint2 pixel = grid_position();
    const uint number = piece_number(labels, labels.read(pixel).x);
    const auto framed = [&]() -> Frame {
        const Region_link whole = region_place(pieces, number);
        const Region region = regions[whole.piece];
        const float2 at = shading::sample_position(pixel) + float2(int2(whole.across, whole.down) * int2(texture_extent(labels)));
        const float2 offset = at * float2(stock.domain.texel_size) - float2(region.centroid);
        const float2 local = offset * rotation(float2(region.axis));
        const float4 draws = normal_draws(int4(int(region.key), 0, 0, 0), stock.seed);
        const float3 cut = float3(rotation(stock.turn * draws.w) * local, 0.0F) + draws.xyz * float3(stock.spread);
        return {whole.piece, float4(local, local / float2(region.half_extent)), float4(cut, 1.0F)};
    };
    const Frame frame = number != 0U ? framed() : Frame{};
    charts.write(uint4(frame.region), pixel);
    locals.write(frame.local, pixel);
    write_bound(positions, frame.point, pixel);
}

[[kernel]] void region_variation(metal::texture2d<float, metal::access::write> base [[texture(0)]],
    metal::texture2d<float, metal::access::write> properties [[texture(1)]],
    metal::texture2d<float, metal::access::read> base_source [[texture(2)]],
    metal::texture2d<float, metal::access::read> properties_source [[texture(3)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(4)]],
    metal::texture2d<float, metal::access::read> locals [[texture(5)]],
    constant Region_variation& variation [[buffer(0)]],
    const device Region* regions [[buffer(5)]]) {
    const uint2 pixel = grid_position();
    const uint number = charts.read(pixel).x;
    const float4 draws = number != 0U ? normal_draws(int4(int(regions[number].key), 0, 0, 0), variation.seed) : float4(0.0F);
    const float rise = metal::dot(locals.read(pixel).xy, variation.tilt * draws.xy) + variation.rise * draws.z;
    base.write(base_source.read(pixel) * float4(metal::fast::exp(float3(variation.density) * draws.w), 1.0F), pixel);
    properties.write(properties_source.read(pixel) + float4(rise, float3(0.0F)), pixel);
}
