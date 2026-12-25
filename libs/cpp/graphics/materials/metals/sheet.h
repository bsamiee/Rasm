#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_section_corners = 12, material_mesh_directions = 2, material_dent_causes = 2, material_most_sides = 12, material_most_bars = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_corner {
    float place PARAMETER(parameter_unit_one, -1024.0F, 1024.0F, "Place across the run of the point where its 2 flats would meet");
    float height PARAMETER(parameter_unit_one, -1024.0F, 1024.0F, "Height of that point");
    float radius PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Radius it is bent to, 0 for a sharp one");
} material_corner;

typedef struct material_section {
    material_corner corners MEANING("Corners from side to side, over the size the section is formed at, ending before the first that stands no farther across than the last")[material_section_corners];
    uint32_t count PARAMETER(parameter_unit_one, 0, material_section_corners, "Corners in use, fewer than 2 on both sides together leaving the sheet flat");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 to repeat them on the other side of place 0, a corner at 0 staying one");
#ifdef __METAL_VERSION__
    auto operator()(const Dual<2> across, const float size, const float repeat = 0.0F) const -> struct Section_sample;
#endif
} material_section;

typedef struct material_fasteners {
    material_section head MEANING("Section of the head, its washer and the sheet it dishes from the middle out, over the radius");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the washer, 0 for a sheet held by hidden clips") USUAL(0.005F, 0.015F);
    float spacing PARAMETER(parameter_unit_meter, 0.01F, 10.0F, "Distance between supports along the ribs") USUAL(0.6F, 1.8F);
    float stride PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Ribs from one fastener to the next");
    float place PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place of a fastener between the start of a rib and the next");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a fastener from its line") USUAL(0.001F, 0.008F);
} material_fasteners;

typedef struct ROLE(finish, 1.0F) material_profile {
    material_section section MEANING("Section of one rib in meters");
    material_fasteners fasteners;
    float sheet_length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length a sheet covers along its ribs, 0 for one without end laps") USUAL(1.0F, 12.0F);
    float sheet_width PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width a sheet covers, 0 for no sheet") USUAL(0.3F, 1.2F);
    float end_lap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Overlap at the end of a sheet") USUAL(0.0F, 0.3F);
    float side_lap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Overlap at the side of a sheet, 0 for a side folded into a seam") USUAL(0.0F, 0.1F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from one rib to the next, 0 leaving the sheet flat") USUAL(0.02F, 0.6F);
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the sheet, the step at a lap") USUAL(0.0004F, 0.0015F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the ribs from upright");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of a side of a sheet from its place") USUAL(0.0F, 0.003F);
    float canning PARAMETER(parameter_unit_one, 0.0F, 0.05F, "Rise of a buckle over the width of the flat it stands in") USUAL(0.0F, 0.01F);
    float buckle PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Length of a buckle over twice that width, 0 for none") USUAL(0.5F, 2.0F);
    float coil PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the coil sheets are cut from") USUAL(0.0F, 10.0F);
    uint32_t seed MEANING("Draw of the sheets");
    STAGE
} material_profile;

typedef struct ROLE(finish, 0.2F) material_stamping {
    material_section section MEANING("Section across an outline, outside at its right, over the gauge");
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Size that section is formed at: height of a lug or thickness of the sheet cut through, 0 for a plain sheet") USUAL(0.0005F, 0.006F);
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between shapes along a row and between rows") USUAL(0.002F, 0.06F);
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length and width of a shape") USUAL(0.001F, 0.05F);
    float corner PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius of its corners");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its width lost toward the ends, 0 keeping the sides straight and 1 drawing both ends to a point");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row over the one before, in shapes");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the rows");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of a shape against its row");
    packed_float2 alternate PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Further turn of each shape over the one before in its row, and of each row over the one before");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between bars of one group");
    float open PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet removed inside a shape, 0 raising it and 1 cutting it through");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of a shape from its place") USUAL(0.0F, 0.0002F);
    float worn PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Most that traffic took off the crests") USUAL(0.0F, 0.0005F);
    float traffic PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between a path walked and one left alone, 0 for none") USUAL(0.2F, 2.0F);
    uint32_t sides PARAMETER(parameter_unit_one, 0, material_most_sides, "Sides of a shape before its corners are rounded, fewer than 3 for a round or a slot");
    uint32_t bars PARAMETER(parameter_unit_one, 0, material_most_bars, "Bars side by side in one group, up to 1 for shapes that stand alone");
    uint32_t seed MEANING("Draw of the shapes");
    STAGE
} material_stamping;

typedef struct material_mesh_direction {
    material_section section MEANING("Section across a strand over its width");
    material_section path MEANING("Course of a strand along one wavelength, its place and its bend both over that wavelength, flat for a straight strand");
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a strand, 0 for no strands this way") USUAL(0.0002F, 0.01F);
    float pitch PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between strands") USUAL(0.001F, 0.06F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the strands");
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance along a strand after which it bends the same way, 0 for a straight one") USUAL(0.002F, 0.12F);
    float advance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance each strand is shifted over the one before");
    float sway PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Share of that bend it takes aside in the sheet, where metal was slit and drawn");
    float crimp PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Share it takes out of the sheet, over a crossing strand or up a twisted bond");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a strand from its place") USUAL(0.0F, 0.0005F);
} material_mesh_direction;

typedef struct ROLE(substance, 0.1F) material_mesh {
    material_mesh_direction directions[material_mesh_directions];
    float coil PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the wire strands are cut from, 0 for strands of one sheet") USUAL(0.0F, 10.0F);
    uint32_t seed MEANING("Draw of the strands");
    STAGE
} material_mesh;

typedef struct ROLE(wear, 0.5F) material_dents {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area under dents, 0 for none") USUAL(0.0F, 0.05F);
    float size PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Diameter of the largest dent") USUAL(0.01F, 0.15F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Smallest dent over the largest");
    float depth PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Deepest a dent sinks over its diameter") USUAL(0.005F, 0.08F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth that differs from dent to dent");
    uint32_t seed MEANING("Draw of the blows");
    STAGE
} material_dents;

typedef struct material_heat_tint {
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Oxide grown where the sheet was hottest, 0 for a weld brushed clean") USUAL(0.02F, 0.15F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance from the bead over which the oxide thins by 2.72") USUAL(0.002F, 0.01F);
    float shield PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Half the width the gas kept bright, 0 for none") USUAL(0.0F, 0.01F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of the oxide") USUAL(2.0F, 2.8F);
} material_heat_tint;

typedef struct material_spatter {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area under drops beside the bead, 0 for none") USUAL(0.0F, 0.02F);
    float size PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Diameter of the largest drop") USUAL(0.0005F, 0.004F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Smallest drop over the largest");
    float height PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Height of a drop over its radius, 1 for half a ball");
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance from the bead over which drops thin out by 2.72") USUAL(0.01F, 0.05F);
} material_spatter;

typedef struct ROLE(finish, 0.1F) material_weld {
    material_section crown MEANING("Section across the bead over its width, dipping beside it where the toes are undercut");
    material_section ripple MEANING("Section of one ripple along the bead over the distance between ripples");
    material_heat_tint tint;
    material_spatter spatter;
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width of the bead, 0 for no weld") USUAL(0.002F, 0.02F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between beads, 0 for one") USUAL(0.0F, 3.0F);
    float origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance of the first bead from the origin");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of travel");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean distance between ripples, 0 for a smooth bead") USUAL(0.0005F, 0.005F);
    float hand PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Unevenness of the hand in the spacing and height of ripples, 0 for a machine");
    float bow PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Distance the sides of a ripple trail its middle over half the width") USUAL(0.4F, 1.2F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Farthest the bead strays from its line") USUAL(0.0F, 0.002F);
    float swelling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of the width") USUAL(0.0F, 0.4F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance over which the bead strays and swells, 0 for one that runs true") USUAL(0.02F, 0.3F);
    float stop PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length laid before the arc breaks off and leaves a crater, 0 for a bead without a stop") USUAL(0.05F, 0.4F);
    uint32_t seed MEANING("Draw of the beads");
#ifdef __METAL_VERSION__
    auto laid(const Surface_state held, const Dual<2> plate) const -> Surface_state;
#endif
    STAGE
} material_weld;

typedef struct ROLE(substance, 1.0F) material_sheet_metal {
    material_profile profile;
    material_stamping stamping MEANING("Shapes pressed or cut before the ribs were rolled");
    material_mesh mesh;
    material_dents dents[material_dent_causes];
    material_weld weld;
    STAGE
} material_sheet_metal;

static_assert(sizeof(material_section) == 152U && alignof(material_section) == 4U);

#ifdef __METAL_VERSION__

#include "finishes.h"
#include "../../shading/strewing.h"

struct Section_sample {
    Dual<2> height;
    float girth;
    float stretch;
    float place;
    float flat;
    float power;
};

struct Repeated_guide {
    Strand_guide guide;
    float2 count;

    auto key(const float2 cell, const int stream, const uint field) const -> uint4 {
        return hashed(int4(int2(metal::select(cell, cell - count * metal::floor(cell / metal::max(count, 1.0F)), count > 0.0F)), stream, 0), field);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELIEF]

static inline auto hidden(const float lost) -> Dual<2> { return {0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, lost}; }

static inline auto hidden(const Surface_location at, const float power) -> Dual<2> { return hidden(0.5F * power * (metal::length_squared(at.dx) + metal::length_squared(at.dy))); }

static inline auto worked(const Surface_state held, const Tooled_relief relief) -> Surface_state { return held.raised(relief.height + hidden(relief.spread.x + relief.spread.y)); }

// --- [PLACES]

static inline auto repeated_guide(const Surface_location at, const float angle, const float2 module, const float2 period, const float2 multiple = float2(1.0F)) -> Repeated_guide {
    const Strand_guide guide = straight_guide(at, angle);
    const float2 heading = metal::abs(bearing(angle));
    const float2 span = metal::min(heading.x, heading.y) * metal::max(period.x, period.y) < at.footprint() ? float2(metal::dot(heading, period), metal::dot(heading.yx, period)) : float2(0.0F);
    const float2 count = metal::select(float2(0.0F), metal::max(metal::rint(safe_div(span, module * multiple)), 1.0F) * multiple, span > 0.0F && module > 0.0F);
    const float2 scale = metal::select(float2(1.0F), count * module / metal::max(span, FLT_MIN), count > 0.0F);
    return {{guide.along * scale.x, guide.across * scale.y, false}, count};
}

// --- [SECTIONS]

inline auto material_section::operator()(const Dual<2> across, const float size, const float repeat) const -> Section_sample {
    constexpr float finest = 256.0F * FLT_EPSILON;

    struct Bend {
        float2 entry;
        float2 exit;
        float2 sines;
    };

    struct Passed {
        float seen;
        float area;
        float rise;
        float power;
        float length;
        float reached;
        float whole_power;
        float whole_length;
        float2 flat;
    };

    const bool doubled = mirrored != 0U;
    const bool repeating = repeat > 0.0F;
    const float module = repeating ? safe_div(repeat, size) : INFINITY;
    const float apart = finest * safe_div(repeat, size);
    const auto place_of = [&](const uint index) { return doubled && corners[index].place <= apart ? 0.0F : corners[index].place; };
    const int used = int(fold(Steps<material_section_corners>(count), 0U, [&](const uint index, const uint held) {
        const float place = place_of(index);
        return held + uint(held == index && (index == 0U || place > place_of(index - 1U) + apart) && (doubled ? -place : place_of(0U)) + module > place + apart);
    }));
    const int shared = int(doubled && place_of(0U) == 0.0F);
    const int reflected = doubled ? used - shared : 0;
    const int whole = used + reflected;
    const auto formed = [&]() -> Section_sample {
        const int first = repeating ? 0 : -1;
        const float most = place_of(uint(used - 1));
        const float least = doubled ? -most : place_of(0U);
        const float width = metal::max(metal::length(across.slope) / size, finest * metal::max3(-least, most, repeat / size));
        const float beyond = most - least + 2.0F * width;
        const float period = repeating ? module : 4.0F * beyond;
        const auto corner = [&](const int index) -> material_corner {
            const int outside = metal::min(index, 0) + metal::max(index - whole + 1, 0);
            const int side = (repeating ? (index + whole) % whole : index - outside) - reflected;
            const uint own = uint(side < 0 ? shared - 1 - side : side);
            const float shift = repeating ? period * float(metal::clamp(outside, -1, 1)) : beyond * float(outside);
            return {(side < 0 ? -place_of(own) : place_of(own)) + shift, corners[own].height, repeating || outside == 0 ? corners[own].radius : 0.0F};
        };
        const auto bend = [&](const int index) -> Bend {
            const material_corner own = corner(index);
            const auto side = [&](const int way) {
                const material_corner other = corner(index + way);
                const float2 run = float(way) * float2(other.place - own.place, other.height - own.height);
                const float span = metal::length(run);
                return float3(run / span, span * safe_div(own.radius, own.radius + other.radius));
            };
            const float3 before = side(-1);
            const float3 after = side(1);
            const float reach = metal::min3(own.radius * metal::abs(after.y - before.y) / (after.x + before.x), before.z, after.z);
            const float2 point(own.place, own.height);
            return {point - reach * before.xy, point + reach * after.xy, float2(before.y, after.y)};
        };
        const float start = bend(first).entry.x;
        const float middle = repeating ? across.value / size : metal::clamp(across.value / size, least - beyond, most + beyond);
        const float laps = metal::floor(width / period);
        const float turns = metal::floor((middle - start) / period);
        const float place = middle - turns * period;
        const float low = place - 0.5F * width - period * metal::floor((place - 0.5F * width - start) / period);
        const float high = low + width - laps * period;
        const float4 lows(low, low - period, -INFINITY, -INFINITY);
        const float4 highs(high, high - period, INFINITY, place);
        const float3 share(1.0F, 1.0F, laps);

        const auto passed = [&](const Passed held, const float2 from, const float to, const float2 sines) -> Passed {
            const float extent = metal::max(to - from.x, 0.0F);
            const float bent = safe_div(sines.y - sines.x, extent);
            const auto sine = [&](const float4 run) { return sines.x + bent * run; };
            const auto cosine = [&](const float4 run) { return metal::sqrt(metal::max(1.0F - sine(run) * sine(run), FLT_EPSILON)); };
            const auto level = [&](const float4 run) { return from.y + run * (sines.x + sine(run)) / (cosine(float4(0.0F)) + cosine(run)); };
            const float4 near = metal::clamp(lows - from.x, 0.0F, extent);
            const float4 far = metal::clamp(highs - from.x, 0.0F, extent);
            const float4 run = far - near;
            const float4 both = cosine(near) + cosine(far);
            const float4 slope = (sine(near) + sine(far)) / both;
            const float4 turned = metal::abs(sine(far) - sine(near)) / both;
            const float4 power = run * (sine(near) * sine(near) + sine(near) * sine(far) + sine(far) * sine(far)) / 3.0F;
            const float4 length = run * metal::sqrt((1.0F + slope * slope) * (1.0F + turned * turned)) * safe_div(metal::atan(turned), turned, float4(1.0F));
            const float4 area = run * (level(near) + 4.0F * level(0.5F * (near + far)) + level(far)) / 6.0F;
            return {
                .seen = held.seen + metal::dot(share, run.xyz),
                .area = held.area + metal::dot(share, area.xyz),
                .rise = held.rise + metal::dot(share, (run * slope).xyz),
                .power = held.power + metal::dot(share, power.xyz),
                .length = held.length + metal::dot(share, length.xyz),
                .reached = held.reached + length.w,
                .whole_power = held.whole_power + power.z,
                .whole_length = held.whole_length + length.z,
                .flat = bent == 0.0F && from.x <= place && place < to ? float2(from.x, extent) : held.flat
            };
        };
        const Passed all = fold(Steps<2 * material_section_corners + 1>(uint(whole - first)), Passed{}, [&](const uint index, const Passed held) {
            const Bend own = bend(first + int(index));
            const Bend next = bend(first + int(index) + 1);
            return passed(passed(held, own.entry, own.exit.x, own.sines), own.exit, next.entry.x, own.sines.yy);
        });
        const float slope = all.rise / all.seen;
        const float lost = metal::max(all.power / all.seen - slope * slope / (1.0F + slope * slope), 0.0F);
        return {
            .height = across.mapped(size * all.area / all.seen, slope) + hidden(lost * metal::length_squared(across.slope)),
            .girth = size * (all.reached + turns * all.whole_length),
            .stretch = all.length / all.seen,
            .place = safe_div(place - all.flat.x, all.flat.y),
            .flat = size * all.flat.y,
            .power = size * all.whole_power
        };
    };
    return whole > 1 && size > 0.0F ? formed() : Section_sample{.height = Dual<2>(0.0F), .girth = across.value, .stretch = 1.0F};
}

// --- [PROFILES]

inline auto material_profile::operator()(const Surface_state held) const -> Surface_state {
    const auto rolled = [&] {
        const float2 sheet(sheet_length, sheet_width);
        const Repeated_guide run = repeated_guide(held.site, angle + M_PI_2_F, sheet, held.period);
        const auto side = [&](const float index) {
            return sheet.y * index + metal::clamp(tolerance * normal_quantile(unit_draws(run.key(float2(0.0F, index), 1, seed))).x, -0.25F * sheet.y, 0.25F * sheet.y);
        };
        const float place = run.guide.across.value;
        const float nearby = metal::floor(place / sheet.y);
        const float lane = nearby + float(place >= side(nearby + 1.0F)) - float(place < side(nearby));
        const float from = side(lane);
        const float course = metal::floor(run.guide.along.value * safe_div(1.0F, sheet.x));
        const Dual<2> across = (run.guide.across - from) * (sheet.y / (side(lane + 1.0F) - from));
        const Dual<2> down = run.guide.along - course * sheet.x;
        const uint4 words = run.key(float2(course, lane), 0, seed);
        const Section_sample rib = section(across, 1.0F, pitch);

        const auto border = [](const Dual<2> inside, const float whole, const float over) { return over * whole > 0.0F ? inside.value < 0.5F * whole ? inside : inside - whole : Dual<2>(INFINITY); };
        const auto lapped = [&](const Dual<2> inside, const float over) { return metal::isfinite(inside.value) ? coverage(-inside) * coverage(inside - over, over) * gauge : Dual<2>(0.0F); };
        const Dual<2> end = border(down, sheet.x, end_lap);
        const Dual<2> edge = border(across, sheet.y, side_lap);

        const auto buckled = [&] {
            const Dual<2> share = across.mapped(rib.place, 1.0F / rib.flat);
            const Dual<2> loose = share * (1.0F - share) * 4.0F;
            return undulating(run.guide, 2.0F * rib.flat, buckle, branch(words.x, 1U)) * (loose * loose) * (canning * rib.flat);
        };
        const Dual<2> canned = canning * buckle * rib.flat > 0.0F ? buckled() : Dual<2>(0.0F);

        const float ribs = metal::max(fasteners.stride, 1.0F);
        const float2 fixing(metal::floor(down.value * safe_div(1.0F, fasteners.spacing)), metal::rint((across.value / pitch - fasteners.place) / ribs));
        const uint4 own = hashed(int4(int2(fixing), 0, 2), words.x);
        const float2 strayed = float2((fixing.x + 0.5F) * fasteners.spacing, (fixing.y * ribs + fasteners.place) * pitch) + fasteners.wander * normal_quantile(unit_draws(own)).xy;
        const Dual<2> radius = fasteners.radius > 0.0F ? length(down - strayed.x, across - strayed.y) : Dual<2>(INFINITY);
        const bool fixed = radius.value < fasteners.radius;

        const auto unrolled = [&](const uint axis, const float depth) { return float3(down.slope[axis], across.slope[axis] * rib.stretch, depth); };
        const Surface_location stock{float3(down.value + coil * unit_draws(words).x, rib.girth, held.stock.point.z), unrolled(0U, held.stock.dx.z), unrolled(1U, held.stock.dy.z)};
        return held.raised(rib.height + fasteners.head(radius, fasteners.radius).height + lapped(end, end_lap) + lapped(edge, side_lap) + canned)
            .with<&Surface_state::stock, &Surface_state::period, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(
                stock, float2(0.0F), max(held.edge, max(max(-abs(end), -abs(edge)), -abs(radius - fasteners.radius))), fixed ? own.x : words.x, held.constituent + uint(fixed));
    };
    return pitch > 0.0F && sheet_width > 0.0F ? rolled() : held;
}

// --- [SHAPES]

inline auto material_stamping::operator()(const Surface_state held) const -> Surface_state {
    struct Stamped {
        Dual<2> outside;
        uint key;
    };

    const auto stamped = [&] {
        const float2 step(pitch);
        const float rows = metal::max(metal::rint(safe_div(1.0F, stagger)), 1.0F);
        const Repeated_guide run = repeated_guide(held.stock, angle, step, held.period, float2(2.0F, rows * (1.0F + metal::fmod(rows, 2.0F))));
        const float across = metal::floor(run.guide.across.value / step.y);
        const float members = float(Steps<material_most_bars>(metal::max(bars, 1U)).count);

        const float half_width = 0.5F * extent[1];
        const float drawn = metal::max(0.5F * extent[0] - half_width, 0.0F);
        const float radius = sides < 3U ? half_width : metal::min(corner, half_width);
        const float core = half_width - radius;
        const float sector = math_tau / float(metal::max(sides, 3U));
        const float half_side = core * metal::tan(0.5F * sector);
        const auto outline = [&](const Dual<2> x, const Dual<2> y) -> Dual<2> {
            const Dual<2> reached = x * (1.0F / (half_width + drawn));
            const Dual<2> along = max(abs(x) - drawn, 0.0F);
            const Dual<2> up = y + reached * reached * metal::copysign(taper * half_width, y.value);
            const float2 normal = bearing(sector * metal::rint(metal::precise::atan2(along.value, -up.value) / sector));
            const Dual<2> beyond = along * normal.y - up * normal.x - core;
            const Dual<2> beside = abs(along * normal.x + up * normal.y) - half_side;
            return (beside.value > 0.0F ? length(beyond, beside) : beyond) - radius;
        };
        const float around = 2.0F * math_tau / sector * half_side;
        const float area = 0.5F * core * around + radius * (around + M_PI_F * radius) + 4.0F * half_width * drawn - 4.0F * taper * half_width * (half_width + drawn) / 3.0F;
        const float2 measure = float2(metal::max(area, 0.0F), around + math_tau * radius + 4.0F * drawn) * (members / (step.x * step.y));

        const Stamped nearest = fold(Steps<4>(), Stamped{Dual<2>(INFINITY), 0U}, [&](const uint index, const Stamped before) {
            const float row = across + float(index >> 1U);
            const float shift = metal::fract(stagger * row);
            const float column = metal::floor(run.guide.along.value / step.x - shift) + float(index & 1U);
            const uint4 words = run.key(float2(column, row), 0, seed);
            const float2 strayed = float2(column + shift, row) * step + tolerance * normal_quantile(unit_draws(words)).xy;
            const Dual<2> u = run.guide.along - strayed.x;
            const Dual<2> v = run.guide.across - strayed.y;
            const float2 heading = bearing(turn + metal::dot(float2(alternate), float2(column, row)));
            const Dual<2> beside = v * heading.x - u * heading.y;
            const float bar = metal::clamp(metal::rint(safe_div(beside.value, gap) + 0.5F * (members - 1.0F)), 0.0F, members - 1.0F);
            const Dual<2> outside = outline(u * heading.x + v * heading.y, beside - (bar - 0.5F * (members - 1.0F)) * gap);
            return outside.value < before.outside.value ? Stamped{outside, branch(words.x, uint(bar))} : before;
        });
        const Section_sample rim = section(nearest.outside, gauge);
        const float visible = noise_visibility(2.0F * held.stock.footprint() / metal::min(step.x, step.y));
        const Dual<2> pressed = rim.height * visible;

        const auto trodden = [&] { return (gauge - saturate(undulating(run.guide, traffic, 1.0F, branch(seed, 1U)) * (0.5F / noise_deviation) + 0.5F) * worn) * visible; };
        const Dual<2> crest = worn * traffic > 0.0F ? trodden() : Dual<2>(INFINITY);
        const float rubbed = metal::saturate(safe_div(pressed.value - crest.value, worn));
        const bool inside = nearest.outside.value < 0.0F;
        const float cut = open * metal::mix(metal::min(measure.x, 1.0F), coverage(nearest.outside).value, visible);
        return held.raised(min(pressed, crest) + hidden(held.stock, rim.power * measure.y * (1.0F - visible * visible)))
            .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::element, &Surface_state::wear>(
                with<&metal_surface_properties::opacity>(held.surface, held.surface.opacity * (1.0F - cut)),
                open > 0.0F ? max(held.edge, -nearest.outside) : held.edge,
                open < 1.0F && inside ? nearest.key : held.element,
                metal::max(held.wear, rubbed));
    };
    return gauge > 0.0F && metal::min3(extent[1], pitch[0], pitch[1]) > 0.0F ? stamped() : held;
}

// --- [MESHES]

inline auto material_mesh::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint neighbors = 2U;

    struct Woven {
        Dual<2> height;
        Dual<2> edge;
        Surface_location stock;
        uint key;
        float covered;
        float clear;
        float2 distant;
    };

    const auto strand = [&](const uint index, const Woven before) {
        const uint system = index / neighbors;
        const material_mesh_direction way = directions[system];
        const auto laid = [&]() -> Woven {
            const Repeated_guide run = repeated_guide(held.stock, way.angle, float2(way.wavelength, way.pitch), held.period, float2(1.0F, metal::max(metal::rint(safe_div(1.0F, way.advance)), 1.0F)));
            const float line = metal::floor(run.guide.across.value / way.pitch) + float(index % neighbors);
            const uint4 words = run.key(float2(0.0F, line), int(system), seed);
            const float4 draws = unit_draws(words);
            const Section_sample path = way.path(run.guide.along + way.advance * way.wavelength * line, way.wavelength, way.wavelength);
            const float slant = way.sway * safe_div(metal::dot(path.height.slope, run.guide.along.slope), metal::length_squared(run.guide.along.slope));
            const float narrowing = metal::rsqrt(1.0F + slant * slant);
            const Dual<2> offset = (run.guide.across - line * way.pitch - way.tolerance * normal_quantile(draws).x - path.height * way.sway) * narrowing;
            const Section_sample bar = way.section(offset, way.gauge);
            const Dual<2> outside = abs(offset) - 0.5F * way.gauge;
            const Dual<2> cover = coverage(outside);
            const Dual<2> level = path.height * way.crimp + bar.height;
            const bool upper = cover.value > 0.0F && (before.covered <= 0.0F || level.value > before.height.value);
            const Dual<2> share = before.covered > 0.0F ? cover : Dual<2>(1.0F);
            const bool shown = upper && share.value > 0.5F;
            const auto cutting = [&]() -> Surface_location {
                const float2 lie = run.guide.along.slope / narrowing;
                return {float3(run.guide.along.value + coil * draws.y, offset.value, 0.0F), float3(lie.x, offset.slope.x, 0.0F), float3(lie.y, offset.slope.y, 0.0F)};
            };
            const float straightness = metal::max(1.0F - way.sway * way.sway * safe_div(path.power, way.wavelength), FLT_EPSILON);
            const float filled = index % neighbors == 0U ? metal::min(way.gauge / way.pitch * metal::rsqrt(straightness), 1.0F) : 0.0F;
            return {
                upper ? before.height * (1.0F - share) + level * share : before.height,
                min(before.edge, outside),
                shown && coil > 0.0F ? cutting() : before.stock,
                shown ? words.x : before.key,
                metal::min(before.covered + cover.value, 1.0F),
                before.clear * (1.0F - filled),
                before.distant + filled * float2(bar.power / way.gauge * metal::length_squared(run.guide.across.slope), 1.0F)
            };
        };
        return way.gauge > 0.0F && way.pitch > 0.0F ? laid() : before;
    };
    const Woven woven = fold(Steps<neighbors * material_mesh_directions>(), Woven{Dual<2>(0.0F), Dual<2>(INFINITY), held.stock, held.element, 0.0F, 1.0F, float2(0.0F)}, strand);
    const auto meshed = [&] {
        const auto spaced = [&](const uint system) { return directions[system].gauge > 0.0F ? directions[system].pitch : INFINITY; };
        const float visible = noise_visibility(2.0F * held.stock.footprint() / metal::min(spaced(0U), spaced(1U)));
        const float opacity = held.surface.opacity * metal::mix(1.0F - woven.clear, woven.covered, visible);
        return held.raised(woven.height * visible + hidden(woven.distant.x / woven.distant.y * (1.0F - visible * visible)))
            .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::stock, &Surface_state::element>(
                with<&metal_surface_properties::opacity>(held.surface, opacity), max(held.edge, woven.edge), woven.stock, woven.key);
    };
    return woven.distant.y > 0.0F ? meshed() : held;
}

// --- [DENTS]

inline auto material_dents::operator()(const Surface_state held) const -> Surface_state {
    constexpr float bowl_power = 16.0F / 3.0F;
    const float power = bowl_power * depth * depth * (1.0F - spread + spread * spread / 3.0F);
    const auto dented = [&] {
        const auto sunk = [&](const Dual<2> before, const Strewn<2> dent) -> Dual<2> {
            const Dual<2> inside = max(1.0F - dot(dent.local, dent.local), 0.0F);
            return before - inside * inside * (2.0F * dent.radius * depth * (1.0F - spread * dent.draw.y));
        };
        return held.raised(strewn<2>(
            Strewing{.share = share, .size = size, .least = least}, held.site, seed, Dual<2>(0.0F), sunk, [&](const Dual<2> before, const Dual<2> drawn, const Strewn_level sieve) -> Dual<2> {
                return before + drawn * sieve.seen + hidden(held.site, power * sieve.share * (1.0F - sieve.seen * sieve.seen));
            }));
    };
    return share * size > 0.0F ? dented() : held;
}

// --- [WELDS]

inline auto material_weld::laid(const Surface_state held, const Dual<2> plate) const -> Surface_state {
    struct Drop {
        Dual<2> rise;
        uint key;
    };

    const auto joined = [&] {
        const Repeated_guide run = repeated_guide(held.site, angle, float2(0.0F, spacing), held.period);
        const Dual<2> place = run.guide.across - origin;
        const float line = metal::rint(place.value * safe_div(1.0F, spacing));
        const uint key = run.key(float2(0.0F, line), 0, seed).x;
        const auto drift = [&](const uint stream, const float over) {
            return over > 0.0F ? undulating({Dual<2>(0.5F * over), run.guide.along, false}, over, 1.0F, branch(key, stream)) : Dual<2>(0.0F);
        };
        const Dual<2> swollen = exp(drift(1U, reach) * swelling);
        const Dual<2> across = (place - line * spacing - drift(2U, reach) * wander) / swollen;
        const Dual<2> toe = abs(across) - 0.5F * width;

        const Dual<2> middle = across * (2.0F / width);
        const Dual<2> since = (run.guide.along - stop * metal::rint(run.guide.along.value * safe_div(1.0F, stop))) * (2.0F / width);
        const Dual<2> crater = stop > 0.0F ? min(middle * middle + since * since, 1.0F) : Dual<2>(1.0F);
        const Dual<2> trailing = run.guide.along + middle * middle * (0.5F * bow * width) + drift(3U, math_tau * pitch) * (hand * pitch);
        const float strength = 1.0F - hand * unit_draws(hashed(int2(int(metal::floor(trailing.value * safe_div(1.0F, pitch))), 0), key)).x;
        const Dual<2> body = crown(across, width).height;
        const float bite = metal::saturate(drift(4U, reach).value * (0.5F / noise_deviation) + 0.5F);
        const Dual<2> poured = (body * (body.value < 0.0F ? bite : 1.0F) + ripple(trailing, pitch, pitch).height * max(1.0F - middle * middle, 0.0F) * strength) * crater;
        const Dual<2> added = poured.value > 0.0F ? max(plate + poured - held.height, 0.0F) : poured;

        const float2 heading = bearing(angle);
        const Drop drops = strewn<2>(
            Strewing{.share = spatter.share, .size = spatter.size, .least = spatter.least},
            held.site,
            branch(key, 5U),
            Drop{Dual<2>(0.0F), key},
            [&](const Drop before, const Strewn<2> drop) {
                const float beside = metal::max(metal::abs(across.value - wedge(heading, drop.local.value()) * drop.radius) - 0.5F * width, 0.0F);
                const float ball = 0.5F * safe_div(1.0F + spatter.height * spatter.height, spatter.height);
                const auto beaded = [&] { return (sqrt(max(ball * ball - dot(drop.local, drop.local), 0.0F)) - (ball - spatter.height)) * drop.radius; };
                const Dual<2> rise = drop.draw.z < metal::exp(-safe_div(beside, spatter.reach, INFINITY)) ? beaded() : Dual<2>(0.0F);
                return rise.value > before.rise.value ? Drop{rise, drop.words.x} : before;
            },
            [](const Drop before, const Drop drawn, const Strewn_level sieve) { return drawn.rise.value * sieve.seen > before.rise.value ? Drop{drawn.rise * sieve.seen, drawn.key} : before; });

        const float bright = metal::exp(-safe_div(across.value * across.value, tint.shield * tint.shield, INFINITY));
        const float oxide = tint.thickness * metal::exp(-safe_div(metal::max(toe.value, 0.0F), tint.reach * swollen.value, INFINITY)) * (1.0F - bright);
        const bool heated = oxide > held.surface.film_weight * held.surface.film_thickness;
        const bool dropped = drops.rise.value > metal::max(added.value, 0.0F);
        const bool fused = toe.value < 0.0F && added.value > 0.0F;
        const auto filled = with<&metal_surface_properties::opacity>(held.surface, metal::max(held.surface.opacity, coverage(toe).value));
        const auto surface =
            heated ? with<&metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(filled, 1.0F, oxide, tint.ior) : filled;
        return held.raised(dropped ? drops.rise : added)
            .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(surface,
                max(held.edge, -abs(toe)),
                dropped ? drops.key
                : fused ? key
                        : held.element,
                held.constituent + uint(fused || dropped));
    };
    return width > 0.0F ? joined() : held;
}

inline auto material_weld::operator()(const Surface_state held) const -> Surface_state { return laid(held, held.height); }

// --- [SHEETS]

inline auto material_sheet_metal::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state rolled = held >> profile;
    const Surface_state stamped = rolled >> stamping;
    const Surface_state formed = stamped >> mesh >> dents[0] >> dents[1];
    return weld.laid(formed, formed.height - (stamped.height - rolled.height));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [SECTIONS]

PRESET material_section material_section_wire = {.corners = {{.height = 1.9319F, .radius = 0.5F}, {.place = 0.5F, .height = 0.0658F}}, .count = 2U, .mirrored = 1U};
PRESET material_section material_section_crimp = {.corners = {{.height = 0.0528F, .radius = 0.2F}, {.place = 0.5F, .height = -0.0528F, .radius = 0.2F}}, .count = 2U};
PRESET material_section material_section_offset = {.corners = {{.height = 0.03F}, {.place = 0.5F, .height = 0.03F}}, .count = 2U};
PRESET material_section material_section_slit_strand = {.corners = {{.place = -0.5F, .height = -0.39F}, {.place = 0.5F, .height = 0.39F}}, .count = 2U};
PRESET material_section material_section_rolled_strand = {.corners = {{.place = 0.42F, .radius = 0.1F}, {.place = 0.5F, .height = -0.06F}}, .count = 2U, .mirrored = 1U};
PRESET material_section material_section_drawn_strand = {
    .corners = {{.place = 0.1F, .height = 0.0779F, .radius = 0.07F}, {.place = 0.4F, .height = -0.0779F, .radius = 0.07F}}, .count = 2U, .mirrored = 1U
};
PRESET material_section material_section_rollover = {.corners = {{.height = -0.12F}, {.place = 0.3F, .radius = 0.8F}}, .count = 2U};
PRESET material_section material_section_burr = {.corners = {{.height = 0.03F}, {.place = 0.03F, .height = 0.06F, .radius = 0.02F}, {.place = 0.1F, .radius = 0.08F}}, .count = 3U};
PRESET material_section material_section_lug = {.corners = {{.place = -1.0F, .height = 1.0F, .radius = 1.2F}, {.radius = 0.35F}}, .count = 2U};
PRESET material_section material_section_washer_head = {
    .corners =
        {{.place = 0.5F, .height = 0.62F, .radius = 0.06F},
            {.place = 0.53F, .height = 0.17F, .radius = 0.04F},
            {.place = 0.9F, .height = 0.13F, .radius = 0.08F},
            {.place = 1.0F, .height = -0.04F, .radius = 0.05F},
            {.place = 1.7F, .radius = 1.0F}},
    .count = 5U
};
PRESET material_section material_section_crown = {
    .corners = {{.height = 0.42F, .radius = 0.64F}, {.place = 0.5F, .height = -0.03F, .radius = 0.04F}, {.place = 0.56F, .radius = 0.05F}}, .count = 3U, .mirrored = 1U
};
PRESET material_section material_section_flat_crown = {
    .corners = {{.height = 0.26F, .radius = 0.95F}, {.place = 0.5F, .height = -0.008F, .radius = 0.04F}, {.place = 0.54F, .radius = 0.05F}}, .count = 3U, .mirrored = 1U
};
PRESET material_section material_section_scallop = {.corners = {{.place = 0.0F}, {.place = 0.5F, .height = 0.3F, .radius = 1.5F}}, .count = 2U};
PRESET material_section material_section_low_scallop = {.corners = {{.place = 0.0F}, {.place = 0.5F, .height = 0.16F, .radius = 3.0F}}, .count = 2U};

PRESET material_section material_section_rivet = {.corners = {{.height = 0.62F, .radius = 1.1F}, {.place = 0.92F, .height = 0.05F, .radius = 0.12F}, {.place = 1.0F}, {.place = 1.4F}}, .count = 4U, .mirrored = 1U};
PRESET material_section material_section_bar = {.corners = {{.place = -0.35F, .height = 1.0F, .radius = 0.25F}, {.radius = 0.2F}}, .count = 2U};

// --- [PROFILES]

PRESET material_fasteners material_fasteners_rivets = {.head = material_section_rivet, .radius = 0.022F, .spacing = 0.31F, .stride = 2.0F, .place = 0.5F, .wander = 0.012F};
PRESET material_fasteners material_fasteners_crest_screws = {.head = material_section_washer_head, .radius = 0.0075F, .spacing = 1.2192F, .stride = 3.0F, .place = 0.5F, .wander = 0.003F};
PRESET material_fasteners material_fasteners_pan_screws = {.head = material_section_washer_head, .radius = 0.0075F, .spacing = 1.524F, .stride = 1.0F, .place = 0.22F, .wander = 0.004F};

PRESET material_profile material_profile_corrugated = {
    .section = {.corners = {{.height = -0.006F, .radius = 0.0143F}, {.place = 0.0338667F, .height = 0.0282F, .radius = 0.0143F}}, .count = 2U},
    .fasteners = material_fasteners_crest_screws,
    .sheet_length = 3.6576F,
    .sheet_width = 0.8128F,
    .end_lap = 0.1524F,
    .side_lap = 0.06F,
    .pitch = 0.0677333F,
    .gauge = 0.0006F,
    .tolerance = 0.001F,
    .coil = 8.0F
};
PRESET material_profile material_profile_shallow_corrugated = {
    .section = {.corners = {{.height = -0.00202F, .radius = 0.0175F}, {.place = 0.0338667F, .height = 0.01472F, .radius = 0.0175F}}, .count = 2U},
    .fasteners = material_fasteners_crest_screws,
    .sheet_length = 3.6576F,
    .sheet_width = 0.8128F,
    .end_lap = 0.1524F,
    .side_lap = 0.06F,
    .pitch = 0.0677333F,
    .gauge = 0.00046F,
    .tolerance = 0.001F,
    .coil = 8.0F
};
PRESET material_profile material_profile_trapezoidal = {
    .section =
        {.corners =
                {{.place = 0.01257F, .height = 0.03175F, .radius = 0.003F},
                    {.place = 0.04194F, .radius = 0.003F},
                    {.place = 0.09215F, .radius = 0.003F},
                    {.place = 0.0971F, .height = 0.00476F, .radius = 0.003F},
                    {.place = 0.1061F, .height = 0.00476F, .radius = 0.003F},
                    {.place = 0.11105F, .radius = 0.003F}},
            .count = 6U,
            .mirrored = 1U},
    .fasteners = material_fasteners_pan_screws,
    .sheet_length = 6.096F,
    .sheet_width = 0.9144F,
    .end_lap = 0.1524F,
    .side_lap = 0.0381F,
    .pitch = 0.3048F,
    .gauge = 0.00046F,
    .tolerance = 0.0015F,
    .canning = 0.006F,
    .buckle = 1.2F,
    .coil = 8.0F
};
PRESET material_profile material_profile_standing_seam = {
    .section = {.corners = {{.place = 0.0024F, .height = 0.025F, .radius = 0.0008F}, {.place = 0.003F, .radius = 0.0015F}}, .count = 2U, .mirrored = 1U},
    .sheet_width = 0.43F,
    .pitch = 0.43F,
    .gauge = 0.0007F,
    .tolerance = 0.0015F,
    .canning = 0.007F,
    .buckle = 0.9F,
    .coil = 8.0F
};
PRESET material_profile material_profile_tall_seam = {
    .section = {.corners = {{.place = 0.0065F, .height = 0.0508F, .radius = 0.0008F}, {.place = 0.0075F, .radius = 0.0025F}}, .count = 2U, .mirrored = 1U},
    .sheet_width = 0.4064F,
    .pitch = 0.4064F,
    .gauge = 0.0006F,
    .tolerance = 0.0015F,
    .canning = 0.005F,
    .buckle = 1.1F,
    .coil = 8.0F
};
PRESET material_profile material_profile_lapped_plates = {
    .section = {.corners = {{.place = 0.2F}, {.place = 0.6F}}, .count = 2U}, .sheet_length = 3.1F, .sheet_width = 1.2F, .end_lap = 0.05F, .side_lap = 0.06F, .pitch = 1.2F, .gauge = 0.004F, .tolerance = 0.003F, .canning = 0.002F, .buckle = 1.4F, .coil = 8.0F
};
PRESET material_profile material_profile_riveted_bands = {
    .section = {.corners = {{.place = 0.012F, .height = 0.014F, .radius = 0.003F}, {.place = 0.122F, .height = 0.014F, .radius = 0.003F}, {.place = 0.128F, .radius = 0.003F}, {.place = 0.26F, .radius = 0.003F}, {.place = 0.266F, .height = 0.014F, .radius = 0.003F}}, .count = 5U},
    .fasteners = material_fasteners_rivets,
    .sheet_width = 1.12F,
    .pitch = 0.28F,
    .gauge = 0.006F,
    .angle = 1.5708F,
    .tolerance = 0.003F,
    .coil = 8.0F
};

// --- [STAMPINGS]

PRESET material_stamping material_stamping_five_bar = {
    .section = material_section_lug,
    .gauge = 0.001F,
    .pitch = {0.0565685F, 0.0282843F},
    .extent = {0.034F, 0.0045F},
    .taper = 0.35F,
    .stagger = 0.5F,
    .turn = 0.785398F,
    .alternate = {0.0F, 1.570796F},
    .gap = 0.0075F,
    .worn = 1.5e-4F,
    .traffic = 0.6F,
    .bars = 5U
};
PRESET material_stamping material_stamping_diamond = {
    .section = material_section_lug,
    .gauge = 0.0014F,
    .pitch = {0.0254F, 0.0254F},
    .extent = {0.0286F, 0.0075F},
    .taper = 0.85F,
    .turn = 0.785398F,
    .alternate = {1.570796F, 1.570796F},
    .worn = 1.5e-4F,
    .traffic = 0.6F
};
PRESET material_stamping material_stamping_round_holes = {
    .section = material_section_rollover, .gauge = 0.0015F, .pitch = {0.009525F, 0.0082489F}, .extent = {0.00635F, 0.00635F}, .stagger = 0.5F, .open = 1.0F, .tolerance = 3.0e-5F
};
PRESET material_stamping material_stamping_slots = {
    .section = material_section_rollover, .gauge = 0.0015F, .pitch = {0.022225F, 0.009525F}, .extent = {0.01905F, 0.00635F}, .stagger = 0.5F, .open = 1.0F, .tolerance = 3.0e-5F
};
PRESET material_stamping material_stamping_hexagons = {
    .section = material_section_burr,
    .gauge = 0.0015F,
    .pitch = {0.01031875F, 0.0089363F},
    .extent = {0.00714375F, 0.00714375F},
    .corner = 0.0002F,
    .stagger = 0.5F,
    .turn = 1.570796F,
    .open = 1.0F,
    .tolerance = 3.0e-5F,
    .sides = 6U
};
PRESET material_stamping material_stamping_tread_grate = {
    .section = material_section_bar, .gauge = 0.0028F, .pitch = {0.0417F, 0.0417F}, .extent = {0.034F, 0.0085F}, .corner = 0.0012F, .alternate = {1.570796F, 1.570796F}, .worn = 2.0e-4F, .traffic = 0.6F, .sides = 4U
};
PRESET material_stamping material_stamping_teardrop = {
    .section = material_section_lug, .gauge = 0.0024F, .pitch = {0.0385F, 0.0385F}, .extent = {0.031F, 0.0085F}, .taper = 0.95F, .turn = 0.785398F, .alternate = {1.570796F, 1.570796F}, .worn = 3.0e-4F, .traffic = 0.5F
};

// --- [MESHES]

PRESET material_mesh material_mesh_woven = {
    .directions =
        {{.section = material_section_wire, .path = material_section_crimp, .gauge = 0.003048F, .pitch = 0.015748F, .wavelength = 0.031496F, .advance = 0.5F, .crimp = 1.0F, .tolerance = 0.0002F},
            {.section = material_section_wire,
                .path = material_section_crimp,
                .gauge = 0.003048F,
                .pitch = 0.015748F,
                .angle = 1.5708F,
                .wavelength = 0.031496F,
                .advance = 0.5F,
                .crimp = -1.0F,
                .tolerance = 0.0002F}},
    .coil = 4.0F
};
PRESET material_mesh material_mesh_welded = {
    .directions =
        {{.section = material_section_wire, .path = material_section_offset, .gauge = 0.003F, .pitch = 0.05F, .wavelength = 0.05F, .crimp = 1.0F, .tolerance = 0.0003F},
            {.section = material_section_wire, .path = material_section_offset, .gauge = 0.003F, .pitch = 0.05F, .angle = 1.5708F, .wavelength = 0.05F, .crimp = -1.0F, .tolerance = 0.0003F}},
    .coil = 4.0F
};
PRESET material_mesh material_mesh_expanded = {
    .directions = {
        {.section = material_section_slit_strand,
            .path = material_section_drawn_strand,
            .gauge = 0.00381F,
            .pitch = 0.0117221F,
            .wavelength = 0.0508F,
            .advance = 0.5F,
            .sway = 1.0F,
            .crimp = -0.3756F}
    }
};
PRESET material_mesh material_mesh_flattened = {
    .directions = {
        {.section = material_section_rolled_strand, .path = material_section_drawn_strand, .gauge = 0.004191F, .pitch = 0.0117221F, .wavelength = 0.05334F, .advance = 0.5F, .sway = 0.9063F}
    }
};

// --- [DENTS]

PRESET material_dents material_dents_hail = {.share = 0.012F, .size = 0.028F, .least = 0.35F, .depth = 0.03F, .spread = 0.7F};
PRESET material_dents material_dents_footfall = {.share = 0.02F, .size = 0.12F, .least = 0.5F, .depth = 0.011F, .spread = 0.7F, .seed = 2U};
PRESET material_dents material_dents_battered = {.share = 0.6F, .size = 0.03F, .least = 0.3F, .depth = 0.006F, .spread = 0.8F, .seed = 3U};

// --- [WELDS]

PRESET material_weld material_weld_gas_metal_arc = {
    .crown = material_section_crown,
    .ripple = material_section_scallop,
    .tint = {.thickness = 0.1F, .reach = 0.0045F, .ior = 2.5F},
    .spatter = {.share = 0.008F, .size = 0.0016F, .least = 0.2F, .height = 0.6F, .reach = 0.02F},
    .width = 0.008F,
    .origin = 0.05F,
    .pitch = 0.0013F,
    .hand = 0.35F,
    .bow = 0.7F,
    .wander = 0.0006F,
    .swelling = 0.12F,
    .reach = 0.06F
};
PRESET material_weld material_weld_gas_tungsten_arc = {
    .crown = material_section_flat_crown,
    .ripple = material_section_low_scallop,
    .tint = {.thickness = 0.095F, .reach = 0.0035F, .shield = 0.0022F, .ior = 2.5F},
    .width = 0.005F,
    .origin = 0.05F,
    .pitch = 0.001F,
    .hand = 0.15F,
    .bow = 0.55F,
    .wander = 0.0002F,
    .swelling = 0.05F,
    .reach = 0.05F
};
PRESET material_weld material_weld_stick = {
    .crown = material_section_crown,
    .ripple = material_section_scallop,
    .tint = {.thickness = 0.12F, .reach = 0.005F, .ior = 2.5F},
    .spatter = {.share = 0.02F, .size = 0.0026F, .least = 0.15F, .height = 0.65F, .reach = 0.03F},
    .width = 0.011F,
    .origin = 0.05F,
    .pitch = 0.0024F,
    .hand = 0.8F,
    .bow = 1.0F,
    .wander = 0.0014F,
    .swelling = 0.25F,
    .reach = 0.04F,
    .stop = 0.18F
};

// --- [SHEETS]

PRESET material_sheet_metal material_sheet_metal_corrugated_roof = {.profile = material_profile_corrugated, .dents = {material_dents_hail}};
PRESET material_sheet_metal material_sheet_metal_trapezoidal_roof = {.profile = material_profile_trapezoidal, .dents = {material_dents_hail, material_dents_footfall}};
PRESET material_sheet_metal material_sheet_metal_seamed_roof = {.profile = material_profile_standing_seam, .dents = {material_dents_hail, material_dents_footfall}};
PRESET material_sheet_metal material_sheet_metal_perforated_cladding = {.profile = material_profile_shallow_corrugated, .stamping = material_stamping_round_holes};
PRESET material_sheet_metal material_sheet_metal_welded_floor = {.stamping = material_stamping_five_bar, .weld = material_weld_gas_metal_arc};
