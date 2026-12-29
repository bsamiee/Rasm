#include <metal_stdlib>

#include "glyphs.h"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "sites.hxx"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Glyph_parts {
    static constexpr constant uint most = uint(imaging_glyph_areas) * uint(imaging_glyph_areas);
    static constexpr constant uint most_rows = most / 4U;
    uint side;
    float2 shown;

    Glyph_parts(const uint areas, const float aspect)
        : side(metal::clamp(areas, 1U, uint(imaging_glyph_areas))), shown(float2(aspect, 1.0F) / metal::max(aspect, 1.0F)) {}

    auto count() const -> uint { return side * side; }

    auto rows() const -> uint { return (count() + 3U) / 4U; }

    auto held(const uint row) const -> float4 { return float4(4U * row + uint4(0U, 1U, 2U, 3U) < count()); }

    auto middle(const uint part) const -> float2 { return (float2(uint2(part % side, part / side)) + 0.5F) / float(side) - 0.5F; }

    auto turned(const uint part, const float2 heading) const -> float2 { return rotation(heading) * (shown * middle(part)) / shown; }

    auto ink(const metal::texture2d<float, metal::access::read> shapes, const uint glyph) const -> float {
        return fold(Steps<most_rows>(rows()), 0.0F, [&](const uint row, const float held) { return held + metal::dot(shapes.read(uint2(glyph, row)), float4(1.0F)); }) / float(count());
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto whole_extent(constant imaging_glyph_page& page) -> float2 { return float2(uint2(page.whole.x, page.whole.y)); }

inline auto sheet_tile(const metal::texture2d<float, metal::access::read> sheet, const uint side, const uint glyph) -> uint2 {
    const uint tiles = metal::max(sheet.get_width() / side, 1U);
    return uint2(glyph % tiles, glyph / tiles);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [CHARACTERS]

[[kernel]] void imaging_glyph_shapes(
    metal::texture2d<float, metal::access::write> shapes [[texture(0)]], metal::texture2d<float, metal::access::read> sheet [[texture(1)]], constant imaging_glyph_page& page [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Glyph_parts parts(page.areas, page.aspect);
    const uint2 corner = page.side * sheet_tile(sheet, page.side, position.x);
    const float2 span = float(page.side) * parts.shown / float(parts.side);
    const auto ink = [&](const int lane) {
        const uint part = 4U * position.y + uint(lane);
        const float2 center = float2(corner) + float(page.side) * (0.5F + parts.shown * parts.middle(part));
        return part < parts.count() ? area_average(sheet, center, span).a : 0.0F;
    };
    shapes.write(lanes_of<4, float>(ink), position);
}

[[kernel]] void imaging_glyph_ranks(
    metal::texture2d<float, metal::access::write> tones [[texture(0)]], metal::texture2d<float, metal::access::read> shapes [[texture(1)]], constant imaging_glyph_page& page [[buffer(0)]]) {
    const uint glyph = grid_position().x;
    const Glyph_parts parts(page.areas, page.aspect);
    const float own = parts.ink(shapes, glyph);
    const uint rank = fold(Steps<shading_grid_longest_side>(page.count), 0U, [&](const uint other, const uint held) {
        const float beside = parts.ink(shapes, other);
        return held + uint(beside < own || (beside == own && other < glyph));
    });
    tones.write(float4(own, float(glyph), 0.0F, 0.0F), uint2(rank, 0U));
}

// --- [READING_ORDER]

[[kernel]] void imaging_glyph_links(metal::texture2d<uint, metal::access::write> anchors [[texture(0)]],
    device scheduling_list_rank* const starts [[buffer(0)]],
    metal::texture2d<uint, metal::access::read> cells [[texture(1)]],
    metal::texture2d<uint, metal::access::read> owners [[texture(2)]],
    metal::texture2d<float, metal::access::read> lines [[texture(3)]],
    metal::texture2d<uint, metal::access::read> last [[texture(4)]],
    metal::texture2d<float> motion [[texture(5)]],
    constant imaging_glyph_page& page [[buffer(1)]],
    constant Site_ground& stated [[buffer(2)]]) {
    const uint2 position = grid_position();
    const Site_ground ground = stated;
    const Site_table table{texture_extent(cells), whole_extent(page)};
    const Contours contours = Contours::over(lines, table.whole);
    const Laid_site own = table.read(cells, position);
    const uint number = table.number(position);
    const auto beside = [&](const uint from, const float way) {
        const Laid_site site = table.read(cells, from);
        const uint met = clamped(owners, ground.cell(site.middle + 2.0F * way * site.half_extent.x * site.along)).x;
        const auto joined = [&] {
            const Laid_site other = table.read(cells, met);
            const float2 hand = bearing(page.course.hand);
            const float2 local = site.framed(other.middle - site.middle);
            const bool overturned = metal::dot(hand, site.along) < 0.0F && (wedge(hand, site.along) < 0.0F) != (wedge(hand, other.along) < 0.0F);
            const bool follows = way * local.x > site.half_extent.x && metal::abs(local.y) < site.half_extent.y && metal::dot(site.along, other.along) > 0.5F;
            return follows && !overturned && !contours.part(site.middle, other.middle);
        };
        return met != 0U && met != from && joined() ? met : 0U;
    };
    const auto kept = [&](const Laid_site site, const uint2 texel) {
        constexpr int reach = 2;
        constexpr uint side = 2U * uint(reach) + 1U;
        const shading_motion_field field = page.course.motion;
        const float seconds = field.span < 0.0F ? field.span : -page.course.interval;
        const float2 moved = graphics::shading::Motion_reader::over(motion, field, table.whole)(site.middle, seconds).offset;
        const int2 home = int2(texel) + int2(metal::rint(moved * float2(table.texels) / table.whole));
        const auto same = [&](const uint index, const uint) {
            const uint2 held = clamped(last, home + int2(uint2(index % side, index / side)) - reach).xy;
            return held.y == site.key ? held.x : 0U;
        };
        return fold(Steps<side * side>(), 0U, same, [](const uint found) { return found == 0U; });
    };
    const auto linked = [&] {
        const bool first = metal::is_null_texture(last);
        const uint place = first ? 0U : kept(own, position);
        const uint before = place == 0U ? beside(number, -1.0F) : 0U;
        const uint after = place == 0U && !first ? beside(number, 1.0F) : 0U;
        const bool goes_on = before != 0U && beside(before, 1.0F) == number;
        const bool leads_on = after != 0U && beside(after, -1.0F) == number;
        return uint4(goes_on ? before - 1U : ~0U, number - 1U, place, leads_on ? kept(table.read(cells, after), table.texel(after)) : 0U);
    };
    const uint4 link = own.laid() ? linked() : uint4(~0U, ~0U, 0U, 0U);
    starts[number - 1U] = scheduling_list_rank::from(link.y, link.x);
    anchors.write(link.zwxy, position);
}

[[kernel]] void imaging_glyph_heads(metal::texture2d<uint, metal::access::read> anchors [[texture(0)]],
    device uint* const heads [[buffer(0)]],
    const device scheduling_list_rank* const ranks [[buffer(1)]],
    constant imaging_glyph_page& page [[buffer(2)]]) {
    const uint2 position = grid_position();
    const Site_table table{texture_extent(anchors), float2(1.0F)};
    const scheduling_list_rank own = ranks[table.index(position)];
    const uint after = anchors.read(position).y;
    const uint letters = metal::max(page.letters, 1U);
    const uint back = own.away + 1U;
    const uint start = own.start();
    const bool leads = start != ~0U && after != 0U && anchors.read(table.texel(start + 1U)).x == 0U;
    static_cast<void>(leads ? (heads[start] = after > back ? after - back : letters - (back - after) % letters) : 0U);
}

[[kernel]] void imaging_glyph_lengths(metal::texture2d<uint, metal::access::read> anchors [[texture(0)]],
    metal::texture2d<uint, metal::access::read> last [[texture(1)]],
    device metal::atomic_uint* const lengths [[buffer(0)]],
    const device scheduling_list_rank* const ranks [[buffer(1)]],
    const device uint* const heads [[buffer(2)]]) {
    const uint2 position = grid_position();
    const Site_table table{texture_extent(anchors), float2(1.0F)};
    const scheduling_list_rank own = ranks[table.index(position)];
    const uint start = own.start();
    const bool unplaced = start != ~0U && anchors.read(table.texel(start + 1U)).x == 0U && heads[start] == 0U;
    static_cast<void>(unplaced ? metal::atomic_fetch_add_explicit(lengths + start + 1U, 1U, metal::memory_order_relaxed) : 0U);
    static_cast<void>(metal::is_null_texture(last) ? 0U : metal::atomic_fetch_max_explicit(lengths, last.read(position).x, metal::memory_order_relaxed));
}

[[kernel]] void imaging_glyph_places(metal::texture2d<uint, metal::access::write> places [[texture(0)]],
    metal::texture2d<uint, metal::access::read> anchors [[texture(1)]],
    metal::texture2d<uint, metal::access::read> cells [[texture(2)]],
    const device scheduling_list_rank* const ranks [[buffer(0)]],
    const device uint* const starts [[buffer(1)]],
    const device uint* const heads [[buffer(2)]]) {
    const uint2 position = grid_position();
    const Site_table table{texture_extent(anchors), float2(1.0F)};
    const scheduling_list_rank own = ranks[table.index(position)];
    const uint start = own.start();
    const auto placed = [&] {
        const uint anchor = anchors.read(table.texel(start + 1U)).x;
        const uint stated = anchor != 0U ? anchor : heads[start];
        return uint4(own.away + (stated != 0U ? stated : starts[start + 1U] + 1U), table.read(cells, position).key, 0U, 0U);
    };
    places.write(start != ~0U ? placed() : uint4(0U), position);
}

// --- [PAGE]

[[kernel]] void imaging_glyph_choices(metal::texture2d<float, metal::access::write> choices [[texture(0)]],
    metal::texture2d<float, metal::access::write> inks [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    metal::texture2d<float, metal::access::read> shapes [[texture(3)]],
    metal::texture2d<float, metal::access::read> tones [[texture(4)]],
    metal::texture2d<uint, metal::access::read> cells [[texture(5)]],
    metal::texture2d<float, metal::access::read> letters [[texture(6)]],
    metal::texture2d<uint, metal::access::read> places [[texture(7)]],
    constant imaging_glyph_page& page [[buffer(0)]]) {
    struct Match {
        float cost;
        uint glyph;
    };

    const uint2 cell = grid_position();
    const Glyph_parts parts(page.areas, page.aspect);
    const float3 luminance(page.luminance);
    const float3 text(page.text);
    const uint field = seeded(page.seed);
    const bool gridded = metal::is_null_texture(cells);
    const Site_table table{texture_extent(choices), whole_extent(page)};
    const Glyph_grid grid{table.whole, table.texels, rotation(page.course.hand + page.rows.turn), page.rows.stagger};
    const Laid_site own = gridded ? Laid_site{} : table.read(cells, cell);
    const int4 key = gridded ? int4(int2(cell), 0, 0) : int4(int(own.key), 0, 0, 1);
    const float4 gray = unit_draws(key, branch(field, 0U));
    const uint characters = page.count / metal::max(page.weights, 1U);
    const bool reads = !metal::is_null_texture(letters);
    const auto lettered = [&] {
        const uint place = metal::is_null_texture(places) ? table.number(cell) : places.read(cell).x;
        const float value = place != 0U ? table_entry(letters, (place - 1U) % metal::max(page.letters, 1U)).r : float(characters);
        return value >= 0.0F && value < float(characters) ? uint(value) : characters;
    };
    const uint letter = reads ? lettered() : 0U;
    const bool stands = (gridded || own.laid()) && letter < characters;

    // --- [DIRECTION]

    const float2 rate = float2(texture_extent(picture)) / table.whole;
    const auto light = [&](const float4 color) __attribute__((always_inline)) { return metal::dot(luminance, unpremultiply(color).rgb); };
    const bool aligned = page.course.hand + page.rows.turn == 0.0F && page.rows.stagger == 0.0F;
    const auto placed = [&](const float2 offset) {
        return !gridded  ? rate * (own.middle + own.turned(2.0F * own.half_extent * offset))
               : aligned ? float(parts.side) * (graphics::shading::sample_position(cell) + offset)
                         : rate * (grid.center(float2(cell)) + grid.axes * (grid.pitch() * offset));
    };
    const float2 footprint = gridded ? float2(1.0F) : metal::max(2.0F * rate * own.half_extent / float(parts.side), 1.0F);
    const auto seen = [&](const float2 offset) { return area_average(picture, placed(offset), footprint); };
    const auto turned = [&] {
        const float2 gradient = central_difference([&](const float2 offset) { return light(seen(offset)); }, float2(0.0F), parts.side > 1U ? 0.5F : 1.0F);
        const float2 course = float2(gradient.y, -gradient.x);
        const float2 tangent = course.x < 0.0F ? -course : course;
        return metal::any(gradient != 0.0F) ? bearing(page.follow * metal::precise::atan2(tangent.y, tangent.x)) : float2(1.0F, 0.0F);
    };
    const float2 heading = page.follow > 0.0F ? turned() : float2(1.0F, 0.0F);

    // --- [TONE]

    const float beneath = metal::mix(0.5F, metal::dot(luminance, float3(page.paper)), page.covering);
    const bool darkens = page.coloring == imaging_glyph_coloring_text && metal::dot(luminance, text) < beneath;
    const auto toned = [&](const float level) { return darkens ? 1.0F - metal::saturate(level) : metal::saturate(level); };
    metal::array<float4, Glyph_parts::most_rows> forms{};
    const auto shape = [&](const uint part, const float4 color) {
        forms[part / 4U][part % 4U] = toned(light(color));
        return uint(color.a > 0.0F) << part;
    };
    const bool shaping = page.shaping > 0.0F;
    uint covered = 0U;
    const float4 sum = fold(Steps<Glyph_parts::most>(parts.count()), float4(0.0F), [&](const uint part, const float4 held) {
        const float4 color = seen(parts.turned(part, heading));
        covered |= shaping ? shape(part, color) : 0U;
        return held + color;
    });
    const float3 mean = safe_div(float3(sum.rgb), float3(sum.a));
    const float tone = toned(metal::dot(luminance, mean));
    const float level = metal::saturate(tone + page.jitter * (gray.x - 0.5F));
    const auto ranked = [&](const uint index) { return tones.read(uint2(index, 0U)).xy; };
    const float least = ranked(0U).x;
    const float range = ranked(page.count - 1U).x - least;
    const float even = ranked(metal::min(uint(level * float(page.count)), page.count - 1U)).x;
    const float wanted = metal::mix(least + level * range, even, page.evenness);

    // --- [CHOICE]

    const float relief = metal::sqrt(fold(Steps<Glyph_parts::most_rows>(shaping ? parts.rows() : 0U), 0.0F, [&](const uint row, const float held) {
        const uint4 mask = uint4(1U, 2U, 4U, 8U) << (4U * row);
        forms[row] = metal::select(float4(0.0F), forms[row] - tone, (covered & mask) != 0U);
        return held + metal::length_squared(forms[row]);
    }));
    const auto unlike = [&](const uint glyph, const float ink) {
        const float2 products = fold(Steps<Glyph_parts::most_rows>(parts.rows()), float2(0.0F), [&](const uint row, const float2 held) {
            const float4 form = parts.held(row) * (shapes.read(uint2(glyph, row)) - ink);
            return held + float2(metal::dot(form, forms[row]), metal::length_squared(form));
        });
        return (relief - safe_div(products.x, metal::sqrt(products.y))) / float(parts.side);
    };
    const auto error = [&](const float ink) {
        const float missed = safe_div(ink - wanted, range);
        return missed * missed;
    };
    const auto closest = [&] {
        const uint above = partition_point(0U, page.count - 1U, [&](const uint index) { return ranked(index).x < wanted; });
        const float best = metal::min(error(ranked(above).x), error(ranked(metal::max(above, 1U) - 1U).x));
        const uint first = partition_point(0U, above, [&](const uint index) { return error(ranked(index).x) > best; });
        return uint(ranked(first).y);
    };
    const auto compared = [&] {
        return fold(Steps<shading_grid_longest_side>(reads ? page.count / characters : page.count), Match{INFINITY, 0U}, [&](const uint index, const Match held) {
            const uint candidate = letter + index * characters;
            const float2 next = reads ? float2(parts.ink(shapes, candidate), float(candidate)) : ranked(index);
            const float toneless = error(next.x);
            const float cost = relief > 0.0F && toneless < held.cost ? toneless + page.shaping * unlike(uint(next.y), next.x) : toneless;
            return cost < held.cost ? Match{cost, uint(next.y)} : held;
        }).glyph;
    };
    const uint best = !stands ? 0U : reads || relief > 0.0F ? compared() : closest();

    // --- [INK]

    const auto colored = [&]() -> float3 {
        switch (page.coloring) {
        case imaging_glyph_coloring_input:
            return mean;
        case imaging_glyph_coloring_text:
            return text;
        case imaging_glyph_coloring_per_cell:
            return metal::mix(float3(gray.y), unit_draws(key, branch(field, 1U)).xyz, page.saturation);
        }
    };
    choices.write(float4(float(best), heading, float(stands)), cell);
    inks.write(float4(colored(), page.inking), cell);
}

[[kernel]] void imaging_glyph_tiles(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> sheet [[texture(2)]],
    metal::texture2d<float, metal::access::read> choices [[texture(3)]],
    metal::texture2d<float, metal::access::read> inks [[texture(4)]],
    metal::texture2d<uint, metal::access::read> cells [[texture(5)]],
    metal::texture2d<uint, metal::access::read> owners [[texture(6)]],
    metal::texture2d<float, metal::access::read> contours [[texture(7)]],
    constant imaging_glyph_page& page [[buffer(0)]],
    constant Site_ground& stated [[buffer(1)]]) {
    struct Standing {
        uint2 cell;
        float2 within;
        float pitch;
        bool covered;
    };

    const uint2 position = grid_position();
    const uint2 pixels(page.whole.x, page.whole.y);
    const uint2 place = position + uint2(page.origin.x, page.origin.y);
    const float2 point = graphics::shading::sample_position(place);
    const float4 source = picture.read(position);
    const auto gridded = [&] {
        const uint2 count = texture_extent(choices);
        const Glyph_grid grid{float2(pixels), count, rotation(page.course.hand + page.rows.turn), page.rows.stagger};
        const auto turned = [&] {
            const float2 cell = grid.cell(point);
            const float pitch = metal::max(grid.pitch().x, grid.pitch().y);
            return Standing{uint2(metal::clamp(cell, float2(0.0F), float2(count - 1U))), (point - grid.center(cell)) * grid.axes / pitch, pitch, grid.covers(cell)};
        };
        const auto straight = [&] {
            const uint2 center = (2U * place + 1U) * count;
            const float2 size = float2(pixels) / float2(count);
            const float pitch = metal::max(size.x, size.y);
            return Standing{center / (2U * pixels), (float2(center % (2U * pixels)) / float2(2U * pixels) - 0.5F) * size / pitch, pitch, true};
        };
        return page.course.hand + page.rows.turn == 0.0F && page.rows.stagger == 0.0F ? straight() : turned();
    };
    const auto lined = [&] {
        const Site_ground ground = stated;
        const Site_table table{texture_extent(cells), float2(pixels)};
        const uint number = table.nearest(cells, Contours::over(contours, table.whole), ground, point, [&](const uint2 at) { return owners.read(at).x; });
        const auto met = [&] {
            const Laid_site own = table.read(cells, number);
            const float2 offset = point - own.middle;
            const float pitch = 2.0F * metal::max(own.half_extent.x, own.half_extent.y);
            return Standing{table.texel(number), own.framed(offset) / pitch, pitch, own.apart(offset) <= 1.0F};
        };
        return number != 0U ? met() : Standing{uint2(0U), float2(0.0F), 1.0F, false};
    };
    const auto printed = [&] {
        const Standing own = metal::is_null_texture(cells) ? gridded() : lined();
        const float4 choice = choices.read(own.cell);
        const uint2 glyph = sheet_tile(sheet, page.side, uint(choice.x));
        const metal::float2x2 frame = metal::transpose(rotation(choice.yz));
        const float side = float(page.side);
        const float2 local = (frame * own.within + 0.5F) * side;
        const auto cover = [&](const float2 tap) { return metal::all(tap >= 0.0F && tap < side) ? bilinear(sheet, side * float2(glyph) + metal::clamp(tap, 0.5F, side - 0.5F)).a : 0.0F; };
        const float stretch = side / own.pitch;
        const auto filtered = [&] {
            const float separation = metal::saturate(stretch - 1.0F) * stretch / (2.0F * metal::sqrt(3.0F));
            const float2 across = frame[0] * separation;
            const float2 down = frame[1] * separation;
            return 0.25F * (cover(local - across - down) + cover(local + across - down) + cover(local - across + down) + cover(local + across + down));
        };
        const float4 ink = inks.read(own.cell);
        const float3 beneath = metal::mix(unpremultiply(source).rgb, float3(page.paper), page.covering);
        const float covered = own.covered && choice.w > 0.0F ? ink.a * (stretch > 1.0F ? filtered() : cover(local)) : 0.0F;
        return associated(float4(metal::mix(beneath, ink.rgb, covered), source.a));
    };
    output.write(source.a > 0.0F ? printed() : source, position);
}
