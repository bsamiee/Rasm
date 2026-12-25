#pragma once

#include "../aggregates/minerals.h"
#include "../layouts/units.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_paste {
    material_constituent cement MEANING("Hardened paste of the skin");
    simd_float4 shade MEANING("Color of paste that kept less water, and the mean share of the face it takes");
    float cloud PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of the largest patch of one shade") USUAL(0.1F, 1.5F);
    float stretch PARAMETER(parameter_unit_one, 0.05F, 20.0F, "Height of a patch over its width") USUAL(0.3F, 3.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Sharpness of the border between shades") USUAL(0.0F, 0.7F);
    float flour PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between grains of cement and filler") USUAL(0.0F, 0.1F);
    float grain PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Distance between those grains") USUAL(0.0002F, 0.001F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Standard deviation of the skin's height over them");
    float laitance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face under weak pale fines that bled up");
    uint32_t seed MEANING("Draw of the pour");
    STAGE
} material_paste;

typedef struct material_lifts {
    float height PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Mean height placed at once, 0 for a single pour") USUAL(0.3F, 1.0F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Spread of that height over the mean");
    float slump PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height of the swells along the top of a lift") USUAL(0.02F, 0.15F);
    float reach PARAMETER(parameter_unit_meter, 0.01F, 10.0F, "Distance between those swells");
    float tone PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between lifts") USUAL(0.0F, 0.1F);
    float bleed PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone at the top of a lift, where fines and water gathered") USUAL(-0.4F, 0.2F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height over which that change fades") USUAL(0.01F, 0.1F);
    float seam PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of the seam where a lift met one already stiff");
    uint32_t seed MEANING("Draw of the lifts");
    STAGE
} material_lifts;

typedef struct material_form {
    material_units panels MEANING("Boards or sheets of the form, with the fin or groove cast between them");
    material_constituent fin MEANING("Paste that ran into the joints");
    float grain PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Relief of the wood printed in the face") USUAL(0.0F, 0.001F);
    float ring PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance between the hard rings of that wood") USUAL(0.002F, 0.01F);
    float knot_spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Mean distance between knots along a board, 0 for clear wood") USUAL(0.4F, 2.0F);
    float knot PARAMETER(parameter_unit_meter, 0.001F, 0.2F, "Radius of the largest knot");
    float saw PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Relief of the saw marks across the grain");
    float thirst PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone where soft wood drank water") USUAL(-0.3F, 0.3F);
    float batch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between sheets") USUAL(0.0F, 0.15F);
    float leakage PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from a joint over which lost water darkened the face") USUAL(0.0F, 0.05F);
    float leak PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone at the joint itself");
    float release PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss a dense face takes from the form");
    STAGE
} material_form;

typedef struct material_ties {
    simd_float2 spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between ties across and up, 0 for none") USUAL(0.3F, 1.2F);
    simd_float2 origin PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place of the first tie");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the cone at the face") USUAL(0.01F, 0.02F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius at the bottom of the cone over that at the face");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth of the cone") USUAL(0.005F, 0.04F);
    float halo PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance over which water lost at the hole darkened the face");
    float tone PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone at the rim of the hole");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a tie's place");
    uint32_t seed MEANING("Draw of the ties");
    STAGE
} material_ties;

typedef struct material_trowel {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 3.0F, "Reach of the arm that turns the blades, 0 for a face left as cast") USUAL(0.3F, 0.6F);
    float pitch PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance between marks of a blade") USUAL(0.002F, 0.02F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Height of those marks");
    float burnish PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone where steel closed the skin") USUAL(-0.5F, 0.0F);
    float gloss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness steel removes there");
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face the last pass closed");
    uint32_t seed MEANING("Draw of the passes");
    STAGE
} material_trowel;

typedef struct material_dressing {
    material_aggregate aggregate MEANING("Stone and sand in the paste");
    material_exposure exposure MEANING("Paste washed from between them and what falls out");
    material_packing air MEANING("Bubbles trapped against the form");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Mean depth struck or ground off the cast skin") USUAL(0.001F, 0.008F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the face a hammer leaves, 0 where it is ground flat");
    float pitch PARAMETER(parameter_unit_meter, 0.0005F, 0.2F, "Distance between blows") USUAL(0.004F, 0.02F);
    float persistence PARAMETER(parameter_unit_one, 0.1F, 0.95F, "Relief each halving of that distance keeps") USUAL(0.4F, 0.7F);
    float bruise PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Gain of tone where a blow crushed the face");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face that lost its skin");
    float patch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of the largest place that lost it");
    float polish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness the last abrasive took") USUAL(0.0F, 0.8F);
    uint32_t seed MEANING("Draw of the blows");
    STAGE
} material_dressing;

typedef struct material_concrete {
    material_paste paste;
    material_lifts lifts;
    material_form form;
    material_ties ties;
    material_trowel trowel;
    material_dressing dressing;
    STAGE
} material_concrete;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto shaded(const Surface_state held, const float change) -> Surface_state {
    auto surface = held.surface;
    surface.base.rgb = metal::min(surface.base.rgb * metal::max(1.0F + change, 0.0F), 0.95F);
    return held.with<&Surface_state::surface>(surface);
}

static inline auto roughened(const Surface_state held, const float rate) -> Surface_state {
    auto surface = held.surface;
    surface.roughness = metal::saturate(surface.roughness * rate);
    return held.with<&Surface_state::surface>(surface);
}

static inline auto line_noise(const Dual<2> place, const uint field) -> Dual<2> {
    const float seen = noise_visibility(metal::length(place.slope));
    const float4 noise = gradient_noise_slope(place.value, field);
    return place.mapped(seen * noise.w, seen * noise.x);
}

// --- [CASTING]

inline auto material_paste::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.site * float3(1.0F, 1.0F / stretch, 1.0F);
    const float4 clouds = wander(at.point, cloud, 0.55F, 1.0F, at.footprint(), seed).shift;
    const float width = 1.0F - 0.9F * contrast;
    const float share = metal::smoothstep(0.5F - 0.5F * width, 0.5F + 0.5F * width, shade.a + 0.9F * clouds.x);
    const float milk = laitance > 0.0F ? metal::smoothstep(0.35F, 0.65F, laitance + 0.7F * clouds.y) * laitance : 0.0F;
    const Dual<2> speck = flour + relief > 0.0F ? ruggedness(held.site, grain * 4.0F, 0.8F, branch(seed, 1U)) : Dual<2>();
    auto skin = surfaced(cement);
    skin.base.rgb = metal::mix(cement.color.rgb, shade.rgb, share) * metal::exp(flour * speck.value + 0.12F * clouds.z * share);
    skin.base.rgb = metal::mix(skin.base.rgb, metal::sqrt(skin.base.rgb), 0.35F * milk);
    skin.roughness = metal::saturate(cement.roughness * (1.0F - 0.25F * share) + 0.2F * milk);
    skin.diffuse_roughness = 0.5F;
    return held.with<&Surface_state::surface, &Surface_state::constituent>(skin, 0U).raised(speck * relief);
}

inline auto material_lifts::operator()(const Surface_state held) const -> Surface_state {
    const auto placed = [&] {
        const auto top = [&](const float index) -> Dual<2> {
            const float4 draw = unit_draws(int4(int(index), 0, 0, 0), seed);
            const Dual<2> swell = undulation(held.site * float3(1.0F, 0.0F, 0.0F) , reach, branch(seed, as_type<uint>(int(index))));
            return Dual<2>((index + variation * (draw.x - 0.5F)) * height) + swell * slump;
        };
        const Dual<2> level(held.site.point.y, float2(held.site.dx.y, held.site.dy.y));
        const float guess = metal::floor(level.value / height);
        const float index = guess + float(level.value > top(guess + 1.0F).value) - float(level.value < top(guess).value);
        const float draw = normal_quantile(unit_draws(int4(int(index), 1, 0, 0), seed).x);
        const Dual<2> below = top(index + 1.0F) - level;
        const Dual<2> above = level - top(index);
        const float fines = bleed * metal::exp(-metal::max(below.value, 0.0F) / depth);
        const Dual<2> gap = min(below, above);
        const Dual<2> groove = exp(max(gap, 0.0F) * (-1.0F / metal::max(2.0F * seam, metal::length(gap.slope)))) * -seam;
        return shaded(held, metal::exp(tone * draw) * (1.0F + fines) - 1.0F).raised(seam > 0.0F ? groove : Dual<2>());
    };
    return height > 0.0F ? placed() : held;
}

inline auto material_form::operator()(const Surface_state held) const -> Surface_state {
    const auto printed = [&] {
        const Laid_unit panel = panels.laid(held);
        const Surface_location stock = panel.state.stock;
        const float draw = normal_quantile(unit_draws(pcg(uint3(panel.state.element, 3U, 5U))).x);
        const auto wood = [&]() -> Dual<2> {
            const float4 bent = wander(stock.point * float3(0.08F, 1.0F, 1.0F), 12.0F * ring, 0.6F, 1.0F, stock.footprint(), panel.state.element).shift;
            const Dual<2> across(stock.point.y, float2(stock.dx.y, stock.dy.y));
            const Dual<2> lengthwise(stock.point.x, float2(stock.dx.x, stock.dy.x));
            const bool knotted = knot_spacing > 0.0F;
            const float place = knotted ? metal::floor(stock.point.x / knot_spacing) : 0.0F;
            const float4 spot = unit_draws(pcg(uint4(panel.state.element, as_type<uint>(int(place)), 7U, 9U)));
            const float size = knot * (0.4F + 0.6F * spot.z);
            const Dual<2> x = (lengthwise - (place + 0.2F + 0.6F * spot.x) * knot_spacing) * (0.45F / size);
            const Dual<2> y = (across - (spot.y - 0.5F) * panel.half_extent.y) / size;
            const Dual<2> radius = sqrt(x * x + y * y + 0.05F);
            const Dual<2> pushed = knotted ? y * exp(radius * -1.1F) * (size * 1.6F) : Dual<2>();
            const Dual<2> rings = line_noise((across + bent.x * 3.0F * ring - pushed) / ring + 64.0F * draw, panel.state.element);
            const Dual<2> fibers = line_noise((across + bent.x * 3.0F * ring) / (0.12F * ring) + 16.0F * draw, panel.state.element + 1U);
            const Dual<2> eye = knotted ? coverage(radius - 0.75F, 0.2F) : Dual<2>();
            return mix(rings + fibers * 0.35F, line_noise(radius * 6.0F, panel.state.element + 2U), eye);
        };
        const Dual<2> print = grain > 0.0F || thirst != 0.0F ? wood() : Dual<2>();
        const Dual<2> sawn = saw > 0.0F ? line_noise(Dual<2>(stock.point.x + 0.06F * stock.point.y, float2(stock.dx.x + 0.06F * stock.dx.y, stock.dy.x + 0.06F * stock.dy.y)) / (0.6F * ring), panel.state.element + 3U) : Dual<2>();
        const float lost = leakage > 0.0F ? leak * metal::exp(-metal::max(-panel.state.edge.value, 0.0F) / leakage) : 0.0F;
        const Surface_state face = roughened(shaded(panel.state, metal::exp(batch * draw) * (1.0F + thirst * 1.6F * print.value) * (1.0F + lost) - 1.0F), 1.0F - release).raised(print * grain + sawn * saw);
        auto run = surfaced(fin, held.surface);
        run.base.rgb = metal::mix(face.surface.base.rgb, fin.color.rgb, fin.color.a);
        return panel.filled(face, panel.bed.with<&Surface_state::surface>(run)).with<&Surface_state::stock>(held.stock);
    };
    return metal::all(panels.module > 0.0F) ? printed() : held;
}

inline auto material_ties::operator()(const Surface_state held) const -> Surface_state {
    const auto bored = [&] {
        const float2 place = metal::rint((held.site.point.xy - origin) / spacing);
        const float4 set = normal_quantile(unit_draws(int4(int2(place), 0, 0), seed));
        const float2 offset = held.site.point.xy - origin - place * spacing - metal::clamp(set.xy, -2.0F, 2.0F) * tolerance;
        const Dual<2> x(offset.x, float2(held.site.dx.x, held.site.dy.x));
        const Dual<2> y(offset.y, float2(held.site.dx.y, held.site.dy.y));
        const Dual<2> distance = length(x, y);
        const Dual<2> cone = saturate((radius - distance) / metal::max(radius * (1.0F - taper), metal::length(distance.slope)));
        const float lost = tone * metal::exp(-metal::max(distance.value - radius, 0.0F) / metal::max(halo, FLT_MIN)) * (1.0F + 0.5F * set.z);
        return shaded(held, metal::clamp(lost, -0.9F, 1.0F) * float(distance.value > radius)).raised(cone * -depth);
    };
    return metal::all(spacing > 0.0F) ? bored() : held;
}

// --- [FINISHING]

inline auto material_trowel::operator()(const Surface_state held) const -> Surface_state {
    struct Pass {
        Dual<2> rise;
        float closed;
        float order;
    };

    const auto worked = [&] {
        const float2 place = held.site.point.xy / radius - 0.5F;
        const float2 corner = metal::floor(place);
        const Pass last = fold(0U, 16U, 1U, Pass{0.0F, 0.0F, 0.0F}, [&](const uint index, const Pass so) {
            const int2 cell = int2(corner) + int2(int(index & 3U), int(index >> 2U)) - 1;
            const uint4 words = pcg(uint4(as_type<uint2>(cell), seed, 11U));
            const float4 draw = unit_draws(words);
            const float2 offset = held.site.point.xy - (float2(cell) + draw.xy) * radius;
            const Dual<2> x(offset.x, float2(held.site.dx.x, held.site.dy.x));
            const Dual<2> y(offset.y, float2(held.site.dx.y, held.site.dy.y));
            const Dual<2> reach = length(x, y);
            const float width = radius * (0.12F + 0.2F * draw.z);
            const float turn = metal::precise::atan2(offset.y, offset.x) - math_tau * draw.w;
            const float arc = metal::smoothstep(-0.2F, 0.9F, metal::cos(turn));
            const float across = (reach.value - radius) / width + 0.5F;
            const float inside = metal::smoothstep(0.0F, 0.15F, across) * metal::smoothstep(1.0F, 0.6F, across) * arc;
            const auto drawn = [&] {
                const Dual<2> marks = line_noise(reach / pitch, words.x) + line_noise(reach / (0.23F * pitch), words.y) * 0.4F;
                const float pressed = inside * metal::saturate(0.75F + 1.2F * marks.value) * float(unit_draws(words.wzy).x < cover);
                return pressed > so.closed ? Pass{marks * inside, pressed, 1.0F} : so;
            };
            return inside > 0.0F ? drawn() : so;
        });
        return roughened(shaded(held, burnish * last.closed), 1.0F - gloss * last.closed).raised(last.rise * relief).with<&Surface_state::wear>(metal::max(held.wear, last.closed));
    };
    return radius > 0.0F ? worked() : held;
}

inline auto material_dressing::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const auto patchy = [&] { return metal::smoothstep(0.42F, 0.58F, share + 0.8F * wander(at.point, patch, 0.5F, 0.6F, at.footprint(), branch(seed, 1U)).shift.x); };
    const float bare = share > 0.0F && share < 1.0F ? patchy() : share;
    const Dual<2> blows = relief > 0.0F ? ruggedness(at, pitch, persistence, seed) * relief : Dual<2>();
    const Dual<2> struck = min(blows - depth, 0.0F) * bare;
    const float bruised = 1.0F + bruise * metal::saturate(0.5F + safe_div(blows.value, 2.0F * relief));
    const auto finished = [&](metal_surface_properties surface) {
        surface.roughness = surface.roughness * (1.0F - polish);
        surface.base.rgb = metal::min(surface.base.rgb * bruised, 1.0F);
        return surface;
    };
    const Packed bubble = air.pores(held.site);
    const float open = metal::saturate(bubble.share.value + metal::dot(bubble.unresolved, float4(1.0F)));
    const Surface_state body = held.with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear>(phase_mixed(held.surface, finished(held.surface), bare), open, metal::max(held.wear, bare)).raised(struck + bubble.relief);
    const Surface_location cut{at.point + float3(0.0F, 0.0F, struck.value), at.dx, at.dy};
    const material_exposure shown{exposure.cut - struck.value, exposure.recess * bare, exposure.fillet, exposure.gap, exposure.hold, exposure.loosening};
    return bare > 0.0F ? aggregate(body, cut, shown, level_recess(shown.recess), unobstructed, finished) : body;
}

inline auto material_concrete::operator()(const Surface_state held) const -> Surface_state { return held >> paste >> lifts >> form >> ties >> trowel >> dressing; }

#endif

// --- [PRESETS] -------------------------------------------------------------------------

#define PASTE(red, green, blue) {.color = {red, green, blue, 0.0F}, .roughness = 0.86F, .ior = 1.52F}
#define SHEETS(shape, across, up, line, stand) {.cell = shape, .module = {across, up}, .cut = {20.0F, 20.0F, 1.0F, 0.0F}, .tolerance = {.thickness = stand, .wander = 0.0002F, .reach = 0.05F, .span = 1.0F}, .edge = material_edge_square, .joint = {.width = {line, line}, .recess = -0.0006F, .fullness = 2.0F, .feather = 1.0F}, .turns = 1U, .seed = 4U}
#define AIR(amount) {.grading = material_grading_trapped_air, .shape = material_particle_shape_bubble, .volume = amount, .patch = 0.25F, .segregation = 0.8F, .seed = 8U}
#define SKIN .flour = 0.04F, .grain = 0.0006F, .relief = 0.00002F

PRESET material_concrete material_concrete_steel_formed = {
    .paste = {.cement = PASTE(0.545F, 0.535F, 0.512F), .shade = {0.40F, 0.365F, 0.325F, 0.33F}, .cloud = 0.7F, .stretch = 1.8F, .contrast = 0.35F, SKIN, .laitance = 0.25F, .seed = 1U},
    .lifts = {.height = 0.8F, .variation = 0.3F, .slump = 0.05F, .reach = 0.7F, .tone = 0.025F, .bleed = -0.05F, .depth = 0.05F, .seed = 2U},
    .form = {.panels = SHEETS(material_cell_stack, 2.4F, 1.2F, 0.0012F, 0.0003F), .fin = {.color = {0.5F, 0.49F, 0.47F, 0.5F}, .roughness = 0.9F, .ior = 1.52F}, .ring = 0.005F, .batch = 0.02F, .leakage = 0.008F, .leak = -0.08F, .release = 0.05F},
    .dressing = {.air = AIR(0.004F)}
};
PRESET material_concrete material_concrete_plywood_formed = {
    .paste = {.cement = PASTE(0.49F, 0.094F, 0.041F), .shade = {0.35F, 0.058F, 0.025F, 0.3F}, .cloud = 0.9F, .stretch = 1.6F, .contrast = 0.3F, SKIN, .laitance = 0.08F, .seed = 5U},
    .lifts = {.height = 0.9F, .variation = 0.3F, .slump = 0.06F, .reach = 0.8F, .tone = 0.02F, .bleed = -0.06F, .depth = 0.05F, .seed = 6U},
    .form = {.panels = SHEETS(material_cell_stack, 0.9F, 1.8F, 0.0015F, 0.0005F), .fin = {.color = {0.36F, 0.06F, 0.027F, 0.6F}, .roughness = 0.9F, .ior = 1.52F}, .ring = 0.012F, .thirst = 0.03F, .batch = 0.05F, .leakage = 0.012F, .leak = -0.15F, .release = 0.18F},
    .ties = {.spacing = {0.45F, 0.6F}, .origin = {0.225F, 0.3F}, .radius = 0.0125F, .taper = 0.8F, .depth = 0.012F, .halo = 0.012F, .tone = -0.2F, .tolerance = 0.001F, .seed = 7U},
    .dressing = {.air = AIR(0.002F)}
};
PRESET material_concrete material_concrete_board_marked = {
    .paste = {.cement = PASTE(0.212F, 0.203F, 0.186F), .shade = {0.142F, 0.13F, 0.118F, 0.32F}, .cloud = 0.4F, .stretch = 0.55F, .contrast = 0.3F, SKIN, .laitance = 0.12F, .seed = 9U},
    .lifts = {.height = 0.5F, .variation = 0.4F, .slump = 0.03F, .reach = 0.8F, .tone = 0.04F, .bleed = -0.08F, .depth = 0.04F, .seed = 10U},
    .form = {.panels = SHEETS(material_cell_running, 3.6F, 0.2F, 0.0025F, 0.0011F), .fin = {.color = {0.17F, 0.16F, 0.145F, 0.6F}, .roughness = 0.95F, .ior = 1.52F}, .grain = 0.00022F, .ring = 0.006F, .knot_spacing = 1.6F, .knot = 0.022F, .saw = 0.00006F, .thirst = -0.07F, .batch = 0.07F, .leakage = 0.012F, .leak = -0.16F},
    .dressing = {.air = AIR(0.004F)}
};
PRESET material_concrete material_concrete_trowelled = {
    .paste = {.cement = PASTE(0.097F, 0.1F, 0.094F), .shade = {0.075F, 0.077F, 0.069F, 0.4F}, .cloud = 0.8F, .stretch = 1.0F, .contrast = 0.2F, SKIN, .laitance = 0.05F, .seed = 11U},
    .trowel = {.radius = 0.45F, .pitch = 0.006F, .relief = 0.00003F, .burnish = -0.14F, .gloss = 0.25F, .cover = 0.6F, .seed = 12U},
    .dressing = {.air = AIR(0.0012F), .share = 1.0F, .polish = 0.35F}
};
PRESET material_concrete material_concrete_ground = {
    .paste = {.cement = PASTE(0.33F, 0.262F, 0.198F), .shade = {0.27F, 0.21F, 0.158F, 0.35F}, .cloud = 0.5F, .stretch = 1.0F, .contrast = 0.1F, SKIN, .seed = 13U},
    .dressing = {.aggregate = material_aggregate_sand, .air = AIR(0.006F), .depth = 0.0015F, .relief = 0.00004F, .pitch = 0.004F, .persistence = 0.6F, .share = 1.0F, .polish = 0.1F, .seed = 14U}
};
PRESET material_concrete material_concrete_worn = {
    .paste = {.cement = PASTE(0.176F, 0.138F, 0.102F), .shade = {0.14F, 0.107F, 0.077F, 0.35F}, .cloud = 0.4F, .stretch = 1.0F, .contrast = 0.1F, SKIN, .seed = 15U},
    .dressing = {.aggregate = material_aggregate_concrete, .exposure = {.recess = 0.0003F, .fillet = 0.0002F, .hold = {0.02F, 0.06F}}, .air = AIR(0.008F), .depth = 0.004F, .relief = 0.00012F, .pitch = 0.01F, .persistence = 0.65F, .share = 1.0F, .seed = 18U}
};
PRESET material_concrete material_concrete_washed = {
    .paste = {.cement = PASTE(0.27F, 0.235F, 0.168F), .shade = {0.2F, 0.17F, 0.12F, 0.4F}, .cloud = 0.3F, .stretch = 1.0F, .contrast = 0.1F, .flour = 0.22F, .grain = 0.0009F, .relief = 0.00022F, .seed = 19U},
    .dressing = {.aggregate = {.packing = {.grading = {.openings = {0.0159F, 0.0095F, 0.0048F, 0.002F}, .passing = {1.0F, 0.5F, 0.08F}, .finest = 0.0012F}, .shape = material_particle_shape_weathered, .volume = 0.56F, .film = 0.0003F, .patch = 0.2F, .segregation = 0.2F, .seed = 20U}, .kinds = {material_particle_kind_limestone, material_particle_kind_breccia, material_particle_kind_granite, material_particle_kind_basalt}, .shares = {0.64F, 0.22F, 0.12F, 0.02F}},
        .exposure = {.recess = 0.0028F, .fillet = 0.0009F, .gap = 0.0002F, .hold = {0.3F, 0.08F}, .loosening = 0.1F}, .share = 1.0F, .seed = 21U}
};
PRESET material_concrete material_concrete_bush_hammered = {
    .paste = {.cement = PASTE(0.33F, 0.31F, 0.27F), .shade = {0.26F, 0.24F, 0.205F, 0.35F}, .cloud = 0.4F, .stretch = 1.0F, .contrast = 0.1F, .flour = 0.12F, .grain = 0.0008F, .relief = 0.0001F, .seed = 22U},
    .dressing = {.aggregate = material_aggregate_concrete, .exposure = {.recess = 0.0004F, .fillet = 0.0002F, .hold = {0.12F, 0.1F}}, .depth = 0.004F, .relief = 0.0011F, .pitch = 0.012F, .persistence = 0.6F, .bruise = 0.22F, .share = 1.0F, .seed = 24U}
};

#undef PASTE
#undef SHEETS
#undef AIR
#undef SKIN
