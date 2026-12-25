#pragma once

#include "../organic/hide.h"
#include "../weathering/handling.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_granule_colors = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.1F) material_polymer {
    simd_float4 color COLOR("Color of the filled body, linear Rec.709, and the share of light that scatters inside it");
    simd_float4 radius MEANING("Mean free path of that light per channel in meters");
    simd_float4 tint COLOR("Color light reaches after the depth, linear Rec.709, and the share of light that crosses the body");
    simd_float4 cloudiness MEANING("Scattering of that light per channel over the depth");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance inside the body after which light has the tint");
    float abbe PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Abbe number of the body, 0 for no dispersion") USUAL(25.0F, 60.0F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Index of refraction") USUAL(1.4F, 1.6F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a polished mold leaves");
    STAGE
} material_polymer;

typedef struct material_cavities {
    float size PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Diameter of the largest cavities, 0 for a solid face");
    float least PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Smallest over largest diameter within a generation");
    float share PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Area all cavities would take side by side, above 1 where they overlap");
    uint32_t generations PARAMETER(parameter_unit_one, 1, 16, "Generations of cavities");
    float ratio PARAMETER(parameter_unit_one, 0.1F, 0.9F, "Size of each generation over the one before");
    float falloff PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Area each generation takes over the one before");
    float depth PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Depth over the radius, 1 for half a bubble and little for a crater, a boss below 0");
    float cut PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far that depth varies, as a face cuts bubbles near their pole or their middle");
    float window PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cavities a film closes near the face");
    float stretch PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Length over width of a cavity");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of that length");
    float swirl PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which that direction wanders, 0 for one direction");
    uint32_t seed MEANING("Draw of the cavities");
} material_cavities;

typedef struct ROLE(finish, 0.01F) material_erosion {
    float grade PARAMETER(parameter_unit_one, 0.0F, 45.0F, "VDI 3400 number of the eroded mold, 20 more for ten times the roughness, 0 for a polished one") USUAL(12.0F, 45.0F);
    float breadth PARAMETER(parameter_unit_one, 5.0F, 200.0F, "Width of a crater over the mean roughness") USUAL(20.0F, 60.0F);
    uint32_t seed MEANING("Draw of the sparks");
    STAGE
} material_erosion;

typedef struct ROLE(finish, 0.02F) material_etching {
    float pitch PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance between islands of the resist") USUAL(0.0002F, 0.003F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the mold the acid reached, 0 for none");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Depth of the bite, which stands up on the part") USUAL(0.00001F, 0.0002F);
    float undercut PARAMETER(parameter_unit_one, 0.01F, 4.0F, "Width of a wall over its depth");
    uint32_t seed MEANING("Draw of the resist");
    STAGE
} material_etching;

typedef struct ROLE(finish, 0.05F) material_bosses {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between bosses along a row and between rows") USUAL(0.002F, 0.04F);
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Half the length and width of a boss");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row over the one before, in bosses");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the rows");
    float corner PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of a corner seen from the front");
    float height PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height of a boss, a dimple below 0 and none at 0");
    float draft PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Width of the sloping side, a dome where it reaches the middle");
    float slump PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height the most worn or collapsed boss lost on its low side");
    uint32_t seed MEANING("Draw of their wear");
    STAGE
} material_bosses;

typedef struct ROLE(finish, 0.1F) material_tread {
    packed_float2 width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Widths grooves alternate between, 0 for none") USUAL(0.002F, 0.015F);
    float pitch PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance between grooves") USUAL(0.02F, 0.12F);
    float period PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Length of a zigzag");
    float swing PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Largest departure of a zigzag from its line, 0 for a rib");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of a groove") USUAL(0.001F, 0.015F);
    float draft PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Width of its sloping side");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction grooves run in");
    STAGE
} material_tread;

typedef struct ROLE(finish, 0.02F) material_printing {
    float layer PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of a printed layer, 0 for a molded part") USUAL(0.00005F, 0.0004F);
    float bulge PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Swell of a bead's side over half the layer") USUAL(0.05F, 0.5F);
    float wobble PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Standard deviation of a layer from the wall") USUAL(0.0F, 0.00003F);
    float reach PARAMETER(parameter_unit_meter, 0.0005F, 1.0F, "Distance along a layer between departures");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction layers run in");
    float seam PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height of the drop where a loop starts and ends, 0 for a hidden one");
    float loop PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Length of a loop, which brings the drop back");
    float scatter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of that place between layers");
    uint32_t seed MEANING("Draw of the print");
    STAGE
} material_printing;

typedef struct ROLE(finish, 0.1F) material_molding {
    packed_float2 gate PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Place the melt entered the mold");
    float surge PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the front moved between two stalls, 0 for an even flow") USUAL(0.002F, 0.03F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a stalled front adds");
    float ripple PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Height of the marks it leaves");
    float rib PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between ribs behind the face, 0 for none");
    float rib_width PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of the hollow over a rib");
    float sink PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Depth the face sinks over a rib as it cools") USUAL(0.00001F, 0.0002F);
    float parting PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between parting lines of the mold, 0 for none");
    float flash PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height of the plastic squeezed into a parting line");
    float mismatch PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Step between the two halves");
    float gap PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Width of the line");
    uint32_t seed MEANING("Draw of the shot");
    STAGE
} material_molding;

typedef struct ROLE(finish, 0.1F) material_granules {
    material_creases bed MEANING("Network of the pressed granules, none at a steepness of 0");
    simd_float4 colors COLOR("Colors of granules, linear Rec.709, and the share each takes, the body keeping the rest")[material_granule_colors];
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of tone between granules");
    uint32_t seed MEANING("Draw of the mix");
    STAGE
} material_granules;

typedef struct ROLE(finish, 0.05F) material_foaming {
    material_cavities cells;
    float skin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a closed skin levels the cells at the face");
    float glow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color light gathers deep in a cell over that of the cut walls, 0 for walls alone");
    STAGE
} material_foaming;

typedef struct ROLE(wear, 0.05F) material_bloom {
    simd_float4 color COLOR("Color of the wax or sulfur that rose to the face, linear Rec.709");
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face under it, 0 for none");
    float patch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between thick places");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast between thick and bare places");
    uint32_t seed MEANING("Draw of the film");
    STAGE
} material_bloom;

typedef struct ROLE(substance, 0.1F) material_molded {
    material_polymer body;
    material_granules granules;
    material_foaming foam;
    material_emboss grain MEANING("Skin or cloth copied into the mold");
    material_etching etching;
    material_erosion erosion;
    material_bosses bosses;
    material_tread tread;
    material_molding molding;
    material_printing printing;
    material_scratches scuffs;
    material_bloom bloom;
    STAGE
} material_molded;

#ifdef __METAL_VERSION__

#include "../../shading/strewing.h"

struct Cavity_sample {
    Dual<2> height;
    float depth = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BODY]

inline auto material_polymer::operator()(const Surface_state held) const -> Surface_state {
    auto surface = held.surface;
    surface.base = float4(color.rgb, 1.0F);
    surface.subsurface = color;
    surface.subsurface_radius = radius;
    surface.transmission = tint.a > 0.0F ? tint : held.surface.transmission;
    surface.transmission_depth = depth;
    surface.scattering = cloudiness;
    surface.dispersion = abbe;
    surface.ior = ior;
    surface.roughness = roughness;
    return held.with<&Surface_state::surface>(surface);
}

// --- [CAVITIES]

static inline auto carved(const material_cavities set, const Surface_location at) -> Cavity_sample {
    const float lean = set.swirl > 0.0F ? M_PI_F * wander<2U>(at.point, set.swirl, 0.8F, 1.0F, at.footprint(), branch(set.seed, 1U)).shift.x : 0.0F;
    const float2 heading = bearing(set.turn);
    const metal::float3x3 turned(float3(heading.x, -heading.y, 0.0F), float3(heading.y, heading.x, 0.0F), float3(0.0F, 0.0F, 1.0F));
    const float squeezed = metal::rsqrt(set.stretch);
    const Surface_location along = (turned * at) * float3(squeezed, 1.0F / squeezed, 1.0F);
    const auto spun = rotation(lean);
    const auto bowl = [&](const Cavity_sample held, const Strewn<2> cavity) {
        const float tall = metal::max(metal::abs(set.depth) * (1.0F - set.cut * cavity.draw.y), FLT_EPSILON);
        const float ball = 0.5F * (1.0F + tall * tall) / tall;
        const float2 flat = spun * float2(1.0F, 0.0F);
        const Dual<2> x = (cavity.local[0] * flat.x + cavity.local[1] * flat.y) * squeezed;
        const Dual<2> y = (cavity.local[1] * flat.x - cavity.local[0] * flat.y) * (1.0F / squeezed);
        const Dual<2> apart = set.swirl > 0.0F ? x * x + y * y : dot(cavity.local, cavity.local);
        const float floor = cavity.draw.z < set.window ? 0.25F * tall : tall;
        const auto sunk = [&] { return min(sqrt(ball * ball - apart) - (ball - tall), floor) * cavity.radius; };
        const Dual<2> depth = apart.value < 1.0F ? sunk() : Dual<2>();
        return depth.value > held.depth ? Cavity_sample{depth, depth.value} : held;
    };
    const float pixel = at.footprint();
    const auto joined = [&](const Cavity_sample held, const Cavity_sample drawn, const Strewn_level sieve) {
        Dual<2> height = held.height + drawn.height * sieve.seen;
        height.slope_variance += 2.0F * set.depth * set.depth * metal::saturate(sieve.share) * (1.0F - sieve.seen * sieve.seen) * pixel * pixel;
        return Cavity_sample{height, held.depth + drawn.depth * sieve.seen};
    };
    const Cavity_sample found = strewn<2>(Strewing{.share = set.share, .size = set.size, .least = set.least, .ratio = set.ratio, .falloff = set.falloff, .levels = set.generations}, set.swirl > 0.0F ? at : along, set.seed, Cavity_sample{}, bowl, joined);
    return {set.depth < 0.0F ? found.height : -found.height, found.depth};
}

// --- [MOLD]

inline auto material_erosion::operator()(const Surface_state held) const -> Surface_state {
    constexpr float mean_over_depth = 0.2585F;
    const float roughness = 1.0E-7F * metal::pow(10.0F, grade / 20.0F);
    const float size = breadth * roughness;
    const material_cavities craters{.size = size, .least = 0.5F, .share = 4.0F, .generations = 2U, .ratio = 0.5F, .falloff = 1.0F, .depth = -2.0F * roughness / (mean_over_depth * size), .stretch = 1.0F, .seed = seed};
    return grade > 0.0F ? held.raised(carved(craters, held.stock).height) : held;
}

inline auto material_etching::operator()(const Surface_state held) const -> Surface_state {
    const auto bitten = [&] {
        const Dual<2> level = ruggedness(held.stock, float3(pitch), 0.5F, seed) + normal_quantile(metal::clamp(share, FLT_EPSILON, 1.0F - FLT_EPSILON));
        const float wall = 0.5F * undercut * depth / pitch;
        return held.raised(swept([wall](const float across) { return metal::smoothstep(-wall, wall, across); }, level) * depth);
    };
    return share > 0.0F ? bitten() : held;
}

inline auto material_bosses::operator()(const Surface_state held) const -> Surface_state {
    const auto formed = [&] {
        const Grid_place boss = gridded(held.site, float2(pitch), stagger, turn, seed);
        const Dual<2> x = abs(boss.x) - (extent[0] - corner);
        const Dual<2> y = abs(boss.y) - (extent[1] - corner);
        const Dual<2> outside = length(max(x, 0.0F), max(y, 0.0F)) + min(max(x, y), 0.0F) - corner;
        const float2 low = bearing(math_tau * boss.draw.x) / float2(extent);
        const Dual<2> lost = saturate((boss.x * low.x + boss.y * low.y + 1.0F) * 0.5F) * (slump * boss.draw.y * boss.draw.y);
        return held.raised(coverage(outside + 0.5F * draft, draft) * (1.0F - lost) * height).with<&Surface_state::edge, &Surface_state::wear>(outside, metal::max(held.wear, lost.value));
    };
    return height != 0.0F ? formed() : held;
}

inline auto material_tread::operator()(const Surface_state held) const -> Surface_state {
    const auto grooved = [&] {
        const Strand_guide path = straight_guide(held.site, turn);
        const Dual<2> phase = path.along * (2.0F / period);
        const float leg = 2.0F * metal::floor(0.5F * phase.value) + 1.0F;
        const Dual<2> across = path.across + (abs(phase - leg) - 0.5F) * (2.0F * swing);
        const float line = metal::floor(across.value / pitch);
        const Dual<2> beside = abs(across - (line + 0.5F) * pitch) - 0.5F * width[int(line) & 1];
        return held.raised(coverage(beside, draft) * -depth).with<&Surface_state::edge>(-beside);
    };
    return depth > 0.0F ? grooved() : held;
}

inline auto material_molding::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.site;
    const auto stalled = [&](const Surface_state shot) {
        const Strand_guide spread = round_guide(at, float2(gate));
        const Wander strayed = wander(at.point, 8.0F * surge, 0.7F, 1.0F, metal::max(at.footprint(), 0.2F * surge), branch(seed, 1U));
        const Dual<2> front = (spread.across + Dual<2>(2.0F * surge * strayed.shift.x, 2.0F * surge * at.differential(float3(strayed.rate[0].x, strayed.rate[1].x, strayed.rate[2].x)))) * (1.0F / surge);
        const float phase = math_tau * front.value;
        const Dual<2> wave = front.mapped(metal::cos(phase), -math_tau * metal::sin(phase));
        const float stall = metal::saturate(0.5F + 0.5F * wave.value + strayed.shift.w);
        auto surface = shot.surface;
        surface.roughness = metal::mix(surface.roughness, 1.0F, dulling * stall * stall);
        return shot.raised(wave * ripple).with<&Surface_state::surface>(surface);
    };
    const auto sunken = [&](const Surface_state shot) {
        const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F));
        const Dual<2> from = (x - (metal::floor(x.value / rib) + 0.5F) * rib) * (1.0F / rib_width);
        return shot.raised(exp(-(from * from)) * -sink);
    };
    const auto parted = [&](const Surface_state shot) {
        const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F));
        const Dual<2> from = y - (metal::floor(y.value / parting) + 0.5F) * parting;
        const Dual<2> near = from * (1.0F / gap);
        const float ragged = 1.0F + 0.8F * wander(at.point, 6.0F * gap, 0.6F, 1.0F, at.footprint(), branch(seed, 2U)).shift.x;
        return shot.raised(exp(-(near * near)) * (flash * ragged) + coverage(from, gap) * mismatch * (1.0F - metal::smoothstep(0.1F * parting, 0.45F * parting, metal::abs(from.value))));
    };
    const Surface_state flowed = surge > 0.0F ? stalled(held) : held;
    const Surface_state cooled = rib > 0.0F ? sunken(flowed) : flowed;
    return parting > 0.0F ? parted(cooled) : cooled;
}

inline auto material_printing::operator()(const Surface_state held) const -> Surface_state {
    const auto printed = [&] {
        const Strand_guide path = straight_guide(held.site, turn);
        const float pixel = held.site.footprint();
        const float seen = noise_visibility(pixel / layer);
        const Dual<2> across = path.across * (1.0F / layer);
        const float line = metal::floor(across.value);
        const auto swell = [](const float place) {
            const float side = 2.0F * metal::fract(place) - 1.0F;
            return 1.0F - side * side;
        };
        const Surface_location track{float3(path.along.value, 8.0F * line * reach, 0.0F), float3(path.along.slope.x, 0.0F, 0.0F), float3(path.along.slope.y, 0.0F, 0.0F)};
        const Dual<2> strayed = undulation(track, float3(reach), branch(seed, 1U)) * wobble;
        const float start = scatter * normal_quantile(unit_draws(pcg(uint3(uint(int(line)), seed, 2U))).x);
        const Dual<2> from = path.along - start - metal::rint((path.along.value - start) / loop) * loop;
        const Dual<2> drop = seam > 0.0F ? exp(-(from * from) * (1.0F / (layer * layer))) * seam : Dual<2>();
        const Dual<2> bead = swept(swell, across) * (0.5F * bulge * layer);
        const float2 grade = path.across.slope;
        const float lost = 4.0F / 3.0F * bulge * bulge * (1.0F - seen * seen);
        return held.raised((bead + strayed + drop) * seen).with<&Surface_state::surface>(roughened(held.surface, lost * float3(grade * grade, grade.x * grade.y), held.site));
    };
    return layer > 0.0F ? printed() : held;
}

// --- [FILLING]

inline auto material_granules::operator()(const Surface_state held) const -> Surface_state {
    const auto pressed = [&] {
        const Creased found = creased(bed, held.stock);
        const float4 draw = unit_draws(pcg(uint4(found.element, seed, 0U, 0U)));
        const float3 bare = held.surface.base.rgb;
        const metal::array<float4, material_granule_colors> mix{{colors[0], colors[1], colors[2]}};
        const float4 picked = fold(Steps<material_granule_colors>(), float4(bare, draw.x), [&](const uint index, const float4 sum) {
            const float left = sum.w - mix[index].a;
            return sum.w >= 0.0F && left < 0.0F ? float4(mix[index].rgb, left) : float4(sum.rgb, left);
        });
        const float3 mean = fold(Steps<material_granule_colors>(), bare, [&](const uint index, const float3 sum) { return sum + mix[index].a * (mix[index].rgb - bare); });
        auto surface = held.surface;
        surface.base.rgb = metal::mix(mean, picked.rgb * metal::exp(shade * (2.0F * draw.y - 1.0F)), found.seen);
        surface.subsurface.rgb = surface.base.rgb;
        return held.raised(-found.depth).with<&Surface_state::surface, &Surface_state::pores, &Surface_state::edge, &Surface_state::element>(surface, metal::max(held.pores, found.openness), found.edge, found.element);
    };
    return bed.steepness != 0.0F ? pressed() : held;
}

inline auto material_foaming::operator()(const Surface_state held) const -> Surface_state {
    const auto opened = [&] {
        const Cavity_sample found = carved(cells, held.stock);
        const float buried = 1.0F - metal::exp(-3.0F * found.depth / cells.size);
        const float3 gathered = metal::powr(held.surface.base.rgb, 1.0F + 2.0F * glow * buried);
        auto surface = held.surface;
        surface.base.rgb = gathered;
        surface.subsurface.rgb = gathered;
        return held.raised(found.height * (1.0F - skin)).with<&Surface_state::surface, &Surface_state::pores>(surface, metal::max(held.pores, buried * (1.0F - skin)));
    };
    return cells.size > 0.0F ? opened() : held;
}

inline auto material_bloom::operator()(const Surface_state held) const -> Surface_state {
    const auto risen = [&] {
        const float uneven = wander(held.site.point, patch, 0.5F, 1.0F, held.site.footprint(), branch(seed, 1U)).shift.x;
        const float share = metal::saturate(cover * (1.0F + contrast * uneven));
        auto wax = held.surface;
        wax.base = float4(color.rgb, 1.0F);
        wax.roughness = 0.9F;
        wax.ior = 1.45F;
        return held.replaced(wax, share, held.constituent).with<&Surface_state::deposit>(share);
    };
    return cover > 0.0F ? risen() : held;
}

// --- [MOLDED]

inline auto material_molded::operator()(const Surface_state held) const -> Surface_state {
    return held >> body >> granules >> foam >> grain >> etching >> erosion >> bosses >> tread >> molding >> printing >> scuffs >> bloom;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [BODIES]

PRESET material_polymer material_polymer_abs_white = {.color = {0.55F, 0.56F, 0.55F, 0.4F}, .radius = {0.0008F, 0.0006F, 0.0005F}, .ior = 1.53F, .roughness = 0.12F};
PRESET material_polymer material_polymer_abs_black = {.color = {0.018F, 0.018F, 0.019F}, .ior = 1.53F, .roughness = 0.33F};
PRESET material_polymer material_polymer_polypropylene = {.color = {0.03F, 0.03F, 0.032F}, .ior = 1.49F, .roughness = 0.38F};
PRESET material_polymer material_polymer_polylactide = {.color = {0.10F, 0.24F, 0.42F, 0.5F}, .radius = {0.0004F, 0.0006F, 0.0009F}, .ior = 1.46F, .roughness = 0.28F};
PRESET material_polymer material_polymer_vinyl = {.color = {0.045F, 0.04F, 0.036F}, .ior = 1.54F, .roughness = 0.42F};
PRESET material_polymer material_polymer_acrylic = {.color = {0.8F, 0.8F, 0.8F}, .tint = {0.96F, 0.985F, 0.98F, 1.0F}, .depth = 0.05F, .abbe = 58.0F, .ior = 1.491F, .roughness = 0.02F};
PRESET material_polymer material_polymer_polycarbonate = {.color = {0.8F, 0.8F, 0.8F}, .tint = {0.93F, 0.96F, 0.97F, 1.0F}, .depth = 0.01F, .abbe = 30.0F, .ior = 1.585F, .roughness = 0.05F};
PRESET material_polymer material_polymer_silicone = {.color = {0.72F, 0.71F, 0.68F, 0.9F}, .radius = {0.004F, 0.0032F, 0.0026F}, .tint = {0.88F, 0.87F, 0.82F, 0.25F}, .cloudiness = {0.5F, 0.5F, 0.5F}, .depth = 0.004F, .ior = 1.41F, .roughness = 0.42F};
PRESET material_polymer material_polymer_polyethylene = {.color = {0.62F, 0.63F, 0.63F, 0.6F}, .radius = {0.0015F, 0.0013F, 0.0012F}, .ior = 1.52F, .roughness = 0.3F};
PRESET material_polymer material_polymer_rubber = {.color = {0.024F, 0.024F, 0.025F}, .ior = 1.52F, .roughness = 0.48F};
PRESET material_polymer material_polymer_epdm_red = {.color = {0.26F, 0.052F, 0.03F}, .ior = 1.47F, .roughness = 0.75F};
PRESET material_polymer material_polymer_polystyrene = {.color = {0.86F, 0.87F, 0.87F, 0.8F}, .radius = {0.002F, 0.002F, 0.002F}, .ior = 1.59F, .roughness = 0.55F};
PRESET material_polymer material_polymer_polyurethane = {.color = {0.72F, 0.62F, 0.36F, 0.6F}, .radius = {0.002F, 0.0016F, 0.001F}, .ior = 1.5F, .roughness = 0.7F};
PRESET material_polymer material_polymer_cellulose = {.color = {0.8F, 0.52F, 0.12F, 0.6F}, .radius = {0.002F, 0.0015F, 0.0007F}, .ior = 1.47F, .roughness = 0.8F};

// --- [MOLDS]

PRESET material_erosion material_erosion_vdi_12 = {.grade = 12.0F, .breadth = 35.0F};
PRESET material_erosion material_erosion_vdi_18 = {.grade = 18.0F, .breadth = 35.0F};
PRESET material_erosion material_erosion_vdi_24 = {.grade = 24.0F, .breadth = 35.0F};
PRESET material_erosion material_erosion_vdi_30 = {.grade = 30.0F, .breadth = 35.0F};
PRESET material_erosion material_erosion_vdi_36 = {.grade = 36.0F, .breadth = 35.0F};
PRESET material_erosion material_erosion_vdi_45 = {.grade = 45.0F, .breadth = 35.0F};

PRESET material_etching material_etching_stipple = {.pitch = 0.0009F, .share = 0.55F, .depth = 0.00004F, .undercut = 2.0F, .seed = 1U};

PRESET material_bosses material_bosses_dimples = {.pitch = {0.0025F, 0.0022F}, .extent = {0.0005F, 0.0005F}, .stagger = 0.5F, .corner = 0.0005F, .height = -0.0002F, .draft = 0.0003F};
PRESET material_bosses material_bosses_studs = {.pitch = {0.097F, 0.056F}, .extent = {0.022F, 0.022F}, .stagger = 0.5F, .corner = 0.022F, .height = 0.0012F, .draft = 0.0015F, .slump = 0.6F, .seed = 1U};
PRESET material_bosses material_bosses_bubbles = {.pitch = {0.0112F, 0.0091F}, .extent = {0.005F, 0.005F}, .stagger = 0.5F, .corner = 0.005F, .height = 0.0035F, .draft = 0.005F, .slump = 1.0F, .seed = 2U};

PRESET material_tread material_tread_zigzag = {.width = {0.004F, 0.011F}, .pitch = 0.0535F, .period = 0.102F, .swing = 0.0085F, .depth = 0.007F, .draft = 0.0008F};

PRESET material_molding material_molding_pinpoint_gate = {.gate = {-0.05F, 0.04F}, .surge = 0.012F, .dulling = 0.05F, .ripple = 0.0000004F, .rib = 0.06F, .rib_width = 0.0035F, .sink = 0.00002F, .seed = 1U};

PRESET material_printing material_printing_extruded = {.layer = 0.0002F, .bulge = 0.35F, .wobble = 0.000012F, .reach = 0.012F, .seam = 0.0001F, .loop = 0.18F, .scatter = 0.0006F, .seed = 1U};
PRESET material_printing material_printing_resin = {.layer = 0.00005F, .bulge = 0.12F, .wobble = 0.000001F, .reach = 0.02F, .loop = 1.0F, .seed = 2U};

// --- [FILLINGS]

PRESET material_granules material_granules_sports_floor = {
    .bed = {.lines = {.walls = material_fracture_walls_grain, .spacing = {0.03F, 0.045F}, .turn = 0.8F, .spread = 0.8F, .share = 1.0F, .aperture = 0.0014F, .aperture_spread = 0.5F, .scaling = 0.1F, .divisions = 8U, .division = 0.95F, .healing = 1.0F, .seed = 1U}, .steepness = 0.9F, .fullness = 1.6F, .ending = 1.0F},
    .colors = {{0.36F, 0.085F, 0.05F, 0.2F}, {0.17F, 0.032F, 0.02F, 0.15F}, {0.018F, 0.016F, 0.016F, 0.07F}}, .shade = 0.2F, .seed = 1U
};
PRESET material_granules material_granules_expanded_beads = {
    .bed = {.lines = {.spacing = {0.03F, 0.045F}, .turn = 0.8F, .spread = 0.6F, .share = 0.97F, .aperture = 0.0008F, .aperture_spread = 0.6F, .scaling = 0.1F, .divisions = 7U, .division = 1.0F, .healing = 1.0F, .seed = 2U}, .steepness = 0.35F, .fullness = 1.1F, .ending = 0.5F},
    .shade = 0.02F, .seed = 2U
};

PRESET material_foaming material_foaming_flexible_slab = {.cells = {.size = 0.0012F, .least = 0.4F, .share = 4.0F, .generations = 2U, .ratio = 0.6F, .falloff = 1.0F, .depth = 1.0F, .cut = 0.8F, .window = 0.1F, .stretch = 1.1F, .seed = 1U}, .glow = 0.5F};
PRESET material_foaming material_foaming_cellulose_sponge = {.cells = {.size = 0.0045F, .least = 0.3F, .share = 0.9F, .generations = 5U, .ratio = 0.45F, .falloff = 1.6F, .depth = 0.8F, .cut = 0.9F, .window = 0.7F, .stretch = 1.8F, .turn = 1.3F, .swirl = 0.03F, .seed = 2U}, .glow = 0.8F};

PRESET material_bloom material_bloom_wax = {.color = {0.30F, 0.29F, 0.26F, 1.0F}, .cover = 0.06F, .patch = 0.08F, .contrast = 2.0F, .seed = 1U};

// --- [PARTS]

PRESET material_molded material_molded_abs_gloss = {.body = material_polymer_abs_white, .molding = material_molding_pinpoint_gate};
PRESET material_molded material_molded_abs_worn = {.body = material_polymer_abs_white, .erosion = material_erosion_vdi_18, .scuffs = material_scratches_keys};
PRESET material_molded material_molded_abs_eroded = {.body = material_polymer_abs_black, .erosion = material_erosion_vdi_30};
PRESET material_molded material_molded_polypropylene_etched = {.body = material_polymer_polypropylene, .etching = material_etching_stipple, .erosion = material_erosion_vdi_24};
PRESET material_molded material_molded_vinyl_leather_grain = {.body = material_polymer_vinyl, .grain = {.creases = material_creases_pebble}, .erosion = material_erosion_vdi_18};
PRESET material_molded material_molded_acrylic = {.body = material_polymer_acrylic};
PRESET material_molded material_molded_polycarbonate_frosted = {.body = material_polymer_polycarbonate, .erosion = material_erosion_vdi_30};
PRESET material_molded material_molded_silicone = {.body = material_polymer_silicone, .erosion = material_erosion_vdi_18};
PRESET material_molded material_molded_polyethylene_dimpled = {.body = material_polymer_polyethylene, .erosion = material_erosion_vdi_12, .bosses = material_bosses_dimples};
PRESET material_molded material_molded_bubble_wrap = {.body = material_polymer_polyethylene, .bosses = material_bosses_bubbles};
PRESET material_molded material_molded_printed = {.body = material_polymer_polylactide, .printing = material_printing_extruded};
PRESET material_molded material_molded_rubber = {.body = material_polymer_rubber, .erosion = material_erosion_vdi_24, .bloom = material_bloom_wax};
PRESET material_molded material_molded_rubber_studded = {.body = material_polymer_rubber, .erosion = material_erosion_vdi_24, .bosses = material_bosses_studs, .bloom = material_bloom_wax};
PRESET material_molded material_molded_tire = {.body = material_polymer_rubber, .erosion = material_erosion_vdi_36, .tread = material_tread_zigzag, .bloom = material_bloom_wax};
PRESET material_molded material_molded_epdm = {.body = material_polymer_epdm_red, .granules = material_granules_sports_floor, .erosion = material_erosion_vdi_36};
PRESET material_molded material_molded_expanded_polystyrene = {.body = material_polymer_polystyrene, .granules = material_granules_expanded_beads, .erosion = material_erosion_vdi_24};
PRESET material_molded material_molded_polyurethane_foam = {.body = material_polymer_polyurethane, .foam = material_foaming_flexible_slab};
PRESET material_molded material_molded_sponge = {.body = material_polymer_cellulose, .foam = material_foaming_cellulose_sponge};
