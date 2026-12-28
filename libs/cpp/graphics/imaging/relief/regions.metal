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
constexpr constant float normal_steps = 1024.0F;
constexpr constant uint region_numbered = 1U << 30U;
constexpr constant uint region_linked = 1U << 31U;
constexpr constant uint region_continued = region_linked | region_numbered;
constexpr constant uint region_side = uint(relief_side);

static_assert(region_side * region_side == region_numbered);

// --- [RESOURCES]

constant Relief_domain* constant domain [[buffer(1)]];

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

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

    template <typename Image, typename Texel>
    static auto paired(const Image image, const int2 at, const int2 offset, const Texel absent) -> metal::array<Texel, 2> {
        const auto read = [&] {
            const auto [left, right] = clamped_pair<2, 1>(image, at, offset);
            return metal::array<Texel, 2>{{left, right}};
        };
        return metal::is_null_texture(image) ? metal::array<Texel, 2>{{absent, absent}} : read();
    }

    auto member(const uint2 at, const uint channel) const -> Member {
        return of(values.read(at)[channel], read_or(coverage, at, float4(1.0F)), read_or(elements, at, uint4(0U)), read_or(charts, at, uint4(0U)));
    }

    auto members(const uint2 at, const int2 offset, const uint channel) const -> metal::array<Member, 2> {
        const auto value = paired(values, int2(at), offset, float4(0.0F));
        const auto share = paired(coverage, int2(at), offset, float4(1.0F));
        const auto element = paired(elements, int2(at), offset, uint4(0U));
        const auto chart = paired(charts, int2(at), offset, uint4(0U));
        return collected<2>([&](const uint side) { return of(value[side][channel], share[side], element[side], chart[side]); });
    }
};

struct Region_seat {
    metal::texture2d<float, metal::access::read> positions;
    metal::texture2d<uint, metal::access::read> charts;
    uint2 extent;

    auto meshed() const -> bool { return !metal::is_null_texture(positions); }

    MEANING("Square meters one unit of weight stands for") auto cell() const -> float { return domain->texel_size.x * domain->texel_size.y / (meshed() ? 256.0F : 1.0F); }

    MEANING("Meters from one whole number of a place to the next") auto pitch() const -> float2 {
        constexpr float finest = 6.0F;
        constexpr float free_bits = 27.0F;
        const float halvings = metal::min(finest, free_bits - 2.0F * metal::ceil(metal::log2(float(metal::max(extent.x, extent.y)))));
        return meshed() ? float2(metal::sqrt(domain->texel_size.x * domain->texel_size.y) * metal::exp2(-halvings)) : float2(domain->texel_size);
    }

    auto place(const uint2 texel, const int2 turns = int2(0)) const -> Surface_location {
        const float2 size(domain->texel_size);
        const float2 at = (shading::sample_position(texel) + float2(turns * int2(extent))) * size;
        return meshed() ? surface_steps(positions, charts, texel) : Surface_location{float3(at, 0.0F), float3(size.x, 0.0F, 0.0F), float3(0.0F, size.y, 0.0F), -1.0F};
    }

    auto size(const uint2 texel) const -> float2 {
        const Surface_location at = place(texel);
        const float2 found(metal::length(at.dx), metal::length(at.dy));
        return metal::select(float2(domain->texel_size), found, found > 0.0F);
    }

    auto weight(const Surface_location at) const -> long { return long(metal::clamp(metal::rint(metal::length(metal::cross(at.dx, at.dy)) / cell()), 1.0F, 0x1p20F)); }
};

struct Region_link {
    uint piece MEANING("Piece the link leads to");
    int across MEANING("Tile widths that move this piece beside the other");
    int down;
};

struct Region_piece {
    Region_link region MEANING("Piece that stands for the whole region");
    uint seam MEANING("Number of the link to another piece over a seam, 0 for none");
    uint endless MEANING("Axes along which the piece was found to meet itself");
};

static_assert(sizeof(Region_link) == sizeof(uint) * region_link_words && sizeof(Region_piece) == sizeof(uint) * region_piece_words);

template <uint Count>
struct Moments {
    uint sums[Count][2];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LABELS]

inline auto inside(const Region_rule rule, const Member at) -> bool { return at.value >= rule.low && at.value <= rule.high; }

inline auto goes_on(const Region_rule rule, const Member a, const Member b) -> bool {
    return inside(rule, a) && inside(rule, b) && metal::abs(a.value - b.value) <= rule.step && a.element == b.element;
}

inline auto joined(const Region_rule rule, const Member a, const Member b) -> bool { return goes_on(rule, a, b) && a.chart == b.chart; }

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

template <typename Name, typename Visit>
inline auto each_run(const uint length, const Name name, const Visit visit) -> void {
    fold(Steps<relief_side>(length), uint2(0U, name(0U, region_numbered)), [&](const uint place, const uint2 run) {
        const uint end = place + 1U;
        const uint next = end < length ? name(end, run.y) : run.y;
        const bool ends = end == length || next != run.y;
        ends ? visit(run.y, run.x, end - run.x) : void();
        return ends ? uint2(end, next) : run;
    });
}

template <typename Visit>
inline auto each_piece(const metal::texture2d<uint, metal::access::read> labels, const uint row, const Visit visit) -> void {
    const auto label = [&](const uint column, const uint before) {
        const uint held = labels.read(uint2(column, row)).x;
        return held >= region_continued ? before : held;
    };
    each_run(labels.get_width(), label, [&](const uint held, const uint start, const uint length) {
        const uint number = piece_number(labels, held);
        number != 0U ? visit(number, uint2(start, row), length) : void();
    });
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

// --- [DISTANCES]

MEANING("Number of the chart a texel lies in or past") inline auto chart_of(const metal::texture2d<uint, metal::access::read> charts, const Covered_sites covered) {
    return [=](const uint2 at) -> uint {
        const uint own = read_or(charts, at, uint4(0U)).x;
        return own != 0U || metal::is_null_texture(charts) ? own : charts.read(covered.nearest(at)).x;
    };
}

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

// --- [MOMENTS]

template <uint Count, typename Term>
inline auto add_moments(device uint (&words)[Count][2], const uint2 first, const uint length, const Term term) -> void {
    const auto sums = fold(Steps<relief_side>(length), metal::array<long, Count>{}, [&](const uint step, const metal::array<long, Count> held) {
        const metal::array<long, Count> own = term(uint2(first.x + step, first.y));
        return collected<Count>([&](const uint index) { return held[index] + own[index]; });
    });
    each(Steps<Count>(), [&](const uint index) { return add_wide(words[index], sums[index]); });
}

MEANING("The mean place and the mean normal of a region, set on the surface where that normal meets it, with axes any chart gives alike") inline auto rolled_about(
    const device Moments<region_middle_sums>& middle, const float pitch) -> Region {
    const auto sum = [&](const uint index) { return wide_sum(middle.sums[index]); };
    const long weight = sum(0U);
    const long3 places(sum(1U), sum(2U), sum(3U));
    const long3 normals(sum(4U), sum(5U), sum(6U));
    const long3 whole = places / weight;
    const float3 share = float3(places - whole * weight) / float(weight);
    const long3 leaning = whole * normals;
    const float steps = float(weight) * normal_steps;
    const float rise = (float(sum(7U) - leaning.x - leaning.y - leaning.z) - metal::dot(share, float3(normals))) / (steps + metal::length(float3(normals)));
    const metal::float3x3 frame = shading::basis(float3(normals), float3(1.0F));
    return {.centroid = packed_float3((float3(whole) + share + 0.5F + rise * frame[2]) * pitch), .axis = packed_float3(frame[0]), .across = packed_float3(metal::cross(frame[0], frame[2]))};
}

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
    device uint* edges [[buffer(4)]],
    const device packed_ushort2* sites [[buffer(5)]]) {
    const uint2 at = grid_position();
    const Covered_sites covered{sites, texture_extent(mask)};
    const auto chart = chart_of(charts, covered);
    const auto beside_or_own = [&, own = chart(at)](const uint2 near) { return int2(covered.nearest(chart(near) == own ? near : at)); };
    const auto inset = [&](const int2 offset) {
        const int2 near = texel_index(*domain, int2(at) + offset, texture_extent(mask));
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
    device short* offsets [[buffer(2)]],
    const device packed_ushort2* sites [[buffer(5)]]) {
    const uint2 line = grid_position();
    const uint width = mask.get_width();
    const Covered_sites covered{sites, texture_extent(mask)};
    const auto chart = chart_of(charts, covered);
    each_run(
        width,
        [&](const uint column, const uint) { return chart(uint2(column, line.x)); },
        [&](const uint, const uint start, const uint count) {
            const uint laps = count == width ? imaging_distance_laps(domain->across) : 1U;
            const auto marked = [&](const uint column) { return (mask.read(covered.nearest(uint2(start + column, line.x)))[boundary.channel] >= boundary.level) == (line.y == 0U); };
            site_offsets(count, laps, offsets + 2U * (line.x * width + start) + line.y, 2U, marked);
        });
}

[[kernel]] void boundary_distances(metal::texture2d<float, metal::access::write> output [[texture(1)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(2)]],
    metal::texture2d<float, metal::access::read> positions [[texture(3)]],
    const device short* offsets [[buffer(2)]],
    device packed_ushort2* stack [[buffer(3)]],
    const device uint* edges [[buffer(4)]],
    const device packed_ushort2* sites [[buffer(5)]]) {
    const uint across = grid_position().x;
    const uint2 extent = texture_extent(output);
    const float aspect = metal::precise::divide(domain->texel_size.x, domain->texel_size.y);
    const auto chart = chart_of(charts, {sites, extent});
    const Region_seat seat{positions, charts, extent};
    const auto edge = [&](const int2 texel) {
        const uint2 at = uint2(texel_index(*domain, texel, extent));
        return metal::unpack_snorm10a2_to_float(edges[at.y * extent.x + at.x]);
    };
    const auto closer = [](const float4 a, const float4 b) { return metal::abs(a.x) < metal::abs(b.x) ? a : b; };
    const auto measured = [&](const uint side, const uint start, const uint length) {
        const uint first = start * extent.x + across;
        const uint laps = length == extent.y ? imaging_distance_laps(domain->down) : 1U;
        const Site_column column{offsets + 2U * first + side, stack + first, uint2(2U, 1U) * extent.x, length, laps, aspect * aspect};
        const float sense = side == 0U ? 1.0F : -1.0F;
        column.walk([&](const uint row, const uint held, const uint count) {
            const int2 at = int2(int(across), int(start + row));
            const uint2 pixel(across, start + column.folded(row));
            const float2 size = seat.size(pixel);
            const auto distance = [&](const int2 reach, const float4 stored) { return edge_distance(float2(reach), boundary_reach * stored.z, stored.xy, sense, size); };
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
            column.offset(row) != 0 ? output.write(closest(), pixel) : void();
        });
    };
    each_run(
        extent.y,
        [&](const uint row, const uint) { return chart(uint2(across, row)); },
        [&](const uint, const uint start, const uint length) { each(Steps<2U>(), [&](const uint side) { measured(side, start, length); }); });
}

// --- [LABELS]

[[kernel]] void region_runs(
    const Region_textures seen, metal::texture2d<uint, metal::access::write> labels [[texture(2)]], constant Region_rule& rule [[buffer(0)]], device uint* counts [[buffer(2)]]) {
    struct Run {
        Member last;
        uint start;
    };

    const uint row = grid_position().x;
    counts[row] = 0U;
    fold(Steps<relief_side>(seen.values.get_width()), Run{{NAN, 0U, 0U}, region_numbered}, [&](const uint column, const Run run) {
        const uint2 at(column, row);
        const Member member = seen.member(at, rule.channel);
        const bool continued = joined(rule, run.last, member);
        const uint start = continued ? run.start : inside(rule, member) ? link_to(at) : region_numbered;
        labels.write(uint4(continued ? start | region_continued : start), at);
        return Run{member, start};
    });
}

[[kernel]] void region_joins(const Region_textures seen, metal::texture2d<uint, metal::access::read_write> labels [[texture(2)]], constant Region_rule& rule [[buffer(0)]]) {
    const uint2 at = grid_position();
    const auto own = seen.members(at, int2(-1, 0), rule.channel);
    const auto above = seen.members(at, int2(-1, -1), rule.channel);
    const bool2 open = at > 0U;
    const bool straight = open.y && joined(rule, own[1], above[1]);
    const bool repeated = open.x && joined(rule, own[0], own[1]) && joined(rule, own[0], above[0]) && joined(rule, above[0], above[1]);
    const auto corner = [&](const Member member, const int column) {
        joined(rule, own[1], member) && !(straight && joined(rule, above[1], member)) ? join(labels, at, uint2(int2(at) + int2(column, -1))) : void();
    };
    const auto corners = [&] {
        open.x ? corner(above[0], -1) : void();
        at.x + 1U < seen.values.get_width() ? corner(seen.members(at, int2(0, -1), rule.channel)[1], 1) : void();
    };
    straight && !repeated ? join(labels, at, at - uint2(0U, 1U)) : void();
    rule.diagonal != 0U && open.y ? corners() : void();
}

[[kernel]] void region_continuations(const Region_textures seen,
    metal::texture2d<uint, metal::access::read_write> labels [[texture(2)]],
    constant Region_rule& rule [[buffer(0)]],
    const device packed_ushort2* sites [[buffer(2)]],
    const device imaging_continuation* rows [[buffer(3)]]) {
    const uint2 line = grid_position();
    const uint2 extent = texture_extent(seen.values);
    const imaging_continuation row = rows[line.x];
    const uint2 past(row.at.x, row.at.y);
    const int2 step = int2(uint2(line.y % 3U, line.y / 3U)) - 1;
    const uint2 near = uint2(int2(past) + step);
    const Covered_texels there = Covered_sites{sites, extent}.beyond(row);
    const auto met = [&] {
        const Member own = seen.member(near, rule.channel);
        return own.chart == seen.member(past, rule.channel).chart && goes_on(rule, own, seen.member(there.closest(), rule.channel));
    };
    const bool reached = (rule.diagonal != 0U || metal::any(step == 0)) && metal::all(past < extent && near < extent) && there.total() > 0.0F;
    (reached && met()) ? join(labels, near, there.closest()) : void();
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
        const auto added = [&](const uint row, const uint amount) {
            metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_uint*>(&counts[row]), amount, metal::memory_order_relaxed);
        };
        order < prior ? added(at.y, 1U) : void();
        order < prior&& prior < region_linked ? added(prior / region_side, ~0U) : void();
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
            pieces[next] = Region_piece{{next, 0, 0}, 0U, 0U};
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

[[kernel]] void region_seams(const Region_textures seen,
    metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    metal::texture2d<float, metal::access::read> positions [[texture(5)]],
    constant Region_rule& rule [[buffer(0)]],
    coherent(device) device Region_piece* pieces [[buffer(3)]],
    coherent(device) device Region_link* links [[buffer(4)]]) {
    struct Meeting {
        uint2 pieces;
        int2 turn;
    };

    const uint2 at = grid_position();
    const int2 extent = int2(texture_extent(seen.values));
    const uint slot = at.y * uint(metal::max(extent.x, extent.y)) + at.x;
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
    const bool meets = metal::all(from < extent) && (at.y < 2U || rule.diagonal != 0U) && metal::all(turn == 0 || wraps(*domain, metal_wrap_mode_code_periodic))
                       && joined(rule, seen.member(uint2(from), rule.channel), seen.member(uint2(to), rule.channel));
    fold(
        Steps<region_numbered>(),
        Meeting{meets ? uint2(number(from), number(to)) : uint2(0U), metal::is_null_texture(positions) ? turn : int2(0)},
        [&](const uint, const Meeting held) {
            const uint2 seams(seam(held.pieces.x), seam(held.pieces.y));
            return metal::any(seams != 0U) ? walked(held, seams) : held.pieces.x == held.pieces.y ? closed(held) : linked(held);
        },
        [](const Meeting held) { return metal::all(held.pieces != 0U); });
}

[[kernel]] void region_places(metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(4)]],
    metal::texture2d<float, metal::access::read> positions [[texture(5)]],
    device Region_piece* pieces [[buffer(3)]],
    const device Region_link* links [[buffer(4)]],
    device Region* regions [[buffer(5)]],
    device Moments<region_middle_sums>* middles [[buffer(6)]]) {
    const Region_seat seat{positions, charts, texture_extent(labels)};
    const float pitch = seat.pitch().x;
    const auto word = [](device uint& held) { return reinterpret_cast<device metal::atomic_uint*>(&held); };
    each_piece(labels, grid_position().x, [&](const uint number, const uint2 first, const uint length) {
        const Region_link region = fold(
            Steps<region_numbered>(),
            Region_link{number, 0, 0},
            [&](const uint, const Region_link held) { return crossed(links, pieces[held.piece].seam, held); },
            [&](const Region_link held) { return pieces[held.piece].seam != 0U; });
        const auto placed = [&] {
            pieces[number].region = region;
            metal::atomic_fetch_or_explicit(word(pieces[region.piece].endless), metal::atomic_load_explicit(word(pieces[number].endless), metal::memory_order_relaxed), metal::memory_order_relaxed);
            metal::atomic_fetch_min_explicit(word(regions[region.piece].key), regions[number].key, metal::memory_order_relaxed);
        };
        const auto summed = [&](const uint2 texel) {
            const Surface_location own = seat.place(texel);
            const long weight = seat.weight(own);
            const long3 place = long3(metal::floor(own.point / pitch));
            const long3 normal = long3(metal::rint(own.normal() * (float(weight) * normal_steps)));
            const long3 moment = weight * place;
            const long3 leaning = place * normal;
            return metal::array<long, region_middle_sums>{{weight, moment.x, moment.y, moment.z, normal.x, normal.y, normal.z, leaning.x + leaning.y + leaning.z}};
        };
        (region.piece != number && regions[number].key == as_type<uint>(ushort2(first))) ? placed() : void();
        seat.meshed() ? add_moments(middles[region.piece].sums, first, length, summed) : void();
    });
}

// --- [MEASURES]

[[kernel]] void region_measures(metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(4)]],
    metal::texture2d<float, metal::access::read> positions [[texture(5)]],
    const device Region_piece* pieces [[buffer(3)]],
    const device Moments<region_middle_sums>* middles [[buffer(6)]],
    device Moments<region_spread_sums>* spreads [[buffer(7)]]) {
    const Region_seat seat{positions, charts, texture_extent(labels)};
    const float2 pitch = seat.pitch();
    each_piece(labels, grid_position().x, [&](const uint number, const uint2 first, const uint length) {
        const Region_link region = region_place(pieces, number);
        const Region about = seat.meshed() ? rolled_about(middles[region.piece], pitch.x) : Region{};
        add_moments(spreads[region.piece].sums, first, length, [&](const uint2 texel) {
            const Surface_location own = seat.place(texel, int2(region.across, region.down));
            const long weight = seat.weight(own);
            const long2 place = long2(metal::floor((seat.meshed() ? about.laid(own) : own).point.xy / pitch));
            const long2 moment = weight * place;
            return metal::array<long, region_spread_sums>{{weight, moment.x, moment.y, moment.x * place.x, moment.x * place.y, moment.y * place.y}};
        });
    });
}

[[kernel]] void region_shapes(metal::texture2d<uint, metal::access::read> labels [[texture(2)]],
    metal::texture2d<float, metal::access::read> positions [[texture(5)]],
    const device uint& found [[buffer(2)]],
    const device Region_piece* pieces [[buffer(3)]],
    device Region* regions [[buffer(5)]],
    const device Moments<region_middle_sums>* middles [[buffer(6)]],
    const device Moments<region_spread_sums>* spreads [[buffer(7)]]) {
    const uint number = grid_position().x;
    const Region_seat seat{positions, {}, texture_extent(labels)};
    const auto shaped = [&] {
        const auto sum = [&](const uint index) { return wide_sum(spreads[number].sums[index]); };
        const long weight = sum(0U);
        const long2 sums(sum(1U), sum(2U));
        const long2 middle = sums / weight;
        const float2 share = float2(sums - middle * weight) / float(weight);
        const long3 centered(
            sum(3U) + middle.x * (weight * middle.x - 2 * sums.x), sum(4U) + middle.x * (weight * middle.y - sums.y) - middle.y * sums.x, sum(5U) + middle.y * (weight * middle.y - 2 * sums.y));
        const float2 pitch = seat.pitch();
        const float2 texel(domain->texel_size);
        const float2 texel_variance = (texel * texel / (pitch * pitch) - float(seat.meshed())) / 12.0F;
        const float3 spread = float3(centered) / float(weight) - float3(share.x * share, share.y * share.y) + float3(texel_variance.x, 0.0F, texel_variance.y);
        const float3 covariance = spread * float3(pitch.x * pitch, pitch.y * pitch.y);
        const float drift = metal::dot(float3(centered), float3(share.y * share.y, -2.0F * share.x * share.y, share.x * share.x));
        const float determinant = (gram_determinant(centered) / float(weight) - drift) / float(weight) + metal::dot(texel_variance.yx, spread.xz) - texel_variance.x * texel_variance.y;
        const float2 difference(0.5F * (covariance.x - covariance.z), covariance.y);
        const float longest = 0.5F * (covariance.x + covariance.z) + metal::length(difference);
        const float shortest = metal::max(determinant * metal::powr(pitch.x * pitch.y, 2.0F) / longest, metal::powr(metal::min(texel.x, texel.y), 2.0F) / 12.0F);
        const float2 along = bearing(metal::any(difference != 0.0F) ? 0.5F * metal::precise::atan2(difference.y, difference.x) : 0.0F);
        const Region about = seat.meshed() ? rolled_about(middles[number], pitch.x) : Region{.axis = packed_float3(1.0F, 0.0F, 0.0F), .across = packed_float3(0.0F, 1.0F, 0.0F)};
        const auto lifted = [&](const float2 way) { return float3(about.axis) * way.x + float3(about.across) * way.y; };
        regions[number] = Region{
            packed_float3(float3(about.centroid) + lifted((float2(middle) + share + 0.5F) * pitch)),
            packed_float3(lifted(along)),
            packed_float3(lifted(float2(-along.y, along.x))),
            packed_float2(metal::sqrt(3.0F * float2(longest, shortest))),
            float(weight) * seat.cell(),
            regions[number].key,
            pieces[number].endless
        };
    };
    (number > 0U && number <= found && pieces[number].region.piece == number) ? shaped() : void();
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
    metal::texture2d<float, metal::access::write> indices [[texture(3)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(4)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(5)]],
    metal::texture2d<float, metal::access::read> positions [[texture(6)]],
    const device Region* regions [[buffer(0)]],
    constant Region_stock& stock [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const uint4 entry = numbers.read(pixel);
    const Region_seat seat{positions, charts, texture_extent(numbers)};
    const bool held = regions != nullptr && entry.x != 0U && read_or(positions, pixel, float4(1.0F)).a != 0.0F;
    const Region region = held ? regions[entry.x] : Region{};
    const Surface_location at = held ? region.laid(seat.place(pixel, as_type<int2>(entry.yz))) : Surface_location{};
    const float2 local = at.point.xy;
    const float4 draws = normal_draws(int4(int(region.key), 0, 0, 0), stock.seed);
    const float3 cut = float3(rotation(stock.turn * draws.w) * local, 0.0F) + draws.xyz * float3(stock.spread);
    const float3 laid = normal_draws(int4(int(region.key), 1, 0, 0), stock.seed).xyz;
    const float2 lean = stock.tilt * laid.xy;
    const float3 lift(metal::dot(local, lean) + stock.rise * laid.z, metal::dot(lean, safe_normalize(at.dx.xy)), metal::dot(lean, safe_normalize(at.dy.xy)));
    write_bound(places, float4(local, safe_div(local, float2(region.half_extent))), pixel);
    write_bound(cuts, float(held) * float4(cut, 1.0F), pixel);
    write_bound(lifts, float4(float(held) * lift, 1.0F), pixel);
    write_bound(indices, float4(float(entry.x)), pixel);
}
