#pragma once

#include "finishes.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_section_corners = 12, material_mesh_directions = 2, material_dent_causes = 2, material_most_sides = 12, material_most_bars = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_section {
    packed_float3 corners MEANING("Place across the run and height of each corner from side to side, where its 2 flats would meet, then the radius it is bent to, all over the scale the section is formed at")[material_section_corners];
    uint32_t count PARAMETER(parameter_unit_one, 0, material_section_corners, "Corners in use, fewer than 2 leaving the sheet flat");
#ifdef __METAL_VERSION__
    auto operator()(const Dual<2> across, const float scale, const float repeat = 0.0F) const -> struct Section_sample;
#endif
} material_section;

typedef struct material_fasteners {
    material_section head MEANING("Section of the head and its washer from the middle out, over the radius");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the washer, 0 for a sheet held by hidden clips") USUAL(0.005F, 0.015F);
    float spacing PARAMETER(parameter_unit_meter, 0.01F, 10.0F, "Distance between supports along the ribs") USUAL(0.6F, 1.8F);
    float stride PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Ribs from one fastener to the next");
    float place PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place of a fastener between the start of a rib and the next");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a fastener from its line") USUAL(0.001F, 0.008F);
} material_fasteners;

typedef struct ROLE(finish, 1.0F) material_profile {
    material_section section MEANING("Section of one rib in meters");
    material_fasteners fasteners;
    packed_float2 sheet PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length a sheet covers along its ribs, 0 for one without end laps, and the width it covers") USUAL(0.3F, 12.0F);
    packed_float2 lap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Overlap at the end and at the side of a sheet, 0 for a side folded into a seam") USUAL(0.0F, 0.3F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from one rib to the next, 0 leaving the sheet flat") USUAL(0.02F, 0.6F);
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the sheet, the step at a lap") USUAL(0.0004F, 0.0015F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the ribs");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of a side of a sheet from its place") USUAL(0.0F, 0.003F);
    float canning PARAMETER(parameter_unit_one, 0.0F, 0.05F, "Rise of a buckle over the width of the flat it stands in") USUAL(0.0F, 0.01F);
    float buckle PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Length of a buckle over twice that width") USUAL(0.5F, 2.0F);
    float coil PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the coil sheets are cut from") USUAL(0.0F, 10.0F);
    uint32_t seed MEANING("Draw of the sheets");
    STAGE
} material_profile;

typedef struct ROLE(finish, 0.2F) material_stamping {
    material_section section MEANING("Section across an outline, outside at its right, over the gauge");
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Size that section is formed at: height of a lug or thickness of the sheet cut through, 0 for a plain sheet") USUAL(0.0005F, 0.006F);
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between shapes along a row and between rows") USUAL(0.002F, 0.06F);
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length and width of a shape") USUAL(0.001F, 0.05F);
    float corner PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius of its corners, half the width for a round or a slot");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its width lost toward the ends, 0 keeping the sides straight and 1 drawing both ends to a point");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row over the one before, in shapes");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the rows");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of a shape against its row");
    float alternate PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Further turn of every other shape");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between bars of one group");
    float open PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet removed inside a shape, 0 raising it and 1 cutting it through");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of a shape from its place") USUAL(0.0F, 0.0002F);
    float worn PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Most that traffic took off the crests") USUAL(0.0F, 0.0005F);
    float traffic PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Distance between a path walked and one left alone") USUAL(0.2F, 2.0F);
    uint32_t sides PARAMETER(parameter_unit_one, 3, material_most_sides, "Sides of a shape before its corners are rounded");
    uint32_t bars PARAMETER(parameter_unit_one, 1, material_most_bars, "Bars side by side in one group");
    uint32_t seed MEANING("Draw of the shapes");
    STAGE
} material_stamping;

typedef struct material_mesh_direction {
    material_section section MEANING("Section across a strand over its width");
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a strand, 0 for no strands this way") USUAL(0.0002F, 0.01F);
    float pitch PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between strands") USUAL(0.001F, 0.06F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the strands");
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance along a strand after which it bends the same way, 0 for a straight one") USUAL(0.002F, 0.12F);
    float advance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance each strand is shifted over the one before");
    float sway PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Farthest a strand bends aside in the sheet, reaching its neighbors where metal was slit and drawn");
    float crimp PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Farthest it bends out of the sheet as it does, over a crossing strand or up a twisted bond");
    float flattening PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Rest at either end of a bend, 0 for a round wave");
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
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance from the bead over which the oxide thins by 2.72") USUAL(0.002F, 0.02F);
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
    float pitch PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Mean distance between ripples") USUAL(0.0005F, 0.005F);
    float hand PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Unevenness of the hand in the spacing and height of ripples, 0 for a machine");
    float bow PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Distance the sides of a ripple trail its middle over half the width") USUAL(0.4F, 1.2F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Farthest the bead strays from its line") USUAL(0.0F, 0.002F);
    float swelling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of the width") USUAL(0.0F, 0.4F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Distance over which the bead strays and swells") USUAL(0.02F, 0.3F);
    uint32_t seed MEANING("Draw of the beads");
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

static_assert(sizeof(material_section) == 148U && alignof(material_section) == 4U);

#ifdef __METAL_VERSION__

#include "../../shading/strewing.h"

struct Section_sample {
    Tooled_relief relief;
    float girth;
    float stretch;
    float2 flat;
    float power;
};

struct Section_bend {
    float2 entry;
    float2 exit;
    float2 before;
    float2 after;
};

struct Section_run {
    float4 level;
    float4 area;
    float4 lean;
    float4 power;
    float4 girth;
    float rate;
    float2 flat;
};

struct Repeated_guide {
    Strand_guide guide;
    float2 count;

    auto address(const float2 cell) const -> int2 { return int2(metal::select(cell, cell - count * metal::floor(cell / metal::max(count, 1.0F)), count > 0.0F)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELIEF]

static inline auto dimmed(const Tooled_relief relief, const float share) -> Tooled_relief { return {relief.height * share, relief.spread * (share * share)}; }

static inline auto worked(const Surface_state held, const Tooled_relief relief) -> Surface_state {
    const float metallic = held.surface.conductor.a;
    const Dual<2> rise = relief.height;
    const float awaited = (1.0F - metallic) * (relief.spread.x + relief.spread.y);
    return held.with<&Surface_state::surface>(roughened(held.surface, relief.spread * metallic, held.site)).raised({rise.value, rise.slope, rise.curvature, rise.variance, rise.slope_variance + awaited});
}

// --- [PLACES]

static inline auto repeated_guide(const Strand_guide guide, const float angle, const float2 module, const float2 period, const float2 multiple = float2(1.0F)) -> Repeated_guide {
    constexpr float square = 1.0e-4F;
    const float2 heading = metal::abs(bearing(angle));
    const float2 span = metal::min(heading.x, heading.y) < square ? float2(metal::dot(heading, period), metal::dot(heading.yx, period)) : float2(0.0F);
    const float2 count = metal::select(float2(0.0F), metal::max(metal::rint(safe_div(span, module * multiple)), 1.0F) * multiple, span > 0.0F && module > 0.0F);
    const float2 scale = metal::select(float2(1.0F), count * module / metal::max(span, FLT_MIN), count > 0.0F);
    return {{guide.along * scale.x, guide.across * scale.y, false}, count};
}

// --- [SECTIONS]

inline auto material_section::operator()(const Dual<2> across, const float scale, const float repeat) const -> Section_sample {
    constexpr float beyond = 0x1p10F;
    constexpr float finest = 0x1p-8F;

    struct Formed_run {
        Section_bend bend;
        Section_run run;
    };

    const Steps<material_section_corners> steps(count);
    const auto formed = [&]() -> Section_sample {
        const int sides = int(steps.count);
        const bool repeating = repeat > 0.0F;
        const float period = repeat / scale;
        const float3 first = corners[0];
        const float3 last = corners[sides - 1];
        const auto corner = [&](const int index) {
            const int turns = index < 0 ? -1 : index < sides ? 0 : 1;
            const float3 own = corners[index - turns * sides];
            const float outside = turns < 0 ? first.x + beyond * float(index) : last.x + beyond * float(index - sides + 1);
            return turns == 0 ? own : repeating ? float3(own.x + period * float(turns), own.yz) : float3(outside, turns < 0 ? first.y : last.y, 0.0F);
        };
        const auto bend = [&](const int index) -> Section_bend {
            const float3 back = corner(index - 1);
            const float3 own = corner(index);
            const float3 ahead = corner(index + 1);
            const float2 arriving = own.xy - back.xy;
            const float2 leaving = ahead.xy - own.xy;
            const float2 runs(metal::length(arriving), metal::length(leaving));
            const float2 before = arriving / runs.x;
            const float2 after = leaving / runs.y;
            const float wanted = own.z * metal::abs(after.y - before.y) / (after.x + before.x);
            const float reach = metal::min3(wanted, runs.x * safe_div(own.z, own.z + back.z), runs.y * safe_div(own.z, own.z + ahead.z));
            return {own.xy - reach * before, own.xy + reach * after, before, after};
        };
        const Section_bend start = bend(0);
        const float width = metal::length(across.slope) / scale;
        const float3 ends = across.value / scale + width * float3(-0.5F, 0.0F, 0.5F);
        const float3 turns = repeating ? metal::floor((ends - start.entry.x) / period) : float3(0.0F);
        const float4 place(metal::clamp(ends - turns * period, first.x - beyond, last.x + beyond), repeating ? start.entry.x + period : last.x + 0.5F * beyond);

        const auto passed = [&](const Section_run held, const float2 from, const float to, const float2 before, const float2 after) -> Section_run {
            const float extent = metal::max(to - from.x, 0.0F);
            const float bent = safe_div(after.y - before.y, extent);
            const float4 gone = metal::clamp(place - from.x, 0.0F, extent);
            const auto cosine = [](const float4 sine) { return metal::sqrt(metal::max(1.0F - sine * sine, FLT_EPSILON)); };
            const auto level = [&](const float4 run, const float4 sine) { return from.y + run * (before.y + sine) / (before.x + cosine(sine)); };
            const float4 half_sine = before.y + 0.5F * bent * gone;
            const float4 sine = before.y + bent * gone;
            const float4 rise = level(gone, sine);
            const bool4 reached = place >= from.x;
            return {metal::select(held.level, rise, reached),
                held.area + gone * (from.y + 4.0F * level(0.5F * gone, half_sine) + rise) / 6.0F,
                held.lean + gone * half_sine,
                held.power + gone * (before.y * before.y + bent * gone * (before.y + bent * gone / 3.0F)),
                held.girth + gone * (1.0F / before.x + 4.0F / cosine(half_sine) + 1.0F / cosine(sine)) / 6.0F,
                reached.y ? sine.y / cosine(sine).y : held.rate,
                reached.y ? (bent == 0.0F ? float2(from.x, extent) : float2(0.0F)) : held.flat};
        };
        const float4 ahead = metal::min(place - start.entry.x, 0.0F);
        const Section_run run = fold(steps, Formed_run{start, {float4(start.entry.y), ahead * start.entry.y, float4(0.0F), float4(0.0F), ahead, 0.0F, float2(0.0F)}}, [&](const uint index, const Formed_run held) {
            const Section_bend next = bend(int(index) + 1);
            const Section_run arc = passed(held.run, held.bend.entry, held.bend.exit.x, held.bend.before, held.bend.after);
            return Formed_run{next, passed(arc, held.bend.exit, next.entry.x, held.bend.after, held.bend.after)};
        }).run;

        const bool wide = width > finest * (repeating ? period : last.x - first.x);
        const auto mean = [&](const float4 sum) { return (sum.z - sum.x + (turns.z - turns.x) * (repeating ? sum.w : 0.0F)) / width; };
        const float lean = wide ? mean(run.lean) : 0.0F;
        const float lost = wide ? metal::max(mean(run.power) - lean * lean, 0.0F) : 0.0F;
        const float2 grade = across.slope;
        return {{across.mapped(scale * (wide ? mean(run.area) : run.level.y), wide ? (run.level.z - run.level.x) / width : run.rate), lost * float3(grade * grade, grade.x * grade.y)},
            scale * (run.girth.y + (repeating ? turns.y * run.girth.w : 0.0F)),
            wide ? mean(run.girth) : metal::length(float2(1.0F, run.rate)),
            float2(safe_div(place.y - run.flat.x, run.flat.y), scale * run.flat.y),
            scale * run.power.w};
    };
    return steps.count > 1U && scale > 0.0F ? formed() : Section_sample{{Dual<2>(0.0F), float3(0.0F)}, across.value, 1.0F, float2(0.0F), 0.0F};
}

// --- [PROFILES]

inline auto material_profile::operator()(const Surface_state held) const -> Surface_state {
    struct Fixing {
        Tooled_relief relief;
        float share;
        uint key;
    };

    const auto rolled = [&] {
        const float width = sheet[1];
        const Repeated_guide run = repeated_guide(straight_guide(held.site, angle), angle, float2(sheet), held.period);
        const auto side = [&](const float index) { return width * index + tolerance * normal_quantile(unit_draws(int4(run.address(float2(0.0F, index)), 0, 1), seed)).x; };
        const float place = run.guide.across.value;
        const float nearby = metal::floor(place / width);
        const float lane = nearby + float(place >= side(nearby + 1.0F)) - float(place < side(nearby));
        const float from = side(lane);
        const float course = sheet[0] > 0.0F ? metal::floor(run.guide.along.value / sheet[0]) : 0.0F;
        const Dual<2> across = (run.guide.across - from) * (width / (side(lane + 1.0F) - from));
        const Dual<2> down = run.guide.along - course * sheet[0];
        const uint4 words = hashed(int4(run.address(float2(course, lane)), 0, 0), seed);
        const Section_sample rib = section(across, 1.0F, pitch);

        const auto border = [](const Dual<2> inside, const float whole) { return inside.value < 0.5F * whole ? inside : inside - whole; };
        const Dual<2> end = lap[0] > 0.0F && sheet[0] > 0.0F ? border(down, sheet[0]) : Dual<2>(INFINITY);
        const Dual<2> edge = lap[1] > 0.0F ? border(across, width) : Dual<2>(INFINITY);
        const auto lapped = [&](const Dual<2> inside, const float over) { return metal::isfinite(inside.value) ? coverage(-inside) * coverage(inside - 1.5F * over, over) * gauge : Dual<2>(0.0F); };

        const auto buckled = [&] {
            const float flat = rib.flat.y;
            const Dual<2> share = across.mapped(rib.flat.x, 1.0F / flat);
            const Dual<2> held_down = share * (1.0F - share) * 4.0F;
            return undulating(run.guide, 2.0F * flat, buckle, branch(words.x, 1U)) * (held_down * held_down) * (canning * flat);
        };
        const Dual<2> canned = canning > 0.0F && rib.flat.y > 0.0F ? buckled() : Dual<2>(0.0F);

        const auto fastened = [&]() -> Fixing {
            const float support = metal::floor(down.value / fasteners.spacing);
            const float column = metal::rint((across.value / pitch - fasteners.place) / fasteners.stride);
            const uint4 own = hashed(int4(int(support), int(column), 0, 2), words.x);
            const float2 strayed = fasteners.wander * normal_quantile(unit_draws(own)).xy;
            const Dual<2> radius = length(down - (support + 0.5F) * fasteners.spacing - strayed.x, across - (column * fasteners.stride + fasteners.place) * pitch - strayed.y);
            return {fasteners.head(radius, fasteners.radius).relief, coverage(radius - fasteners.radius).value, own.x};
        };
        const Fixing fixed = fasteners.radius > 0.0F ? fastened() : Fixing{{Dual<2>(0.0F), float3(0.0F)}, 0.0F, 0U};

        const auto unrolled = [&](const uint axis, const float depth) { return float3(down.slope[axis], across.slope[axis] * rib.stretch, depth); };
        const Surface_location stock{float3(down.value + coil * unit_draws(words).x, rib.girth, held.stock.point.z), unrolled(0U, held.stock.dx.z), unrolled(1U, held.stock.dy.z)};
        const Dual<2> bared = max(-abs(end), -abs(edge));
        return worked(held, rib.relief + fixed.relief + Tooled_relief{lapped(end, lap[0]) + lapped(edge, lap[1]) + canned, float3(0.0F)})
            .with<&Surface_state::stock, &Surface_state::period, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(
                stock, float2(0.0F), max(held.edge, bared), fixed.share > 0.5F ? fixed.key : words.x, held.constituent + uint(fixed.share > 0.5F));
    };
    return pitch > 0.0F && sheet[1] > 0.0F ? rolled() : held;
}

// --- [SHAPES]

static inline auto outline_distance(const material_stamping stamping, const Dual<2> x, const Dual<2> y) -> Dual<2> {
    const float half_width = 0.5F * stamping.extent[1];
    const float half_length = metal::max(0.5F * stamping.extent[0], half_width);
    const float radius = metal::min(stamping.corner, half_width);
    const float core = half_width - radius;
    const float sector = math_tau / float(stamping.sides);
    const Dual<2> along = max(abs(x) - (half_length - half_width), 0.0F);
    const Dual<2> reached = x * (1.0F / half_length);
    const Dual<2> across = abs(y) + reached * reached * (stamping.taper * half_width);
    const float2 normal = bearing(sector * metal::rint(metal::precise::atan2(across.value, along.value) / sector));
    const Dual<2> beyond = along * normal.x + across * normal.y - core;
    const Dual<2> beside = abs(across * normal.x - along * normal.y) - core * metal::tan(0.5F * sector);
    return (beside.value > 0.0F ? length(beyond, beside) : beyond) - radius;
}

static inline auto outline_measure(const material_stamping stamping) -> float2 {
    const float width = stamping.extent[1];
    const float drawn = metal::max(stamping.extent[0] - width, 0.0F);
    const float radius = metal::min(stamping.corner, 0.5F * width);
    const float core = 0.5F * width - radius;
    const float around = 2.0F * core * float(stamping.sides) * metal::tan(M_PI_F / float(stamping.sides));
    const float narrowed = stamping.taper * width * (drawn + width) / 3.0F;
    return float2(metal::max(0.5F * core * around + around * radius + M_PI_F * radius * radius + drawn * width - narrowed, 0.0F), around + math_tau * radius + 2.0F * drawn);
}

inline auto material_stamping::operator()(const Surface_state held) const -> Surface_state {
    struct Stamped {
        Dual<2> outside;
        uint key;
    };

    const auto stamped = [&] {
        const float2 step(pitch);
        const Repeated_guide run = repeated_guide(straight_guide(held.stock, angle), angle, step, held.period, float2(2.0F));
        const float across = metal::floor(run.guide.across.value / step.y);
        const float members = float(Steps<material_most_bars>(metal::max(bars, 1U)).count);
        const Stamped nearest = fold(Steps<4>(), Stamped{Dual<2>(INFINITY), 0U}, [&](const uint index, const Stamped before) {
            const float row = across + float(index >> 1U);
            const float shift = metal::fract(stagger * row);
            const float column = metal::floor(run.guide.along.value / step.x - shift) + float(index & 1U);
            const uint4 words = hashed(int4(run.address(float2(column, row)), 0, 0), seed);
            const float2 strayed = tolerance * normal_quantile(unit_draws(words)).xy;
            const Dual<2> u = run.guide.along - (column + shift) * step.x - strayed.x;
            const Dual<2> v = run.guide.across - row * step.y - strayed.y;
            const float2 heading = bearing(turn + alternate * float((int(column) + int(row)) & 1));
            const Dual<2> beside = v * heading.x - u * heading.y;
            const float bar = metal::clamp(metal::rint(safe_div(beside.value, gap) + 0.5F * (members - 1.0F)), 0.0F, members - 1.0F);
            const Dual<2> outside = outline_distance(*this, u * heading.x + v * heading.y, beside - (bar - 0.5F * (members - 1.0F)) * gap);
            return outside.value < before.outside.value ? Stamped{outside, branch(words.x, uint(bar))} : before;
        });
        const Section_sample rim = section(nearest.outside, gauge);
        const float visible = noise_visibility(2.0F * held.stock.footprint() / metal::min(step.x, step.y));
        const float2 measure = outline_measure(*this) * (members / (step.x * step.y));
        const Dual<2> pressed = rim.relief.height * visible;

        const auto trodden = [&] {
            const Dual<2> path = saturate(undulating(run.guide, traffic, 1.0F, branch(seed, 1U)) * (0.5F / noise_deviation) + 0.5F);
            return (gauge - path * worn) * visible;
        };
        const Dual<2> crest = worn > 0.0F ? trodden() : Dual<2>(INFINITY);
        const float rubbed = worn > 0.0F ? metal::saturate((pressed.value - crest.value) / worn) : 0.0F;
        const float cut = open * metal::mix(metal::min(measure.x, 1.0F), coverage(nearest.outside).value, visible);
        auto surface = held.surface;
        surface.opacity *= 1.0F - cut;
        const float3 spread = rim.relief.spread * (visible * visible) + even_spread(held.stock, rim.power * measure.y * (1.0F - visible * visible));
        const Dual<2> edge = open > 0.0F ? max(held.edge, -nearest.outside) : held.edge;
        const uint element = open < 1.0F && nearest.outside.value < 0.0F ? nearest.key : held.element;
        return worked(held.with<&Surface_state::surface, &Surface_state::edge, &Surface_state::element, &Surface_state::wear>(surface, edge, element, metal::max(held.wear, rubbed)), {min(pressed, crest), spread});
    };
    return gauge > 0.0F && extent[1] > 0.0F ? stamped() : held;
}

// --- [MESHES]

static inline auto bent_wave(const Dual<2> phase, const float flattening) -> Dual<2> {
    const Dual<2> wave = cospi(phase * 2.0F);
    const float squared = flattening * flattening;
    const float gain = metal::sqrt(1.0F + squared);
    const float inverse = 1.0F / (1.0F + squared * wave.value * wave.value);
    const float root = metal::sqrt(inverse);
    return wave.mapped(gain * wave.value * root, gain * inverse * root, -3.0F * squared * wave.value * gain * inverse * inverse * root);
}

inline auto material_mesh::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint neighbors = 3U;

    struct Woven {
        Tooled_relief relief;
        float covered;
        Dual<2> edge;
        Surface_location stock;
        uint key;
        float clear;
        float4 distant;
    };

    const auto strand = [&](const uint index, const Woven before) {
        const material_mesh_direction way = directions[index / neighbors];
        const auto laid = [&]() -> Woven {
            const float2 module(way.wavelength, way.pitch);
            const Repeated_guide run = repeated_guide(straight_guide(held.stock, way.angle), way.angle, module, held.period, float2(1.0F, metal::max(metal::rint(safe_div(1.0F, way.advance)), 1.0F)));
            const float line = metal::rint(run.guide.across.value / way.pitch) + float(index % neighbors) - 1.0F;
            const uint4 words = hashed(int4(run.address(float2(0.0F, line)), int(index / neighbors), 0), seed);
            const float4 draws = unit_draws(words);
            const Dual<2> phase = run.guide.along * safe_div(1.0F, way.wavelength) + way.advance * line;
            const Dual<2> wave = way.wavelength > 0.0F ? bent_wave(phase, way.flattening) : Dual<2>(0.0F);
            const float slant = way.sway * safe_div(metal::dot(wave.slope, run.guide.along.slope), metal::length_squared(run.guide.along.slope));
            const float narrowing = metal::rsqrt(1.0F + slant * slant);
            const Dual<2> offset = (run.guide.across - line * way.pitch - way.tolerance * normal_quantile(draws).x - wave * way.sway) * narrowing;
            const Section_sample bar = way.section(offset, way.gauge);
            const Dual<2> outside = abs(offset) - 0.5F * way.gauge;
            const float cover = coverage(outside).value;
            const Dual<2> level = wave * way.crimp + bar.relief.height;

            const bool upper = cover > 0.0F && (before.covered <= 0.0F || level.value > before.relief.height.value);
            const float share = before.covered > 0.0F ? cover : 1.0F;
            const float steepest = way.sway * safe_div(math_tau, way.wavelength);
            const float filled = metal::min(way.gauge / way.pitch * metal::sqrt(1.0F + 0.5F * steepest * steepest), 1.0F);
            const float weight = index % neighbors == 1U ? filled : 0.0F;
            const float2 grade = run.guide.across.slope;
            const auto cutting = [&]() -> Surface_location {
                const float start = run.guide.along.value + coil * draws.y;
                const float2 lie = run.guide.along.slope / narrowing;
                return {float3(start, offset.value, 0.0F), float3(lie.x, offset.slope.x, 0.0F), float3(lie.y, offset.slope.y, 0.0F)};
            };
            return {upper ? Tooled_relief{mix(before.relief.height, level, share), metal::mix(before.relief.spread, bar.relief.spread, share)} : before.relief,
                metal::min(before.covered + cover, 1.0F),
                min(before.edge, outside),
                upper && share > 0.5F && coil > 0.0F ? cutting() : before.stock,
                upper && share > 0.5F ? words.x : before.key,
                before.clear * (1.0F - weight),
                before.distant + weight * float4(safe_div(bar.power, way.gauge) * float3(grade * grade, grade.x * grade.y), 1.0F)};
        };
        return way.gauge > 0.0F ? laid() : before;
    };
    const auto meshed = [&] {
        const Woven woven = fold(Steps<neighbors * material_mesh_directions>(), Woven{{Dual<2>(0.0F), float3(0.0F)}, 0.0F, Dual<2>(INFINITY), held.stock, held.element, 1.0F, float4(0.0F)}, strand);
        const float2 pitches(directions[0].gauge > 0.0F ? directions[0].pitch : INFINITY, directions[1].gauge > 0.0F ? directions[1].pitch : INFINITY);
        const float visible = noise_visibility(2.0F * held.stock.footprint() / metal::min(pitches.x, pitches.y));
        const Tooled_relief near = dimmed(woven.relief, visible);
        auto surface = held.surface;
        surface.opacity *= metal::mix(1.0F - woven.clear, woven.covered, visible);
        return worked(held.with<&Surface_state::surface, &Surface_state::edge>(surface, max(held.edge, woven.edge)), {near.height, near.spread + woven.distant.xyz * ((1.0F - visible * visible) / woven.distant.w)})
            .with<&Surface_state::stock, &Surface_state::element>(woven.stock, woven.key);
    };
    return directions[0].gauge > 0.0F || directions[1].gauge > 0.0F ? meshed() : held;
}

// --- [DENTS]

inline auto material_dents::operator()(const Surface_state held) const -> Surface_state {
    constexpr float bowl_power = 16.0F / 3.0F;
    const float mean_depth = depth * (1.0F - 0.5F * spread);
    const Tooled_relief level{Dual<2>(0.0F), float3(0.0F)};
    const auto sunk = [&](const Tooled_relief before, const Strewn<2> dent) {
        const Dual<2> inside = max(1.0F - dot(dent.local, dent.local), 0.0F);
        return before + Tooled_relief{inside * inside * (-2.0F * dent.radius * depth * (1.0F - spread * dent.draw.y)), float3(0.0F)};
    };
    const auto gathered = [&](const Tooled_relief before, const Tooled_relief drawn, const Strewn_level sieve) {
        return before + Tooled_relief{drawn.height * sieve.seen, even_spread(held.site, bowl_power * sieve.share * mean_depth * mean_depth * (1.0F - sieve.seen * sieve.seen))};
    };
    return share > 0.0F ? worked(held, strewn<2>(Strewing{.share = share, .size = size, .least = least}, held.site, seed, level, sunk, gathered)) : held;
}

// --- [WELDS]

inline auto material_weld::operator()(const Surface_state held) const -> Surface_state {
    constexpr float strokes = 4.0F;
    constexpr float native = 0.002F;

    struct Drop {
        Dual<2> rise;
        uint key;
    };

    const auto joined = [&] {
        const Repeated_guide run = repeated_guide(straight_guide(held.site, angle), angle, float2(0.0F, spacing), held.period);
        const Dual<2> place = run.guide.across - origin;
        const float line = spacing > 0.0F ? metal::rint(place.value / spacing) : 0.0F;
        const uint key = hashed(int4(run.address(float2(0.0F, line)), 0, 0), seed).x;
        const auto drift = [&](const uint stream, const float over) { return undulating({Dual<2>(0.5F * over), run.guide.along, false}, over, 1.0F, branch(key, stream)); };
        const Dual<2> swollen = exp(drift(1U, reach) * swelling);
        const Dual<2> across = (place - line * spacing - drift(2U, reach) * wander) / swollen;
        const Dual<2> toe = abs(across) - 0.5F * width;
        const Dual<2> bead = coverage(toe);

        const Dual<2> middle = across * (2.0F / width);
        const Dual<2> dome = max(1.0F - middle * middle, 0.0F);
        const Dual<2> trailing = run.guide.along + middle * middle * (0.5F * bow * width) + drift(3U, strokes * pitch) * (hand * pitch);
        const float stop = 1.0F - hand * unit_draws(hashed(int2(int(metal::floor(trailing.value / pitch)), 0), key)).x;
        const Tooled_relief wave = dimmed(ripple(trailing, pitch, pitch).relief, stop);
        const Tooled_relief body = crown(across, width).relief;
        const float bite = metal::saturate(drift(4U, reach).value * (0.5F / noise_deviation) + 0.5F);
        const Tooled_relief poured{body.height * (body.height.value < 0.0F ? bite : 1.0F) + wave.height * dome, body.spread + wave.spread * (dome.value * dome.value)};

        const float2 forward = bearing(angle);
        const float2 aside(-forward.y, forward.x);
        const Drop clean{Dual<2>(0.0F), key};
        const Drop drops = strewn<2>(Strewing{.share = spatter.share, .size = spatter.size, .least = spatter.least}, held.site, branch(key, 5U), clean,
            [&](const Drop before, const Strewn<2> drop) {
                const float from_bead = metal::max(metal::abs(across.value - metal::dot(aside, drop.local.value()) * drop.radius) - 0.5F * width, 0.0F);
                const float ball = 0.5F * (1.0F + spatter.height * spatter.height) / spatter.height;
                const auto beaded = [&] { return (sqrt(max(ball * ball - dot(drop.local, drop.local), 0.0F)) - (ball - spatter.height)) * drop.radius; };
                const Dual<2> rise = drop.draw.z < metal::exp(-from_bead / spatter.reach) ? beaded() : Dual<2>(0.0F);
                return rise.value > before.rise.value ? Drop{rise, drop.words.x} : before;
            },
            [](const Drop before, const Drop drawn, const Strewn_level sieve) { return drawn.rise.value * sieve.seen > before.rise.value ? Drop{drawn.rise * sieve.seen, drawn.key} : before; });

        const float bright = tint.shield > 0.0F ? metal::exp(-across.value * across.value / (tint.shield * tint.shield)) : 0.0F;
        const float oxide = tint.thickness > 0.0F ? tint.thickness * metal::exp(-metal::max(toe.value, 0.0F) / (tint.reach * swollen.value)) * (1.0F - bright) : 0.0F;
        const auto heated = [&] {
            auto surface = held.surface;
            surface.film_weight = metal::saturate(oxide / native);
            surface.film_thickness = oxide;
            surface.film_ior = tint.ior;
            return surface;
        };
        const bool filler = bead.value > 0.5F;
        const bool dropped = drops.rise.value > metal::max(poured.height.value, 0.0F);
        return worked(held.with<&Surface_state::surface>(oxide > held.surface.film_weight * held.surface.film_thickness ? heated() : held.surface), {max(poured.height, dropped ? drops.rise : poured.height), poured.spread})
            .with<&Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(
                max(held.edge, -abs(toe)), dropped ? drops.key : filler ? key : held.element, held.constituent + uint(filler || dropped));
    };
    return width > 0.0F ? joined() : held;
}

// --- [SHEETS]

inline auto material_sheet_metal::operator()(const Surface_state held) const -> Surface_state {
    return fold(Steps<material_dent_causes>(), held >> profile >> stamping >> mesh, [&](const uint index, const Surface_state formed) { return formed >> dents[index]; }) >> weld;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [SECTIONS]

PRESET material_section material_section_wire = {.corners = {{-0.5F, 0.0658F, 0.0F}, {0.0F, 1.9319F, 0.5F}, {0.5F, 0.0658F, 0.0F}}, .count = 3U};
PRESET material_section material_section_slit_strand = {.corners = {{-0.5F, -0.39F, 0.0F}, {0.5F, 0.39F, 0.0F}}, .count = 2U};
PRESET material_section material_section_rolled_strand = {.corners = {{-0.5F, -0.06F, 0.0F}, {-0.42F, 0.0F, 0.1F}, {0.42F, 0.0F, 0.1F}, {0.5F, -0.06F, 0.0F}}, .count = 4U};
PRESET material_section material_section_rollover = {.corners = {{0.0F, -0.12F, 0.0F}, {0.3F, 0.0F, 0.8F}}, .count = 2U};
PRESET material_section material_section_burr = {.corners = {{0.0F, 0.03F, 0.0F}, {0.03F, 0.06F, 0.02F}, {0.1F, 0.0F, 0.08F}}, .count = 3U};
PRESET material_section material_section_lug = {.corners = {{-1.0F, 1.0F, 1.2F}, {0.0F, 0.0F, 0.35F}}, .count = 2U};
PRESET material_section material_section_washer_head = {.corners = {{0.5F, 0.62F, 0.06F}, {0.53F, 0.17F, 0.04F}, {0.9F, 0.13F, 0.08F}, {1.0F, 0.0F, 0.05F}}, .count = 4U};
PRESET material_section material_section_crown = {.corners = {{-0.56F, 0.0F, 0.05F}, {-0.5F, -0.03F, 0.04F}, {0.0F, 0.42F, 0.64F}, {0.5F, -0.03F, 0.04F}, {0.56F, 0.0F, 0.05F}}, .count = 5U};
PRESET material_section material_section_flat_crown = {.corners = {{-0.54F, 0.0F, 0.05F}, {-0.5F, -0.008F, 0.04F}, {0.0F, 0.26F, 0.95F}, {0.5F, -0.008F, 0.04F}, {0.54F, 0.0F, 0.05F}}, .count = 5U};
PRESET material_section material_section_scallop = {.corners = {{0.0F, 0.0F, 0.0F}, {0.5F, 0.3F, 1.5F}}, .count = 2U};
PRESET material_section material_section_low_scallop = {.corners = {{0.0F, 0.0F, 0.0F}, {0.5F, 0.16F, 3.0F}}, .count = 2U};

// --- [PROFILES]

PRESET material_profile material_profile_corrugated = {
    .section = {.corners = {{0.0F, -0.006F, 0.0143F}, {0.0338667F, 0.0282F, 0.0143F}}, .count = 2U},
    .fasteners = {.head = material_section_washer_head, .radius = 0.0075F, .spacing = 1.2F, .stride = 3.0F, .place = 0.5F, .wander = 0.003F},
    .sheet = {3.6576F, 0.8128F}, .lap = {0.1524F, 0.06F}, .pitch = 0.0677333F, .gauge = 0.0006F, .angle = 1.5708F, .tolerance = 0.001F, .coil = 8.0F, .seed = 1U};

PRESET material_profile material_profile_shallow_corrugated = {
    .section = {.corners = {{0.0F, -0.00202F, 0.0175F}, {0.0338667F, 0.01472F, 0.0175F}}, .count = 2U},
    .fasteners = {.head = material_section_washer_head, .radius = 0.0075F, .spacing = 0.6096F, .stride = 3.0F, .place = 0.5F, .wander = 0.003F},
    .sheet = {3.6576F, 0.8128F}, .lap = {0.1524F, 0.06F}, .pitch = 0.0677333F, .gauge = 0.00046F, .angle = 1.5708F, .tolerance = 0.001F, .coil = 8.0F, .seed = 2U};

PRESET material_profile material_profile_trapezoidal = {
    .section = {.corners = {{0.01257F, 0.03175F, 0.003F}, {0.04194F, 0.0F, 0.003F}, {0.09215F, 0.0F, 0.003F}, {0.0971F, 0.00476F, 0.003F}, {0.1061F, 0.00476F, 0.003F}, {0.11105F, 0.0F, 0.003F}, {0.19375F, 0.0F, 0.003F}, {0.1987F, 0.00476F, 0.003F}, {0.2077F, 0.00476F, 0.003F}, {0.21265F, 0.0F, 0.003F}, {0.26286F, 0.0F, 0.003F}, {0.29223F, 0.03175F, 0.003F}}, .count = 12U},
    .fasteners = {.head = material_section_washer_head, .radius = 0.0075F, .spacing = 1.524F, .stride = 1.0F, .place = 0.22F, .wander = 0.004F},
    .sheet = {6.096F, 0.9144F}, .lap = {0.1524F, 0.0381F}, .pitch = 0.3048F, .gauge = 0.00046F, .angle = 1.5708F, .tolerance = 0.0015F, .canning = 0.006F, .buckle = 1.2F, .coil = 8.0F, .seed = 3U};

PRESET material_profile material_profile_standing_seam = {
    .section = {.corners = {{-0.004F, 0.0F, 0.0015F}, {-0.003F, 0.038F, 0.0008F}, {0.008F, 0.038F, 0.0008F}, {0.009F, 0.0F, 0.0015F}}, .count = 4U},
    .sheet = {0.0F, 0.403F}, .pitch = 0.403F, .gauge = 0.0007F, .angle = 1.5708F, .tolerance = 0.0015F, .canning = 0.007F, .buckle = 0.9F, .coil = 8.0F, .seed = 4U};

PRESET material_profile material_profile_tall_seam = {
    .section = {.corners = {{-0.004F, 0.0F, 0.0025F}, {-0.003F, 0.0508F, 0.0008F}, {0.01F, 0.0508F, 0.0008F}, {0.011F, 0.0F, 0.0025F}}, .count = 4U},
    .sheet = {0.0F, 0.4064F}, .pitch = 0.4064F, .gauge = 0.0006F, .angle = 1.5708F, .tolerance = 0.0015F, .canning = 0.005F, .buckle = 1.1F, .coil = 8.0F, .seed = 5U};

// --- [STAMPINGS]

PRESET material_stamping material_stamping_five_bar = {
    .section = material_section_lug, .gauge = 0.0015F, .pitch = {0.04F, 0.04F}, .extent = {0.03F, 0.0045F}, .corner = 0.00225F, .taper = 0.35F, .angle = 0.7854F, .alternate = 1.5708F, .gap = 0.0075F, .worn = 1.5e-4F, .traffic = 0.6F, .sides = 4U, .bars = 5U, .seed = 1U};

PRESET material_stamping material_stamping_diamond = {
    .section = material_section_lug, .gauge = 0.0014F, .pitch = {0.0254F, 0.0254F}, .extent = {0.0286F, 0.0075F}, .corner = 0.00375F, .taper = 0.85F, .turn = 0.7854F, .alternate = 1.5708F, .worn = 1.5e-4F, .traffic = 0.6F, .sides = 4U, .bars = 1U, .seed = 2U};

PRESET material_stamping material_stamping_round_holes = {
    .section = material_section_rollover, .gauge = 0.0015F, .pitch = {0.009525F, 0.0082489F}, .extent = {0.00635F, 0.00635F}, .corner = 0.003175F, .stagger = 0.5F, .open = 1.0F, .tolerance = 3.0e-5F, .traffic = 1.0F, .sides = 6U, .bars = 1U, .seed = 3U};

PRESET material_stamping material_stamping_slots = {
    .section = material_section_rollover, .gauge = 0.0015F, .pitch = {0.022225F, 0.009525F}, .extent = {0.01905F, 0.00635F}, .corner = 0.003175F, .stagger = 0.5F, .open = 1.0F, .tolerance = 3.0e-5F, .traffic = 1.0F, .sides = 4U, .bars = 1U, .seed = 4U};

PRESET material_stamping material_stamping_hexagons = {
    .section = material_section_burr, .gauge = 0.0015F, .pitch = {0.01031875F, 0.0089363F}, .extent = {0.00714375F, 0.00714375F}, .corner = 0.0002F, .stagger = 0.5F, .open = 1.0F, .tolerance = 3.0e-5F, .traffic = 1.0F, .sides = 6U, .bars = 1U, .seed = 5U};

// --- [MESHES]

PRESET material_mesh material_mesh_woven = {
    .directions = {{.section = material_section_wire, .gauge = 0.003048F, .pitch = 0.015748F, .wavelength = 0.031496F, .advance = 0.5F, .crimp = 0.001524F, .tolerance = 0.0002F},
        {.section = material_section_wire, .gauge = 0.003048F, .pitch = 0.015748F, .angle = 1.5708F, .wavelength = 0.031496F, .advance = 0.5F, .crimp = -0.001524F, .tolerance = 0.0002F}},
    .coil = 4.0F, .seed = 1U};

PRESET material_mesh material_mesh_expanded = {
    .directions = {{.section = material_section_slit_strand, .gauge = 0.00381F, .pitch = 0.0117221F, .wavelength = 0.0508F, .advance = 0.5F, .sway = 0.003956F, .crimp = -0.0014859F, .flattening = 0.8F}},
    .seed = 2U};

PRESET material_mesh material_mesh_flattened = {
    .directions = {{.section = material_section_rolled_strand, .gauge = 0.004191F, .pitch = 0.0117221F, .wavelength = 0.05334F, .advance = 0.5F, .sway = 0.0037656F, .flattening = 0.8F}},
    .seed = 3U};

// --- [DENTS]

PRESET material_dents material_dents_hail = {.share = 0.012F, .size = 0.028F, .least = 0.35F, .depth = 0.03F, .spread = 0.7F, .seed = 1U};
PRESET material_dents material_dents_footfall = {.share = 0.02F, .size = 0.12F, .least = 0.5F, .depth = 0.011F, .spread = 0.7F, .seed = 2U};

// --- [WELDS]

PRESET material_weld material_weld_gas_metal_arc = {
    .crown = material_section_crown, .ripple = material_section_scallop,
    .tint = {.thickness = 0.1F, .reach = 0.008F, .ior = 2.5F},
    .spatter = {.share = 0.008F, .size = 0.0016F, .least = 0.2F, .height = 0.6F, .reach = 0.02F},
    .width = 0.008F, .origin = 0.1F, .pitch = 0.0013F, .hand = 0.35F, .bow = 0.7F, .wander = 0.0006F, .swelling = 0.12F, .reach = 0.06F, .seed = 1U};

PRESET material_weld material_weld_gas_tungsten_arc = {
    .crown = material_section_flat_crown, .ripple = material_section_low_scallop,
    .tint = {.thickness = 0.095F, .reach = 0.007F, .shield = 0.0022F, .ior = 2.5F},
    .width = 0.005F, .origin = 0.1F, .pitch = 0.001F, .hand = 0.15F, .bow = 0.55F, .wander = 0.0002F, .swelling = 0.05F, .reach = 0.05F, .seed = 2U};

PRESET material_weld material_weld_stick = {
    .crown = material_section_crown, .ripple = material_section_scallop,
    .tint = {.thickness = 0.12F, .reach = 0.01F, .ior = 2.5F},
    .spatter = {.share = 0.02F, .size = 0.0026F, .least = 0.15F, .height = 0.65F, .reach = 0.03F},
    .width = 0.011F, .origin = 0.1F, .pitch = 0.0024F, .hand = 0.8F, .bow = 1.0F, .wander = 0.0014F, .swelling = 0.25F, .reach = 0.04F, .seed = 3U};

// --- [SHEETS]

PRESET material_sheet_metal material_sheet_metal_corrugated_roof = {.profile = material_profile_corrugated, .dents = {material_dents_hail}};
PRESET material_sheet_metal material_sheet_metal_trapezoidal_roof = {.profile = material_profile_trapezoidal, .dents = {material_dents_hail, material_dents_footfall}};
PRESET material_sheet_metal material_sheet_metal_seamed_roof = {.profile = material_profile_standing_seam, .dents = {material_dents_hail, material_dents_footfall}};
PRESET material_sheet_metal material_sheet_metal_perforated_cladding = {.profile = material_profile_shallow_corrugated, .stamping = material_stamping_round_holes};
PRESET material_sheet_metal material_sheet_metal_welded_floor = {.stamping = material_stamping_five_bar, .weld = material_weld_gas_metal_arc};
