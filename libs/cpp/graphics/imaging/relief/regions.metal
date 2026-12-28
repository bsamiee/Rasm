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

constexpr constant float boundary_reach = 2.0F;
constexpr constant uint region_numbered = 1U << 30U;
constexpr constant uint region_linked = 1U << 31U;
constexpr constant uint region_continued = region_linked | region_numbered;
constexpr constant uint region_side = uint(relief_side);

static_assert(region_side * region_side == region_numbered);

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Chart_texels {
    metal::texture2d<uint, metal::access::read> charts;
    Covered_sites covered;

    auto chart(const uint2 at) const -> uint {
        const auto named = [&] {
            const uint own = charts.read(at).x;
            return own != 0U ? own : charts.read(covered.nearest(at)).x;
        };
        return metal::is_null_texture(charts) ? 0U : named();
    }

    template <typename Visit>
    auto each_run(const uint2 first, const uint2 step, const uint length, const Visit visit) const -> void {
        fold(Steps<uint(SHRT_MAX)>(length), uint2(0U, chart(first)), [&](const uint place, const uint2 run) {
            const uint end = place + 1U;
            const uint next = end < length ? chart(first + end * step) : run.y;
            const bool ends = end == length || next != run.y;
            ends ? visit(run.x, end - run.x) : void();
            return ends ? uint2(end, next) : run;
        });
    }
};

struct Member {
    float value;
    uint element;
    uint chart;
};

struct Joining {
    metal::texture2d<float, metal::access::read> values;
    metal::texture2d<uint, metal::access::read> elements;
    metal::texture2d<float, metal::access::read> coverage;
    metal::texture2d<uint, metal::access::read> charts;
    Region_rule rule;

    auto member(const uint2 at) const -> Member {
        return {read_or(coverage, at, float4(1.0F)).a > 0.0F ? values.read(at)[rule.channel] : NAN, read_or(elements, at, uint4(0U)).x, read_or(charts, at, uint4(0U)).x};
    }

    auto members(const uint2 at, const int2 offset) const -> metal::array<Member, 2> {
        const auto [first, second] = clamped_pair<2, 1>(values, int2(at), offset);
        const auto numbers = [&](const metal::texture2d<uint, metal::access::read> image) {
            const auto read = [&] {
                const auto [left, right] = clamped_pair<2, 1>(image, int2(at), offset);
                return uint2(left.x, right.x);
            };
            return metal::is_null_texture(image) ? uint2(0U) : read();
        };
        const auto shares = [&] {
            const auto [left, right] = clamped_pair<2, 1>(coverage, int2(at), offset);
            return float2(left.a, right.a);
        };
        const uint2 element = numbers(elements);
        const uint2 chart = numbers(charts);
        const bool2 covered = metal::is_null_texture(coverage) ? bool2(true) : shares() > 0.0F;
        const float2 value = metal::select(float2(NAN), float2(first[rule.channel], second[rule.channel]), covered);
        return {{{value.x, element.x, chart.x}, {value.y, element.y, chart.y}}};
    }

    auto inside(const Member at) const -> bool { return at.value >= rule.low && at.value <= rule.high; }

    auto goes_on(const Member a, const Member b) const -> bool { return inside(a) && inside(b) && metal::abs(a.value - b.value) <= rule.step && a.element == b.element; }

    auto joined(const Member a, const Member b) const -> bool { return goes_on(a, b) && a.chart == b.chart; }
};

struct Meeting {
    uint2 pieces;
    int2 turn;
};

struct Moment_grid {
    static constexpr constant float weights = 16.0F;

    float2 texel_size;
    float2 pitch;
    bool meshed;

    static auto of(const Relief_domain domain, const metal::texture2d<float, metal::access::read> positions) -> Moment_grid {
        constexpr int free_bits = 28;
        constexpr int finest = 6;
        const float2 texel_size(domain.texel_size);
        const auto even = [&] {
            const uint2 extent = texture_extent(positions);
            const int halvings = metal::min(finest, free_bits - 2 * int(metal::ceil(metal::log2(float(metal::max(extent.x, extent.y))))));
            return float2(metal::ldexp(metal::sqrt(texel_size.x * texel_size.y), -halvings));
        };
        const bool meshed = !metal::is_null_texture(positions);
        return {texel_size, meshed ? even() : texel_size, meshed};
    }

    auto cell() const -> float { return texel_size.x * texel_size.y / (meshed ? weights : 1.0F); }

    auto place(const Region_plane plane, const Surface_location at) const -> long3 {
        const float share = metal::length(metal::cross(at.dx, at.dy)) / cell();
        return long3(long2(metal::rint(plane(at.point) / pitch)), long(metal::clamp(metal::rint(share), 1.0F, float(USHRT_MAX))));
    }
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
    const auto turned = [&] { return Region_link{links[seam - 1U].piece, held.across + links[seam - 1U].across, held.down + links[seam - 1U].down}; };
    return seam == 0U ? held : seam >= region_linked ? Region_link{seam ^ region_linked, held.across, held.down} : turned();
}

inline auto unite(coherent(device) device Region_piece* const pieces, coherent(device) device Region_link* const links, const uint slot, const Meeting met) -> void {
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
        const auto turned = [&] {
            links[slot].piece = ends.y;
            links[slot].across = toward.x;
            links[slot].down = toward.y;
            return slot + 1U;
        };
        const uint link = metal::any(toward != 0) ? turned() : region_linked | ends.y;
        uint unlinked = 0U;
        const bool taken = metal::atomic_compare_exchange_weak_explicit(word(ends.x), &unlinked, link, metal::memory_order_release, metal::memory_order_relaxed, metal::mem_flags::mem_device);
        return taken ? Meeting{} : held;
    };
    const auto walked = [&](const Meeting held, const uint2 seams) {
        const Region_link first = crossed(links, seams.x, Region_link{held.pieces.x, held.turn.x, held.turn.y});
        const Region_link second = crossed(links, seams.y, Region_link{held.pieces.y, 0, 0});
        return Meeting{uint2(first.piece, second.piece), int2(first.across - second.across, first.down - second.down)};
    };
    fold(
        Steps<region_numbered>(),
        met,
        [&](const uint, const Meeting held) {
            const uint2 seams(seam(held.pieces.x), seam(held.pieces.y));
            return metal::any(seams != 0U) ? walked(held, seams) : held.pieces.x == held.pieces.y ? closed(held) : linked(held);
        },
        [](const Meeting held) { return metal::all(held.pieces != 0U); });
}

inline auto region_place(const device Region_piece* const pieces, const uint number) -> Region_link {
    const Region_link region = pieces[number].region;
    const int2 open = ~(int2(int(pieces[region.piece].endless)) >> int2(0, 1)) & 1;
    return {region.piece, open.x * region.across, open.y * region.down};
}

inline auto added(device uint& word, const uint amount) -> uint {
    return amount > 0U ? metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_uint*>(&word), amount, metal::memory_order_relaxed) : 0U;
}

// --- [DISTANCES]

inline auto edge_distance(const float2 site, const float inset, const float2 fall, const float sense, const float2 texel_size) -> float4 {
    constexpr float half_texel = 0.5F;
    const float2 outward = metal::any(fall != 0.0F) ? metal::normalize(fall) : sense * metal::normalize(site);
    const float2 along = float2(-outward.y, outward.x) * texel_size;
    const float2 offset = (site - inset * outward) * texel_size;
    const float lateral = metal::dot(offset, along) / metal::length_squared(along);
    const float held = metal::clamp(lateral, -half_texel, half_texel);
    const float2 reach = offset - held * along;
    const float2 facing = held == lateral ? metal::normalize(outward / texel_size) : sense * safe_normalize(reach);
    return float4(sense * metal::length(reach), facing, 1.0F);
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

// --- [DISTANCES]

[[kernel]] void boundary_edges(metal::texture2d<float, metal::access::read> mask [[texture(0)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(2)]],
    constant Relief_boundary& boundary [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    device uint* edges [[buffer(4)]],
    const device packed_ushort2* sites [[buffer(5)]]) {
    const uint2 at = grid_position();
    const Chart_texels texels{charts, {sites, texture_extent(mask)}};
    const uint chart = texels.chart(at);
    const auto beside_or_own = [&](const uint2 near) { return int2(texels.covered.nearest(texels.chart(near) == chart ? near : at)); };
    const auto inset = [&](const int2 offset) {
        const int2 near = texel_index(domain, int2(at) + offset, texture_extent(mask));
        const float excess = fetched(mask, metal::all(near >= 0) ? beside_or_own(uint2(near)) : near)[boundary.channel] - boundary.level;
        const float span = metal::max(excess < 0.0F ? boundary.level : 1.0F - boundary.level, FLT_MIN);
        return metal::clamp(0.5F * excess / span, -0.5F, 0.5F);
    };
    const auto across = [&](const int2 step) { return 2.0F * (inset(-step) - inset(step)) + inset(-step - step.yx) - inset(step - step.yx) + inset(step.yx - step) - inset(step + step.yx); };
    const float2 outward = safe_normalize(float2(across(int2(1, 0)), across(int2(0, 1))));
    const float own = inset(int2(0));
    const float4 beside(inset(int2(-1, 0)), inset(int2(1, 0)), inset(int2(0, -1)), inset(int2(0, 1)));
    const float4 partial = metal::select(float4(0.0F), float4(1.0F), metal::abs(beside) < 0.5F);
    const float seen = safe_div(metal::dot(partial, beside + float4(-outward, outward).xzyw), metal::dot(partial, float4(1.0F)), own);
    const float held = metal::abs(own) < 0.5F ? own : 2.0F * own * metal::clamp(2.0F * own * seen, 0.5F, 1.5F);
    edges[at.y * mask.get_width() + at.x] = metal::pack_float_to_snorm10a2(float4(outward, held / boundary_reach, 0.0F));
}

[[kernel]] void boundary_rows(metal::texture2d<float, metal::access::read> mask [[texture(0)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(2)]],
    constant Relief_boundary& boundary [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    device short* offsets [[buffer(2)]],
    const device packed_ushort2* sites [[buffer(5)]]) {
    const uint2 line = grid_position();
    const uint width = mask.get_width();
    const Chart_texels texels{charts, {sites, texture_extent(mask)}};
    texels.each_run(uint2(0U, line.x), uint2(1U, 0U), width, [&](const uint start, const uint count) {
        const uint laps = count == width ? imaging_distance_laps(domain.across) : 1U;
        const auto marked = [&](const uint column) { return (mask.read(texels.covered.nearest(uint2(start + column, line.x)))[boundary.channel] >= boundary.level) == (line.y == 0U); };
        site_offsets(count, laps, offsets + 2U * (line.x * width + start) + line.y, 2U, marked);
    });
}

[[kernel]] void boundary_distances(metal::texture2d<float, metal::access::write> output [[texture(1)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(2)]],
    constant Relief_domain& domain [[buffer(1)]],
    const device short* offsets [[buffer(2)]],
    device packed_ushort2* stack [[buffer(3)]],
    const device uint* edges [[buffer(4)]],
    const device packed_ushort2* sites [[buffer(5)]]) {
    const uint across = grid_position().x;
    const uint2 extent = texture_extent(output);
    const float aspect = metal::precise::divide(domain.texel_size.x, domain.texel_size.y);
    const Chart_texels texels{charts, {sites, extent}};
    const auto edge = [&](const int2 texel) {
        const uint2 at = uint2(texel_index(domain, texel, extent));
        return metal::unpack_snorm10a2_to_float(edges[at.y * extent.x + at.x]);
    };
    const auto closer = [](const float4 a, const float4 b) { return metal::abs(a.x) < metal::abs(b.x) ? a : b; };
    const auto measured = [&](const uint side, const uint start, const uint length) {
        const uint first = start * extent.x + across;
        const uint laps = length == extent.y ? imaging_distance_laps(domain.down) : 1U;
        const Site_column column{offsets + 2U * first + side, stack + first, uint2(2U, 1U) * extent.x, length, laps, aspect * aspect};
        const float sense = side == 0U ? 1.0F : -1.0F;
        const auto distance = [&](const int2 reach, const float4 stored) { return edge_distance(float2(reach), boundary_reach * stored.z, stored.xy, sense, domain.texel_size); };
        column.walk([&](const uint row, const uint held, const uint count) {
            const int2 at = int2(int(across), int(start + row));
            const auto sited = [&](const uint from) {
                const int2 reach = column.reach(row, from);
                return distance(reach, edge(at - reach));
            };
            const auto closest = [&] {
                const float4 own = edge(at);
                const float4 level = column.offset(row) != Site_column::absent ? sited(row) : float4(sense * INFINITY, 0.0F, 0.0F, 0.0F);
                const float4 crossed = boundary_reach * metal::abs(own.z) < 0.5F && metal::any(own.xy != 0.0F) ? closer(distance(int2(0), own), level) : level;
                return fold(Steps<3U>(), crossed, [&](const uint step, const float4 best) {
                    const uint candidate = held + step - 2U;
                    return candidate < count ? closer(sited(ushort2(column.site(candidate)).x), best) : best;
                });
            };
            column.offset(row) != 0 ? output.write(closest(), uint2(across, start + column.folded(row))) : void();
        });
    };
    texels.each_run(uint2(across, 0U), uint2(0U, 1U), extent.y, [&](const uint start, const uint length) { each(Steps<2U>(), [&](const uint side) { measured(side, start, length); }); });
}

// --- [LABELS]

[[kernel]] void region_runs(metal::texture2d<float, metal::access::read> values [[texture(0)]],
    metal::texture2d<uint, metal::access::read> elements [[texture(1)]],
    metal::texture2d<uint, metal::access::write> labels [[texture(2)]],
    metal::texture2d<float, metal::access::read> coverage [[texture(3)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(4)]],
    constant Region_rule& rule [[buffer(0)]],
    device uint* counts [[buffer(2)]]) {
    struct Run {
        Member last;
        uint start;
    };

    const uint row = grid_position().x;
    const Joining joining{values, elements, coverage, charts, rule};
    counts[row] = 0U;
    fold(Steps<relief_side>(values.get_width()), Run{{NAN, 0U, 0U}, region_numbered}, [&](const uint column, const Run run) {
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
    metal::texture2d<uint, metal::access::read> charts [[texture(4)]],
    constant Region_rule& rule [[buffer(0)]]) {
    const uint2 at = grid_position();
    const Joining joining{values, elements, coverage, charts, rule};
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
    metal::texture2d<uint, metal::access::read> charts [[texture(4)]],
    metal::texture2d<float, metal::access::read> positions [[texture(5)]],
    constant Region_rule& rule [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    coherent(device) device Region_piece* pieces [[buffer(3)]],
    coherent(device) device Region_link* links [[buffer(4)]]) {
    const uint2 at = grid_position();
    const int2 extent = int2(texture_extent(values));
    const Joining joining{values, elements, coverage, charts, rule};
    const int2 step = int2(int(at.y + 1U), int(at.y)) & 1;
    const int2 from = (extent - 1) * step + int(at.x) * step.yx;
    const int2 beyond = from + step + ((int(at.y / 2U) + 1) % 3 - 1) * step.yx;
    const int2 turn = int2(beyond >= extent) - int2(beyond < 0);
    const int2 to = beyond - turn * extent;
    const auto number = [&](const int2 texel) { return piece_number(labels, labels.read(uint2(texel)).x); };
    const bool meets = metal::all(from < extent) && (at.y < 2U || rule.diagonal != 0U) && metal::all(turn == 0 || wraps(domain, metal_wrap_mode_code_periodic))
                       && joining.joined(joining.member(uint2(from)), joining.member(uint2(to)));
    const uint slot = at.y * uint(metal::max(extent.x, extent.y)) + at.x;
    unite(pieces, links, slot, {meets ? uint2(number(from), number(to)) : uint2(0U), metal::is_null_texture(positions) ? turn : int2(0)});
}

[[kernel]] void region_continuations(metal::texture2d<float, metal::access::read> values [[texture(0)]],
    metal::texture2d<uint, metal::access::read> elements [[texture(1)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    metal::texture2d<float, metal::access::read> coverage [[texture(3)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(4)]],
    constant Region_rule& rule [[buffer(0)]],
    coherent(device) device Region_piece* pieces [[buffer(3)]],
    coherent(device) device Region_link* links [[buffer(4)]],
    const device packed_ushort2* sites [[buffer(5)]],
    const device imaging_continuation* rows [[buffer(6)]]) {
    const uint2 line = grid_position();
    const uint2 extent = texture_extent(values);
    const imaging_continuation row = rows[line.x];
    const uint2 past(row.at.x, row.at.y);
    const int2 step = int2(uint2(line.y % 3U, line.y / 3U)) - 1;
    const uint2 near = uint2(int2(past) + step);
    const Covered_texels there = Covered_sites{sites, extent}.beyond(row);
    const Joining joining{values, elements, coverage, charts, rule};
    const auto met = [&] {
        const Member own = joining.member(near);
        const auto number = [&](const uint2 texel) { return piece_number(labels, labels.read(texel).x); };
        return own.chart == read_or(charts, past, uint4(0U)).x && joining.goes_on(own, joining.member(there.closest())) ? uint2(number(near), number(there.closest())) : uint2(0U);
    };
    const bool reached = (rule.diagonal != 0U || metal::any(step == 0)) && metal::all(past < extent && near < extent) && there.total() > 0.0F;
    unite(pieces, links, 0U, {reached ? met() : uint2(0U), int2(0)});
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

[[kernel]] void region_measures(metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(4)]],
    metal::texture2d<float, metal::access::read> positions [[texture(5)]],
    constant Relief_domain& domain [[buffer(1)]],
    device Region_piece* pieces [[buffer(3)]],
    const device Region* regions [[buffer(5)]]) {
    const uint row = grid_position().x;
    const uint2 extent = texture_extent(labels);
    const Moment_grid grid = Moment_grid::of(domain, positions);
    const auto closed = [&](const uint2 run, const uint end) {
        const uint number = piece_number(labels, run.x);
        const auto summed = [&] {
            const Region_link region = region_place(pieces, number);
            const Region_plane plane = grid.meshed ? Region_plane::of(positions, charts, regions[region.piece].key) : Region_plane{};
            const auto place = [&](const uint2 at) {
                return grid.meshed ? grid.place(plane, surface_steps(positions, charts, at)) : long3(long2(at) + long2(int2(region.across, region.down)) * long2(extent), 1);
            };
            const auto sums = fold(Steps<relief_side>(end - run.y), metal::array<long, region_sums>{}, [&](const uint step, const metal::array<long, region_sums> held) {
                const long3 at = place(uint2(run.y + step, row));
                const long2 moment = at.z * at.xy;
                const metal::array<long, region_sums> own{{at.z, moment.x, moment.y, moment.x * at.x, moment.x * at.y, moment.y * at.y}};
                return collected<region_sums>([&](const uint index) { return held[index] + own[index]; });
            });
            each(Steps<region_sums>(), [&](const uint index) { return add_wide(pieces[region.piece].sums[index], sums[index]); });
        };
        number != 0U ? summed() : void();
    };
    const uint2 last = fold(Steps<relief_side>(extent.x), uint2(region_numbered, 0U), [&](const uint column, const uint2 run) {
        const uint held = labels.read(uint2(column, row)).x;
        const auto opened = [&] {
            closed(run, column);
            return uint2(held, column);
        };
        return held >= region_continued ? run : opened();
    });
    closed(last, extent.x);
}

[[kernel]] void region_shapes(metal::texture2d<float, metal::access::read> positions [[texture(5)]],
    constant Relief_domain& domain [[buffer(1)]],
    const device uint& found [[buffer(2)]],
    const device Region_piece* pieces [[buffer(3)]],
    device Region* regions [[buffer(5)]]) {
    const uint number = grid_position().x;
    const device Region_piece& piece = pieces[number];
    const auto shaped = [&] {
        const auto sum = [&](const uint index) { return wide_sum(piece.sums[index]); };
        const long weight = sum(0U);
        const long2 sums(sum(1U), sum(2U));
        const long2 middle = sums / weight;
        const float2 share = float2(sums - middle * weight) / float(weight);
        const long3 centered(
            sum(3U) + middle.x * (weight * middle.x - 2 * sums.x), sum(4U) + middle.x * (weight * middle.y - sums.y) - middle.y * sums.x, sum(5U) + middle.y * (weight * middle.y - 2 * sums.y));
        const Moment_grid grid = Moment_grid::of(domain, positions);
        const float2 pitch = grid.pitch;
        const float2 texel_variance = grid.texel_size * grid.texel_size / (12.0F * pitch * pitch);
        const float3 spread = float3(centered) / float(weight) - float3(share.x * share, share.y * share.y) + float3(texel_variance.x, 0.0F, texel_variance.y);
        const float3 covariance = spread * float3(pitch.x * pitch, pitch.y * pitch.y);
        const float drift = metal::dot(float3(centered), float3(share.y * share.y, -2.0F * share.x * share.y, share.x * share.x));
        const float determinant =
            (gram_determinant(centered) / float(weight) - drift) / float(weight) + metal::dot(texel_variance.yx, spread.xz) - texel_variance.x * texel_variance.y;
        const float cell = pitch.x * pitch.y;
        const float least = metal::min(grid.texel_size.x, grid.texel_size.y);
        const float mean = 0.5F * (covariance.x + covariance.z);
        const float2 difference(0.5F * (covariance.x - covariance.z), covariance.y);
        const float reach = metal::length(difference);
        const float longest = mean + reach;
        const float angle = reach > 0.0F ? 0.5F * metal::precise::atan2(difference.y, difference.x) : 0.0F;
        regions[number] = Region{
            packed_float2((float2(middle) + share + (grid.meshed ? 0.0F : 0.5F)) * pitch),
            packed_float2(bearing(angle)),
            packed_float2(metal::sqrt(float2(3.0F * longest, metal::max(3.0F * determinant * cell * cell / longest, 0.25F * least * least)))),
            float(weight) * grid.cell(),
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
    const uint number = piece_number(labels, labels.read(Covered_sites{sites, texture_extent(labels)}.nearest(pixel)).x);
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
    metal::texture2d<uint, metal::access::read> charts [[texture(4)]],
    metal::texture2d<float, metal::access::read> positions [[texture(5)]],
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
    const float2 texel_size(domain.texel_size);
    const auto flat = [&]() -> Surface_location {
        const float2 at = shading::sample_position(pixel) + float2(as_type<int2>(entry.yz) * int2(texture_extent(numbers)));
        return {float3(at * texel_size, 0.0F), float3(texel_size.x, 0.0F, 0.0F), float3(0.0F, texel_size.y, 0.0F)};
    };
    const auto framed = [&](const Surface_location at) -> Frame {
        const Region region = regions[entry.x];
        const float2 offset = at.point.xy - float2(region.centroid);
        const float2 local = offset * rotation(float2(region.axis));
        const float4 draws = normal_draws(int4(int(region.key), 0, 0, 0), stock.seed);
        const float3 cut = float3(rotation(stock.turn * draws.w) * local, 0.0F) + draws.xyz * float3(stock.spread);
        const float3 laid = normal_draws(int4(int(region.key), 1, 0, 0), stock.seed).xyz;
        const float2 lean = stock.tilt * laid.xy;
        const float2 slope(metal::dot(lean, safe_normalize(at.dx.xy)), metal::dot(lean, safe_normalize(at.dy.xy)));
        return {float4(local, local / float2(region.half_extent)), float4(cut, 1.0F), float3(metal::dot(offset, lean) + stock.rise * laid.z, slope)};
    };
    const bool meshed = !metal::is_null_texture(positions);
    const auto placed = [&] { return meshed ? Region_plane::of(positions, charts, entry.w - 1U).laid(surface_steps(positions, charts, pixel)) : flat(); };
    const Frame frame = entry.x != 0U && (!meshed || positions.read(pixel).a != 0.0F) ? framed(placed()) : Frame{};
    write_bound(places, frame.place, pixel);
    write_bound(cuts, frame.cut, pixel);
    write_bound(lifts, float4(frame.lift, 1.0F), pixel);
}
