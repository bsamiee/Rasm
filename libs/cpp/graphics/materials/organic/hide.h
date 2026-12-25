#pragma once

#include "../layouts/units.h"
#include "../structure/fractures.h"
#include "../structure/nap.h"
#include "../structure/strands.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_follicle_kinds = 2, material_follicle_members = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_pelt {
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the spine");
    float spine PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Distance of the spine from the origin");
    float breadth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from the spine at which the skin is halfway to its flank, 0 for one skin all over") USUAL(0.05F, 0.6F);
    float flank PARAMETER(parameter_unit_one, -0.9F, 8.0F, "Width a cell gains from spine to flank, over its width at the spine") USUAL(-0.7F, 2.0F);
    float stretch PARAMETER(parameter_unit_one, -0.5F, 1.0F, "Elongation along the spine");
    float drift PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the lie of the skin strays from the spine over one region");
    float region PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of a region of the animal") USUAL(0.05F, 0.6F);
#ifdef __METAL_VERSION__
    auto mapped(const struct Surface_location at, const uint seed) const -> struct Surface_location;
#endif
} material_pelt;

typedef struct material_creases {
    material_fractures lines MEANING("Order the creases formed in, each ending on an older one, their opening being the width of a crease");
    float steepness PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Depth of a crease over half its width, none at 0 and a ridge below it") USUAL(0.1F, 1.5F);
    float fullness PARAMETER(parameter_unit_one, 0.25F, 8.0F, "Section of a cell, a cushion with sharp creases below 1 and a plate with steep sides above it") USUAL(0.7F, 3.0F);
    float ending PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Slope at which a crease runs out toward an older one that stayed shut") USUAL(0.02F, 0.5F);
    float strain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far bending opened the skin along these creases");
} material_creases;

typedef struct ROLE(finish, 0.05F) material_emboss {
    material_units tiles MEANING("Grid engraved in the plate, none at a module of 0");
    material_creases creases MEANING("Creases engraved in it");
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief below that the press irons out");
    STAGE
} material_emboss;

typedef struct material_follicles {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.00001F, 1.0F, "Distance between groups of hairs along the spine and across it") USUAL(0.0002F, 0.02F);
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of groups from their rows");
    uint32_t members PARAMETER(parameter_unit_one, 0, material_follicle_members, "Hairs in a group, 0 for bare skin");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance between hairs of a group");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "A group stands in a row across the spine at 0 and in a ring at 1");
    float closed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hairs that left no open mouth");
    float radius PARAMETER(parameter_unit_meter, 0.000001F, 0.02F, "Median radius of a mouth") USUAL(0.00002F, 0.001F);
    float radius_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of that radius");
    float slant PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Length a mouth gains along the spine over its width, as hairs leave the skin at an angle");
    float depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth of a mouth over its radius");
    float nodule PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of the raised skin around a mouth, 0 for none");
    float rise PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Height of that skin over its radius");
    float lean PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance of the mouth from the middle of it, over its radius, along the spine");
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the raised skin loses against the field");
} material_follicles;

typedef struct ROLE(finish, 0.05F) material_sueding {
    material_nap nap MEANING("How the raised fibers lie");
    material_strands fibers MEANING("Bundles of fiber thick enough to see one by one");
    float sanding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grain ground away before the fibers rise, all of it on a split");
    STAGE
} material_sueding;

typedef struct ROLE(substance, 0.1F) material_hide {
    material_constituent body MEANING("Tanned fiber before any dye");
    material_pelt anatomy;
    material_creases folds MEANING("Creases bending left");
    material_creases grain MEANING("Creases the skin grew with");
    material_follicles follicles MEANING("Coarse hairs, then fine ones")[material_follicle_kinds];
    material_strands scars MEANING("Healed cuts, where no grain grew back");
    material_sueding sueding;
    float uptake PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Porosity of open creases and follicles above that of the domes");
    float matting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss creases and follicles lose against the domes");
    uint32_t seed MEANING("Draw of the hide");
    STAGE
} material_hide;

typedef struct material_marking {
    simd_float4 color COLOR("Color of the marked scales, linear Rec.709, and the strength of the marking");
    simd_float4 rim COLOR("Color of the scales beside them, and its strength");
    material_fractures figure MEANING("Network the marking follows");
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the marking, 0 for none");
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the rim");
    float scatter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of the border from scale to scale");
} material_marking;

typedef struct ROLE(substance, 0.2F) material_reptile {
    material_constituent plate MEANING("Horn of a scale");
    material_constituent hinge MEANING("Bare skin between scales");
    material_pelt anatomy;
    material_units scales MEANING("Rows of scales, their joint being the bare skin");
    material_creases wrinkles MEANING("Creases on the face of a scale");
    material_marking marking;
    float keel PARAMETER(parameter_unit_meter, -0.02F, 0.02F, "Height of a ridge along the middle of a scale, a slit below 0");
    float keel_width PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Width of that ridge");
    float organ PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Radius of the sense organ near the rear of a scale, 0 for none");
    float organ_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the scales that carry one");
    float shading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a scale loses toward its rim");
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between scales");
    uint32_t seed MEANING("Draw of the animal");
    STAGE
} material_reptile;

#ifdef __METAL_VERSION__

#include "../../shading/procedural.h"

struct Creased {
    Dual<2> depth;
    Dual<2> edge = -INFINITY;
    Dual<2> most = INFINITY;
    float openness = 0.0F;
    float seen = 1.0F;
    uint element = 0U;
};

struct Haired {
    Dual<2> height;
    float openness = 0.0F;
    float raised = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PELT]

inline auto material_pelt::mapped(const Surface_location at, const uint seed) const -> Surface_location {
    const Wander lie = drift > 0.0F ? wander<3U>(at.point, region, 0.7F, 1.0F, at.footprint(), seed) : Wander{float4(0.0F), metal::matrix<float, 3, 4>(0.0F)};
    const float2 forward = bearing(heading);
    const auto lane = [&](const float2 axis) {
        const float4 across(drift * axis, 0.0F, 0.0F);
        const float3 bent(metal::dot(lie.rate[0], across), metal::dot(lie.rate[1], across), metal::dot(lie.rate[2], across));
        return Dual<2>(metal::dot(at.point.xy, axis) + metal::dot(lie.shift, across), at.differential(float3(axis, 0.0F) + bent));
    };
    const auto widened = [&](const Dual<2> across) {
        const float whole = 1.0F + flank;
        const float root = metal::sqrt(whole);
        const float t = across.value / breadth;
        return across.mapped(breadth * (t + flank * metal::atan(t * root) / root) / whole, (1.0F + t * t) / (1.0F + whole * t * t));
    };
    const Dual<2> along = lane(forward) * (1.0F / (1.0F + stretch));
    const Dual<2> beside = (lane(float2(-forward.y, forward.x)) - spine) * metal::sqrt(1.0F + stretch);
    const Dual<2> across = breadth > 0.0F ? widened(beside) : beside;
    return {float3(along.value, across.value, at.point.z), float3(along.slope.x, across.slope.x, at.dx.z), float3(along.slope.y, across.slope.y, at.dy.z)};
}

// --- [CREASES]

static inline auto creased(const material_creases set, const Surface_location at) -> Creased {
    const Fracture_frame frame = framed(set.lines, at);
    const float pixel = at.footprint();
    const auto met = [&](const Fracture found, const Creased held) {
        const float open = openness(set.lines, frame, found.name);
        const float standard = normal_quantile(unit_draws(uint2(found.name << 16U)).x);
        const float reach = metal::max(metal::min(0.5F * found.opening * lognormal(set.lines.aperture_spread, standard), found.limit), FLT_MIN);
        const Dual<2> distance = frame.measured(found.distance, found.gradient);
        const Dual<2> peak = min(open * metal::abs(set.steepness) * reach, held.most);
        const Dual<2> blurred = sqrt(distance * distance + 0.25F * pixel * pixel);
        const Dual<2> section = exp(-powr(blurred * (1.0F / reach), set.fullness));
        const Dual<2> fallen = peak * section;
        return Creased{max(held.depth, fallen), open > 0.5F ? max(held.edge, -distance) : held.edge, min(held.most, peak + distance * set.ending), metal::max(held.openness, open * section.value)};
    };
    const Divided<Creased> grown = set.lines.divisions > 0U ? network(set.lines, frame, Creased{}, met) : Divided<Creased>{Piece{}, Creased{}};
    const Creased whole = fold(Steps<material_fracture_sheets>(set.lines.sheets), grown.state, [&](const uint generation, const Creased held) {
        return sheets(set.lines, frame, generation, Creased{held.depth, held.edge, INFINITY, held.openness}, met);
    });
    const float finest = metal::sqrt(set.lines.spacing[0] * set.lines.spacing[1] * metal::exp2(-float(set.lines.divisions)));
    const float seen = noise_visibility(pixel / finest);
    Dual<2> depth = whole.depth;
    depth.slope_variance = set.steepness * set.steepness * set.lines.share * metal::min(set.lines.aperture / finest, 1.0F) * (1.0F - seen) * pixel * pixel;
    return {set.steepness < 0.0F ? -depth : depth, whole.edge, whole.most, whole.openness, seen, grown.piece.identity};
}

inline auto material_emboss::operator()(const Surface_state held) const -> Surface_state {
    const float kept = 1.0F - flattening;
    const Surface_state ironed = held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores>(held.height * kept, held.coat * kept, held.pores * kept);
    const auto tiled = [&] {
        const Surface_state laid = tiles(held.with<&Surface_state::height, &Surface_state::coat>(Dual<2>(), Dual<2>()));
        return ironed.raised(laid.height).with<&Surface_state::edge, &Surface_state::element>(laid.edge, laid.element);
    };
    const auto engraved = [&](const Surface_state pressed) {
        const Creased found = creased(creases, held.stock);
        return pressed.raised(-found.depth).with<&Surface_state::pores, &Surface_state::edge>(metal::max(pressed.pores, found.openness), max(pressed.edge, found.edge));
    };
    const Surface_state pressed = metal::all(tiles.module > 0.0F) ? tiled() : flattening > 0.0F ? ironed : held;
    return creases.steepness != 0.0F ? engraved(pressed) : pressed;
}

// --- [FOLLICLES]

struct Grid_place {
    Dual<2> x;
    Dual<2> y;
    float4 draw;
};

static inline auto gridded(const Surface_location at, const float2 pitch, const float stagger, const float turn, const uint seed) -> Grid_place {
    const Strand_guide rows = straight_guide(at, turn);
    const float row = metal::floor(rows.across.value / pitch.y);
    const float shift = metal::fract(stagger * row);
    const float column = metal::floor(rows.along.value / pitch.x - shift);
    return {rows.along - (column + shift + 0.5F) * pitch.x, rows.across - (row + 0.5F) * pitch.y, unit_draws(hashed(int4(int(column), int(row), 0, 0), seed))};
}

static inline auto haired(const material_follicles set, const Surface_location at, const uint seed) -> Haired {
    const float2 pitch(set.pitch);
    const float2 place = at.point.xy / pitch;
    const float pixel = at.footprint();
    const float widest = metal::max(set.nodule, set.radius * (1.0F + set.slant));
    const float seen = noise_visibility(0.5F * pixel / widest);
    const int row = int(metal::floor(place.y)) - 1;
    const auto grouped = [&](const uint index, const Haired before) {
        const int2 line(0, row + int(index / 3U));
        const float shift = 0.5F * float(line.y & 1);
        const int2 cell(int(metal::floor(place.x - shift)) - 1 + int(index % 3U), line.y);
        const uint4 words = hashed(int4(cell, 0, 0), seed);
        const float4 draw = unit_draws(words);
        const float2 middle = float2(cell) + float2(shift, 0.0F) + 0.5F + set.irregularity * (draw.xy - 0.5F);
        return fold(Steps<material_follicle_members>(set.members), before, [&](const uint member, const Haired held) {
            const float4 own = unit_draws(pcg(words + member));
            const float count = float(set.members);
            const float rank = float(member) - 0.5F * (count - 1.0F);
            const float2 lined(-0.35F * metal::abs(rank), rank);
            const float2 ringed = bearing(math_tau * (draw.z + float(member) / count)) * (0.5F / metal::sin(M_PI_F / metal::max(count, 2.0F)));
            const float2 center = middle * pitch + set.spacing * (metal::mix(lined, ringed, set.gathering) + 0.25F * set.irregularity * (own.xy - 0.5F));
            const float size = lognormal(set.radius_spread, normal_quantile(own.z));
            const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F)) - center.x;
            const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F)) - center.y;
            const auto mound = [&](const Dual<2> along, const float2 radii) {
                const Dual<2> squared = along * along * (1.0F / (radii.x * radii.x)) + y * y * (1.0F / (radii.y * radii.y));
                return exp(-(squared * squared));
            };
            const auto grown = [&] {
                const float radius = set.radius * size;
                const float swelling = set.nodule * size;
                const Dual<2> swollen = swelling > 0.0F ? mound(x, float2(1.0F + 0.25F * set.slant, 1.0F) * swelling) : Dual<2>();
                const Dual<2> mouth = mound(x + set.lean * swelling, float2(1.0F + set.slant, 1.0F) * radius);
                return Haired{held.height + swollen * (set.rise * swelling) - mouth * (set.depth * radius), metal::max(held.openness, mouth.value), metal::max(held.raised, swollen.value)};
            };
            return own.w >= set.closed && metal::length(float2(x.value, y.value)) < 2.0F * widest * size ? grown() : held;
        });
    };
    const Haired found = seen > 0.0F ? fold(Steps<9U>(), Haired{}, grouped) : Haired{};
    const float steep = float(set.members) * (1.0F - set.closed) * M_PI_F * widest * widest / (pitch.x * pitch.y) * (set.depth * set.depth + set.rise * set.rise);
    Dual<2> height = found.height * seen;
    height.slope_variance = steep * (1.0F - seen * seen) * pixel * pixel;
    return {height, found.openness * seen, found.raised * seen};
}

// --- [HIDE]

inline auto material_sueding::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state napped = nap(held);
    const auto raised = [&] {
        const Strand_sample found = fibers(straight_guide(held.stock, nap.direction));
        return napped.raised(found.height).with<&Surface_state::surface>(roughened(napped.surface, found.spread, held.stock));
    };
    return fibers.density > 0.0F ? raised() : napped;
}

inline auto material_hide::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location skin = anatomy.mapped(held.stock, branch(seed, 0U));
    const Creased bent = folds.steepness != 0.0F ? creased(folds, skin) : Creased{};
    const Creased cells = grain.steepness != 0.0F ? creased(grain, skin) : Creased{};
    const metal::array<material_follicles, material_follicle_kinds> kinds{{follicles[0], follicles[1]}};
    const Haired hairs = fold(Steps<material_follicle_kinds>(), Haired{}, [&](const uint kind, const Haired before) {
        const auto next = [&] {
            const Haired found = haired(kinds[kind], skin, branch(seed, 1U + kind));
            return Haired{before.height + found.height, metal::max(before.openness, found.openness), metal::max(before.raised, found.raised * kinds[kind].stain)};
        };
        return kinds[kind].members > 0U ? next() : before;
    });
    const Strand_sample healed = scars.density > 0.0F ? scars(straight_guide(skin, 0.0F)) : empty_strands();

    const float left = healed.clear * (1.0F - sueding.sanding);
    const float open = metal::max3(bent.openness, cells.openness, hairs.openness) * left;
    auto surface = surfaced(body, held.surface);
    surface.base.rgb *= 1.0F - hairs.raised * left;
    surface.subsurface.rgb *= 1.0F - hairs.raised * left;
    surface.roughness = 1.0F - (1.0F - body.roughness) * (1.0F - matting * open);
    return held.raised((hairs.height - bent.depth - cells.depth) * left + healed.height)
               .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear, &Surface_state::edge>(
                   surface, metal::mix(1.0F - uptake, 1.0F, metal::max(open, sueding.sanding)), metal::max(folds.strain * bent.openness, grain.strain * cells.openness) * left, max(cells.edge, bent.edge))
           >> sueding;
}

// --- [REPTILE]

static inline auto marked(const material_marking marking, const float3 color, const Surface_location middle, const float4 draw) -> float3 {
    const float strayed = marking.scatter * normal_quantile(draw.x);
    const material_creases figure{.lines = marking.figure, .steepness = 1.0F, .fullness = 1.0F};
    const float distance = strayed - creased(figure, middle).edge.value;
    const float inside = float(distance < 0.5F * marking.band);
    const float beside = float(distance < 0.5F * marking.band + marking.rim_width) - inside;
    return metal::mix(metal::mix(color, marking.color.rgb, inside * marking.color.a), marking.rim.rgb, beside * marking.rim.a);
}

inline auto material_reptile::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location skin = anatomy.mapped(held.stock, branch(seed, 0U));
    const Laid_unit unit = scales.laid(held.with<&Surface_state::site>(skin));
    const Surface_location stock = unit.state.stock;
    const float4 draw = unit_draws(pcg(uint4(unit.state.element, seed, 1U, 0U)));
    const Dual<2> x(unit.local.x, float2(stock.dx.x, stock.dy.x));
    const Dual<2> y(unit.local.y, float2(stock.dx.y, stock.dy.y));
    const auto gauss = [](const Dual<2> across, const float width) { return exp(-(across * across) * (1.0F / (width * width))); };
    const auto sensed = [&] {
        constexpr float2 rearward(0.72F, 0.25F);
        const float2 center = unit.half_extent * float2(rearward.x, rearward.y * (2.0F * draw.y - 1.0F));
        return gauss(length(x - center.x, y - center.y), organ) * -organ;
    };
    const Dual<2> ridge = keel != 0.0F ? gauss(y, keel_width) * keel : Dual<2>();
    const Dual<2> sense = organ > 0.0F && draw.z < organ_share ? sensed() * 0.5F : Dual<2>();
    const Creased lined = wrinkles.steepness != 0.0F ? creased(wrinkles, stock) : Creased{};

    const float shade = metal::exp(variety * normal_quantile(draw.w)) * (1.0F - shading * metal::exp(unit.state.edge.value / (0.25F * metal::min(unit.half_extent.x, unit.half_extent.y))));
    const float3 horn = plate.color.rgb * shade;
    const Surface_location middle{float3(stock.point.xy - unit.local, 0.0F), stock.dx, stock.dy};
    auto scale = surfaced(plate, held.surface);
    scale.base.rgb = marking.band > 0.0F ? marked(marking, horn, middle, draw) : horn;
    scale.subsurface.rgb = scale.base.rgb;
    const Surface_state formed = unit.state.raised(ridge + sense - lined.depth).with<&Surface_state::surface, &Surface_state::pores>(scale, lined.openness);
    const Surface_state bare = unit.bed.with<&Surface_state::surface, &Surface_state::pores, &Surface_state::constituent>(surfaced(hinge, held.surface), 1.0F, held.constituent + 1U);
    return unit.filled(formed, bare).with<&Surface_state::site, &Surface_state::stock, &Surface_state::period>(held.site, held.stock, held.period);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [CREASES]

PRESET material_fracture_walls material_fracture_walls_grain = {.amplitude = 0.0005F, .reach = 0.006F, .hurst = 0.7F, .ductility = 1.0F};
PRESET material_fracture_walls material_fracture_walls_fold = {.amplitude = 0.004F, .reach = 0.03F, .hurst = 0.8F, .ductility = 1.0F};

PRESET material_creases material_creases_pebble = {
    .lines = {.walls = material_fracture_walls_grain, .spacing = {0.028F, 0.05F}, .turn = 0.45F, .spread = 0.5F, .bend = 0.4F, .share = 1.0F, .aperture = 0.0007F, .aperture_spread = 0.25F, .scaling = 0.3F, .zone = 0.06F, .zoning = 0.35F, .divisions = 9U, .division = 0.9F, .seed = 1U},
    .steepness = 0.8F, .fullness = 0.9F, .ending = 0.3F, .strain = 0.25F
};
PRESET material_creases material_creases_fine = {
    .lines = {.walls = material_fracture_walls_grain, .spacing = {0.02F, 0.035F}, .turn = 0.6F, .spread = 0.5F, .bend = 0.3F, .share = 0.9F, .aperture = 0.00024F, .aperture_spread = 0.4F, .scaling = 0.2F, .zone = 0.05F, .zoning = 0.5F, .divisions = 10U, .division = 0.95F, .seed = 2U},
    .steepness = 0.35F, .fullness = 0.9F, .ending = 0.1F, .strain = 0.1F
};
PRESET material_creases material_creases_long = {
    .lines = {.walls = material_fracture_walls_grain, .spacing = {0.012F, 0.04F}, .turn = 0.3F, .spread = 0.6F, .bend = 0.4F, .share = 0.8F, .aperture = 0.0005F, .aperture_spread = 0.4F, .scaling = 0.4F, .bias = 0.4F, .zone = 0.05F, .zoning = 0.4F, .divisions = 8U, .division = 0.9F, .seed = 3U},
    .steepness = 0.45F, .fullness = 1.1F, .ending = 0.12F, .strain = 0.3F
};
PRESET material_creases material_creases_folded = {
    .lines = {.walls = material_fracture_walls_fold, .spacing = {0.03F, 0.075F}, .orientation = {1.3F, 0.0F, 0.0F}, .turn = 0.35F, .spread = 0.6F, .bend = 0.5F, .share = 0.25F, .aperture = 0.0006F, .aperture_spread = 0.5F, .scaling = 0.3F, .zone = 0.05F, .zoning = 1.8F, .divisions = 9U, .division = 0.9F, .seed = 4U},
    .steepness = 0.3F, .fullness = 0.9F, .ending = 0.03F, .strain = 1.0F
};
PRESET material_creases material_creases_horn = {
    .lines = {.walls = material_fracture_walls_grain, .spacing = {0.003F, 0.012F}, .turn = 0.2F, .spread = 0.8F, .bend = 0.5F, .share = 0.4F, .aperture = 0.0002F, .aperture_spread = 0.5F, .scaling = 0.4F, .zone = 0.01F, .zoning = 1.0F, .divisions = 4U, .division = 0.8F, .seed = 5U},
    .steepness = 0.12F, .fullness = 1.0F, .ending = 0.03F
};

PRESET material_emboss material_emboss_haircell = {.creases = material_creases_fine, .flattening = 0.6F};
PRESET material_emboss material_emboss_saffiano = {
    .tiles = {.cell = material_cell_stack, .module = {0.0011F, 0.0011F}, .tolerance = {.tilt = {0.02F, 0.02F}}, .edge = {.width = 0.00035F, .depth = 0.00006F, .fullness = 2.0F, .corner = 0.00012F}, .joint = {.width = {0.00012F, 0.00012F}, .recess = 0.0001F, .fullness = 2.0F}, .angle = 0.7854F, .turns = 1U, .seed = 1U},
    .flattening = 0.9F
};

// --- [FOLLICLES]

PRESET material_follicles material_follicles_cattle = {.pitch = {0.00023F, 0.00019F}, .irregularity = 0.5F, .members = 1U, .closed = 0.05F, .radius = 0.00002F, .radius_spread = 0.3F, .slant = 0.6F, .depth = 1.2F};
PRESET material_follicles material_follicles_goat_coarse = {.pitch = {0.00074F, 0.00062F}, .irregularity = 0.35F, .members = 3U, .spacing = 0.00014F, .radius = 0.00002F, .radius_spread = 0.2F, .slant = 0.8F, .depth = 1.5F};
PRESET material_follicles material_follicles_goat_fine = {.pitch = {0.00074F, 0.00062F}, .irregularity = 0.35F, .members = 7U, .spacing = 0.00006F, .radius = 0.000011F, .radius_spread = 0.2F, .slant = 0.6F, .depth = 1.2F};
PRESET material_follicles material_follicles_pig = {.pitch = {0.0042F, 0.0036F}, .irregularity = 0.4F, .members = 3U, .spacing = 0.0011F, .gathering = 1.0F, .closed = 0.07F, .radius = 0.00017F, .radius_spread = 0.3F, .slant = 0.5F, .depth = 0.9F, .nodule = 0.0004F, .rise = 0.05F};
PRESET material_follicles material_follicles_ostrich = {.pitch = {0.0145F, 0.0128F}, .irregularity = 0.35F, .members = 1U, .closed = 0.03F, .radius = 0.0007F, .radius_spread = 0.15F, .depth = 0.5F, .nodule = 0.0025F, .rise = 0.15F, .lean = 0.35F, .stain = 0.45F};

// --- [SUEDING]

PRESET material_sueding material_sueding_suede = {
    .nap = material_nap_suede,
    .fibers = {.length = 0.0006F, .length_spread = 0.8F, .width = 0.00005F, .width_spread = 0.6F, .depth = 0.00003F, .depth_spread = 0.6F, .curvature_spread = 1800.0F, .orientation_spread = 1.6F, .density = 2.2F, .density_spread = 0.8F, .taper = 0.8F, .seed = 4U},
    .sanding = 1.0F
};
PRESET material_sueding material_sueding_nubuck = {
    .nap = {.direction = 0.4F, .lean = 0.8F, .disorder = 0.3F, .strokes = 0.5F, .stroke_length = 0.07F, .stroke_width = 0.03F, .length = 0.00008F, .clump = 0.0003F, .hollow = 0.35F, .cover = 0.35F, .seed = 2U},
    .sanding = 0.35F
};

// --- [HIDES]

PRESET material_constituent material_constituent_crust = {.color = {0.42F, 0.27F, 0.16F, 1.0F}, .radius = {0.0006F, 0.0003F, 0.00015F, 0.25F}, .roughness = 0.45F, .ior = 1.5F};
PRESET material_pelt material_pelt_side = {.heading = 0.2F, .drift = 0.012F, .region = 0.12F};
PRESET material_strands material_strands_scars = {.length = 0.05F, .length_spread = 1.0F, .width = 0.0011F, .width_spread = 0.8F, .depth = 0.00005F, .depth_spread = 0.7F, .curvature_spread = 14.0F, .orientation_spread = 3.0F, .density = 0.012F, .density_spread = 1.0F, .taper = 0.7F, .seed = 8U};

PRESET material_hide material_hide_calf = {.body = material_constituent_crust, .anatomy = material_pelt_side, .folds = material_creases_folded, .grain = material_creases_fine, .follicles = {material_follicles_cattle}, .scars = material_strands_scars, .uptake = 0.6F, .matting = 0.5F, .seed = 1U};
PRESET material_hide material_hide_cow = {.body = material_constituent_crust, .anatomy = material_pelt_side, .grain = material_creases_pebble, .follicles = {material_follicles_cattle}, .uptake = 0.6F, .matting = 0.6F, .seed = 2U};
PRESET material_hide material_hide_goat = {.body = material_constituent_crust, .anatomy = material_pelt_side, .grain = material_creases_long, .follicles = {material_follicles_goat_coarse, material_follicles_goat_fine}, .uptake = 0.6F, .matting = 0.5F, .seed = 3U};
PRESET material_hide material_hide_pig = {.body = material_constituent_crust, .anatomy = material_pelt_side, .grain = material_creases_fine, .follicles = {material_follicles_pig}, .uptake = 0.6F, .matting = 0.5F, .seed = 4U};
PRESET material_hide material_hide_lamb = {.body = material_constituent_crust, .anatomy = {.heading = 0.2F, .stretch = 0.25F, .drift = 0.012F, .region = 0.12F}, .folds = material_creases_folded, .grain = material_creases_fine, .uptake = 0.5F, .matting = 0.3F, .seed = 5U};
PRESET material_hide material_hide_ostrich = {.body = material_constituent_crust, .anatomy = {.heading = 0.2F, .breadth = 0.12F, .flank = 0.9F, .drift = 0.012F, .region = 0.15F}, .grain = material_creases_long, .follicles = {material_follicles_ostrich}, .uptake = 0.6F, .matting = 0.4F, .seed = 6U};
PRESET material_hide material_hide_suede = {.body = material_constituent_crust, .sueding = material_sueding_suede, .seed = 7U};
PRESET material_hide material_hide_nubuck = {.body = material_constituent_crust, .anatomy = material_pelt_side, .folds = material_creases_folded, .grain = material_creases_fine, .follicles = {material_follicles_cattle}, .sueding = material_sueding_nubuck, .uptake = 0.4F, .seed = 8U};

// --- [REPTILES]

PRESET material_constituent material_constituent_horn = {.color = {0.30F, 0.16F, 0.07F, 1.0F}, .roughness = 0.22F, .ior = 1.55F};
PRESET material_constituent material_constituent_hinge = {.color = {0.50F, 0.34F, 0.20F, 1.0F}, .roughness = 0.55F, .ior = 1.5F};
PRESET material_joint_section material_joint_section_hinge = {.width = {0.0008F, 0.0008F}, .recess = 0.0007F, .hollow = 0.0002F, .fullness = 2.0F};

PRESET material_reptile material_reptile_crocodile_belly = {
    .plate = material_constituent_horn, .hinge = material_constituent_hinge,
    .anatomy = {.heading = 0.06F, .spine = 0.1F, .breadth = 0.09F, .flank = -0.6F, .drift = 0.006F, .region = 0.25F},
    .scales = {.cell = material_cell_stack, .module = {0.019F, 0.0225F}, .scatter = {0.33F, 0.05F}, .tolerance = {.tilt = {0.008F, 0.008F}, .wander = 0.0004F, .reach = 0.006F, .raggedness = 0.5F, .drift = 0.004F, .span = 0.12F}, .edge = {.width = 0.0018F, .depth = 0.0004F, .fullness = 2.2F, .corner = 0.0025F}, .joint = material_joint_section_hinge, .angle = 1.5708F, .turns = 1U, .seed = 1U},
    .wrinkles = material_creases_horn, .organ = 0.0005F, .organ_share = 0.85F, .shading = 0.25F, .variety = 0.06F, .seed = 1U
};
PRESET material_reptile material_reptile_crocodile_back = {
    .plate = material_constituent_horn, .hinge = material_constituent_hinge,
    .anatomy = {.heading = 0.06F, .spine = 0.1F, .breadth = 0.05F, .flank = -0.7F, .drift = 0.004F, .region = 0.25F},
    .scales = {.cell = material_cell_stack, .module = {0.022F, 0.028F}, .scatter = {0.08F, 0.04F}, .tolerance = {.wander = 0.0006F, .reach = 0.006F, .raggedness = 0.5F, .drift = 0.003F, .span = 0.12F}, .edge = {.width = 0.006F, .depth = 0.0018F, .fullness = 2.0F, .corner = 0.004F}, .joint = {.width = {0.0012F, 0.004F}, .recess = 0.0012F, .hollow = 0.0004F, .fullness = 2.0F}, .angle = 1.5708F, .turns = 1U, .seed = 2U},
    .wrinkles = material_creases_horn, .keel = 0.0025F, .keel_width = 0.0022F, .shading = 0.35F, .variety = 0.08F, .seed = 2U
};
PRESET material_reptile material_reptile_python = {
    .plate = {.color = {0.50F, 0.42F, 0.30F, 1.0F}, .roughness = 0.3F, .ior = 1.55F}, .hinge = material_constituent_hinge,
    .anatomy = {.heading = 0.1F, .spine = 0.1F, .breadth = 0.07F, .flank = 1.0F, .drift = 0.01F, .region = 0.3F},
    .scales = {.cell = material_cell_scale, .module = {0.0048F, 0.0082F}, .scatter = {0.05F, 0.04F}, .lap = {0.0F, 0.05F}, .tolerance = {.tilt = {0.01F, 0.015F}}, .edge = {.width = 0.0008F, .depth = 0.00012F, .fullness = 2.0F}, .joint = {.width = {0.0006F, 0.0006F}, .recess = 0.00025F, .fullness = 2.0F}, .angle = 1.5708F, .turns = 1U, .seed = 3U},
    .marking = {.color = {0.035F, 0.025F, 0.018F, 0.92F}, .rim = {0.50F, 0.30F, 0.09F, 0.75F}, .figure = {.walls = material_fracture_walls_fold, .spacing = {0.12F, 0.17F}, .turn = 0.7F, .spread = 0.5F, .bend = 0.6F, .share = 1.0F, .aperture = 0.001F, .divisions = 2U, .division = 0.8F, .seed = 5U}, .band = 0.018F, .rim_width = 0.0045F, .scatter = 0.0018F},
    .wrinkles = material_creases_horn, .shading = 0.35F, .variety = 0.12F, .seed = 3U
};
PRESET material_reptile material_reptile_lizard = {
    .plate = material_constituent_horn, .hinge = material_constituent_hinge,
    .anatomy = {.heading = 0.08F, .spine = 0.1F, .breadth = 0.08F, .flank = -0.4F, .drift = 0.01F, .region = 0.2F},
    .scales = {.cell = material_cell_running, .module = {0.0017F, 0.0025F}, .scatter = {0.1F, 0.05F}, .tolerance = {.drift = 0.002F, .span = 0.05F}, .edge = {.width = 0.0005F, .depth = 0.00018F, .fullness = 2.0F, .corner = 0.0004F}, .joint = {.width = {0.0002F, 0.0002F}, .recess = 0.00025F, .fullness = 2.0F}, .angle = 1.5708F, .turns = 1U, .seed = 4U},
    .shading = 0.3F, .variety = 0.1F, .seed = 4U
};
