#include <metal_stdlib>

#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "sites.hxx"
#include "stippling.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint most_levels = 15U;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto split(const float share, const float2 masses) -> float2 {
    const float whole = masses.x + masses.y;
    const float first = whole > 0.0F ? masses.x / whole : 0.5F;
    return share < first ? float2(0.0F, share / first) : float2(1.0F, metal::min((share - first) / metal::max(1.0F - first, FLT_MIN), 1.0F - FLT_EPSILON));
}

inline auto pixel_under(const float2 place, const uint2 extent) -> uint2 { return metal::min(uint2(metal::max(place, 0.0F)), extent - 1U); }

template <typename State, typename Visit, typename Continue>
inline auto gathered(const device uint* const links, const Site_table table, const float2 middle, const float reach, const State start, const Visit visit, const Continue continuing) -> State {
    struct Walk {
        uint bin;
        uint number;
        State value;
    };

    const uint2 first = texel_under((middle - reach) / table.whole, table.texels);
    const uint2 span = texel_under((middle + reach) / table.whole, table.texels) - first + 1U;
    const uint bins = span.x * span.y;
    const uint count = table.texels.x * table.texels.y;
    const auto advanced = [&](const uint, const Walk held) {
        const auto opened = [&] {
            const uint2 cell = first + uint2(held.bin % span.x, held.bin / span.x);
            return Walk{held.bin + 1U, links[count + table.number(cell) - 1U], held.value};
        };
        return held.number != 0U ? Walk{held.bin, links[held.number - 1U], visit(held.number, held.value)} : opened();
    };
    const auto pending = [&](const Walk held) { return (held.number != 0U || held.bin < bins) && continuing(held.value); };
    return fold(Steps<2U * uint(shading_grid_longest_side) * uint(shading_grid_longest_side)>(bins + count), Walk{0U, 0U, start}, advanced, pending).value;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [TOTALS]

[[kernel]] void imaging_stipple_darkness(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], const constant imaging_stipple& stipple [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float4 color = picture.read(at);
    const float tone = metal::saturate(color.a) * (1.0F - metal::saturate(luminance(color, float3(stipple.luminance))));
    output.write(tone > stipple.faint ? float4(metal::powr(tone, stipple.power), tone, 0.0F, 0.0F) : float4(0.0F), at);
}

[[kernel]] void imaging_stipple_total(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> finer [[texture(1)]]) {
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(finer);
    const float sum = fold(Steps<4U>(), 0.0F, [&](const uint index, const float held) {
        const uint2 child = 2U * at + uint2(index % 2U, index / 2U);
        return metal::all(child < extent) ? held + finer.read(child).r : held;
    });
    output.write(float4(sum), at);
}

// --- [SITES]

[[kernel]] void imaging_stipple_start(metal::texture2d<float, metal::access::write> sites [[texture(0)]],
    metal::texture2d<float, metal::access::read> before [[texture(1)]],
    metal::texture2d<float> motion [[texture(2)]],
    metal::array<metal::texture2d<float, metal::access::read>, most_levels> totals [[texture(3)]],
    const constant imaging_stipple& stipple [[buffer(0)]]) {
    struct Descent {
        uint2 cell;
        float2 share;
    };

    const uint2 at = grid_position();
    const uint2 extent = texture_extent(totals[0]);
    const Site_table table{texture_extent(sites), float2(extent)};
    const uint dot = table.number(at) - 1U;
    const auto started = [&] {
        const uint levels = sequence_depth(metal::max(extent.x, extent.y));
        const float2 even = sample_sequence(uint2(0U), 0U, stipple.seed, stipple.dots)(dot).square;
        const float2 share = metal::fract(even + stipple.jitter * unit_draws(int2(at), stipple.seed).xy);
        const float whole = totals[levels].read(uint2(0U)).r;
        const Descent found = fold(Steps<most_levels>(levels), Descent{uint2(0U), share}, [&](const uint step, const Descent held) {
            const uint level = levels - 1U - step;
            const uint2 corner = 2U * held.cell;
            const auto mass = [&](const uint2 offset) {
                const uint2 child = corner + offset;
                return metal::all(child < texture_extent(totals[level])) ? totals[level].read(child).r : 0.0F;
            };
            const float4 masses(mass(uint2(0U)), mass(uint2(1U, 0U)), mass(uint2(0U, 1U)), mass(uint2(1U)));
            const float2 across = split(held.share.x, masses.xy + masses.zw);
            const float2 down = split(held.share.y, across.x > 0.0F ? masses.yw : masses.xz);
            return Descent{corner + uint2(float2(across.x, down.x)), float2(across.y, down.y)};
        });
        return dot < stipple.dots && whole > 0.0F ? float4(float2(found.cell) + found.share, 0.0F, 1.0F) : float4(-1.0F, -1.0F, 0.0F, 0.0F);
    };
    const auto carried = [&] {
        const float4 held = before.read(at);
        const shading_motion_field field = stipple.motion;
        const auto movement = graphics::shading::Motion_reader::over(motion, field, float2(extent));
        const float elapsed = field.span < 0.0F ? -field.span : stipple.interval;
        const graphics::shading::Motion moved = movement(held.xy, elapsed, -elapsed);
        const float2 place = held.xy + moved.offset;
        const bool stays = held.x >= 0.0F && moved.confidence > 0.5F && graphics::shading::inside_extent(place, extent) && !movement.cut(place, -elapsed);
        return stays ? float4(place, held.zw) : started();
    };
    sites.write(metal::is_null_texture(before) ? started() : carried(), at);
}

[[kernel]] void imaging_stipple_claim(
    metal::texture2d<float, metal::access::read> sites [[texture(0)]], metal::texture2d<float, metal::access::read> darkness [[texture(1)]], device metal::atomic_uint* const owners [[buffer(0)]]) {
    const uint2 at = grid_position();
    const Site_table table{texture_extent(sites), float2(texture_extent(darkness))};
    const float2 place = sites.read(at).xy;
    const uint2 pixel = pixel_under(place, texture_extent(darkness));
    static_cast<void>(place.x >= 0.0F ? metal::atomic_fetch_max_explicit(owners + pixel.x + darkness.get_width() * pixel.y, table.number(at), metal::memory_order_relaxed) : 0U);
}

[[kernel]] void imaging_stipple_mask(metal::texture2d<float, metal::access::write> mask [[texture(0)]], const device uint* const owners [[buffer(0)]]) {
    const uint2 at = grid_position();
    mask.write(float4(owners[at.x + mask.get_width() * at.y] != 0U), at);
}

[[kernel]] void imaging_stipple_ground(
    metal::texture2d<uint, metal::access::write> numbers [[texture(0)]], metal::texture2d<float, metal::access::read> nearest [[texture(1)]], const device uint* const owners [[buffer(0)]]) {
    const uint2 at = grid_position();
    const int2 site = labeled_sites(nearest.read(at)).xy;
    numbers.write(uint4(site.x >= 0 ? owners[uint(site.x) + numbers.get_width() * uint(site.y)] : 0U), at);
}

[[kernel]] void imaging_stipple_index(metal::texture2d<float, metal::access::write> axes [[texture(0)]],
    metal::texture2d<float, metal::access::read> sites [[texture(1)]],
    metal::texture2d<float, metal::access::read> darkness [[texture(2)]],
    metal::texture2d<float> form [[texture(3)]],
    device metal::atomic_uint* const links [[buffer(0)]],
    const constant imaging_stipple& stipple [[buffer(1)]]) {
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(darkness);
    const Site_table table{texture_extent(sites), float2(extent)};
    const float2 center = sites.read(at).xy;
    const float2 uv = center / table.whole;
    const uint number = table.number(at);
    const uint head = table.texels.x * table.texels.y + table.number(texel_under(uv, table.texels)) - 1U;
    const uint next = center.x >= 0.0F ? metal::atomic_exchange_explicit(links + head, number, metal::memory_order_relaxed) : 0U;
    metal::atomic_store_explicit(links + number - 1U, next, metal::memory_order_relaxed);
    const Orientation direction = Orientation::of(sampled_or(form, uv, float4(0.0F)).xyz);
    const float tone = darkness.read(pixel_under(center, extent)).g;
    const float change = stipple.stretch_power > 0.0F ? metal::powr(tone, stipple.stretch_power) : tone;
    const float ratio = stipple.dark_stretch > 0.0F ? metal::mix(stipple.stretch, metal::max(1.0F, stipple.dark_stretch), change) : stipple.stretch;
    const float lengthening = metal::sqrt(metal::mix(1.0F, ratio, direction.coherence));
    axes.write(float4(direction.along, lengthening, metal::powr(lengthening, 1.0F - stipple.joining)), at);
}

[[kernel]] void imaging_stipple_cells(metal::texture2d<uint, metal::access::write> numbers [[texture(0)]],
    metal::texture2d<float, metal::access::read> nearest [[texture(1)]],
    metal::texture2d<float, metal::access::read> sites [[texture(2)]],
    metal::texture2d<float, metal::access::read> axes [[texture(3)]],
    metal::texture2d<float, metal::access::read> darkness [[texture(4)]],
    const device uint* const owners [[buffer(0)]],
    const device uint* const links [[buffer(1)]],
    const constant imaging_stipple& stipple [[buffer(2)]]) {
    struct Nearest {
        float distance;
        uint number;
    };

    const uint2 at = grid_position();
    const float2 middle = graphics::shading::sample_position(at);
    const int2 site = labeled_sites(nearest.read(at)).xy;
    const uint first = site.x >= 0 ? owners[uint(site.x) + numbers.get_width() * uint(site.y)] : 0U;
    const Site_table table{texture_extent(sites), float2(texture_extent(numbers))};
    const auto closest = [&] {
        const auto measured = [&](const uint number) {
            const uint2 cell = table.texel(number);
            const float4 axis = axes.read(cell);
            const float2 offset = middle - sites.read(cell).xy;
            return Nearest{metal::length_squared((offset * rotation(axis.xy)) * float2(1.0F / axis.w, axis.w)), number};
        };
        const Nearest start = measured(first);
        const float farthest = metal::powr(metal::sqrt(metal::max(stipple.stretch, stipple.dark_stretch)), 1.0F - stipple.joining);
        const float reach = metal::sqrt(start.distance) * farthest;
        const auto nearer = [&](const uint number, const Nearest held) {
            const Nearest other = measured(number);
            return other.distance < held.distance || (other.distance <= held.distance && number > held.number) ? other : held;
        };
        return gathered(links, table, middle, reach, start, nearer, [](const Nearest) { return true; }).number;
    };
    numbers.write(uint4(first != 0U && darkness.read(at).g > 0.0F ? closest() : first), at);
}

[[kernel]] void imaging_stipple_move(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> sites [[texture(1)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(2)]],
    metal::texture2d<float, metal::access::read> mask [[texture(3)]],
    const device Numbered_sum* const sums [[buffer(0)]],
    const constant imaging_stipple& stipple [[buffer(1)]]) {
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(numbers);
    const Site_table table{texture_extent(sites), float2(extent)};
    const uint number = table.number(at);
    const float4 held = sites.read(at);
    const auto moved = [&] {
        const uint2 pixel = pixel_under(held.xy, extent);
        const float4 total = sums[number - 1U].total();
        const auto displaced = [&] {
            const uint phase = pcg(uint3(at, stipple.seed)).x % 8U;
            return fold(
                Steps<8U>(),
                held.xy,
                [&](const uint step, const float2 place) {
                    const uint ring = (phase + step) % 8U;
                    const int cell = int(ring + ring / 4U);
                    const uint2 next = uint2(int2(pixel) + int2(cell % 3 - 1, cell / 3 - 1));
                    return metal::all(next < extent) && mask.read(next).r < 0.5F ? graphics::shading::sample_position(next) : place;
                },
                [&](const float2 place) { return metal::distance_squared(place, held.xy) <= 0.0F; });
        };
        const auto centered = [&] { return metal::clamp(metal::mix(held.xy, total.xy / total.z, stipple.relaxation), float2(0.5F), float2(extent) - 0.5F); };
        return float4(total.z > 0.0F ? centered() : numbers.read(pixel).x != number ? displaced() : held.xy, total.w, 1.0F);
    };
    output.write(held.x >= 0.0F ? moved() : held, at);
}

// --- [DRAWING]

[[kernel]] void imaging_stipple_marks(metal::texture2d<float, metal::access::write> marks [[texture(0)]],
    metal::texture2d<float, metal::access::read> darkness [[texture(1)]],
    metal::texture2d<float, metal::access::read> sites [[texture(2)]],
    metal::texture2d<float, metal::access::read> axes [[texture(3)]],
    const device Numbered_sum* const sums [[buffer(0)]],
    const constant imaging_stipple& stipple [[buffer(1)]]) {
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(darkness);
    const Site_table table{texture_extent(sites), float2(extent)};
    const float2 limits = table.side() * float2(stipple.least_radius, stipple.greatest_radius);
    const float carried = sums[table.number(at) - 1U].total().w;
    const float tone = darkness.read(pixel_under(sites.read(at).xy, extent)).g;
    const float stated = metal::mix(limits.x, limits.y, metal::sqrt(tone));
    const float radius = metal::clamp(metal::mix(stated, metal::sqrt(carried * M_1_PI_F), stipple.carrying), limits.x, limits.y);
    marks.write(float4(axes.read(at).xyz, carried > 0.0F ? radius : 0.0F), at);
}

[[kernel]] void imaging_stipple_draw(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> sites [[texture(2)]],
    metal::texture2d<float, metal::access::read> marks [[texture(3)]],
    metal::texture2d<float> stamp [[texture(4)]],
    const device uint* const links [[buffer(0)]],
    const constant imaging_stipple& stipple [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float2 middle = graphics::shading::sample_position(at);
    const Site_table table{texture_extent(sites), float2(texture_extent(output))};
    const float radius = table.side() * stipple.greatest_radius;
    const float longest = metal::sqrt(metal::max(stipple.stretch, stipple.dark_stretch));
    const bool disc = metal::is_null_texture(stamp);
    const float reach = disc ? (stipple.dark_stretch > 0.0F ? radius * longest + M_SQRT1_2_F : (radius + 0.5F * longest) * longest) : radius * metal::length(float2(longest, 1.0F / longest));
    const auto covered = [&](const uint number, const float held) {
        const uint2 cell = table.texel(number);
        const float4 mark = marks.read(cell);
        const float2 offset = middle - sites.read(cell).xy;
        const float2 scale(1.0F / mark.z, mark.z);
        const metal::float2x2 axes = rotation(mark.xy);
        const float2 local = (offset * axes) * scale;
        const auto stamped = [&] { return sampled_or(stamp, 0.5F + 0.5F * local / mark.w, float4(0.0F)).r; };
        const auto dotted = [&] {
            const metal::float2x2 turned = metal::transpose(axes);
            return stipple.dark_stretch > 0.0F ? disc_moments(local / mark.w, turned[0] * scale / mark.w, turned[1] * scale / mark.w).covered().value
                                               : metal::saturate((mark.w - metal::length(local)) / mark.z + 0.5F);
        };
        const float2 margin = !disc ? float2(0.0F) : stipple.dark_stretch > 0.0F ? M_SQRT1_2_F * scale : float2(0.5F * mark.z);
        return mark.w > 0.0F && metal::all(metal::abs(local) <= mark.w + margin) ? metal::max(held, disc ? dotted() : stamped()) : held;
    };
    const float coverage = gathered(links, table, middle, reach, 0.0F, covered, [](const float held) { return held < 1.0F; });
    output.write(metal::mix(associated(float4(float3(stipple.paper), stipple.covering)), associated(float4(float3(stipple.ink), stipple.inking)), coverage) * picture.read(at).a, at);
}
