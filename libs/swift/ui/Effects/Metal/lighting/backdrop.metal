#include <metal_stdlib>

#include "graphics/effects/background.h"
#include "graphics/imaging/procedural/patterns.h"
#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/layers.h"
#include "view.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Polygon_cell {
    float2 local;
    float2 index;
    float turn;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SITES]

static inline auto placed(const Site at) -> float2 { return at.position - at.bounds.xy; }

static inline auto aspect_of(const Site at) -> float { return at.extent().x / at.extent().y; }

static inline auto grain_of(const Site at, const uint seed) -> float { return (sample_sequence(as_type<uint2>(int2(metal::floor(at.texel()))), 0U, seed)(0U).scalar() - 0.5F) / float(UCHAR_MAX); }

// --- [CELLS]

static inline auto hex_cell(const float2 point) -> Polygon_cell {
    const float2 axial = hexagon_rounded(float2(point.x * (2.0F / 3.0F), point.y / root_three - point.x / 3.0F));
    return {point - float2(1.5F * axial.x, root_three * (axial.y + 0.5F * axial.x)), axial, 0.0F};
}

static inline auto triangle_cell(const float2 point) -> Polygon_cell {
    const float2 axial = float2(point.x - point.y / root_three, 2.0F * point.y / root_three);
    const float2 id = metal::floor(axial);
    const float2 phase = axial - id;
    const bool turned = phase.x + phase.y > 1.0F;
    const float2 center = id + (turned ? 2.0F / 3.0F : 1.0F / 3.0F);
    const float2 local = point - float2(center.x + 0.5F * center.y, 0.5F * root_three * center.y);
    return {local * root_three, id + float2(float(turned), 0.0F), turned ? -0.5F * M_PI_F : 0.5F * M_PI_F};
}

static inline auto tiled_cell(const float2 point, const uint sides) -> Polygon_cell {
    return sides == 6U ? hex_cell(point) : sides == 3U ? triangle_cell(point) : Polygon_cell{(metal::fract(point) - 0.5F) * M_SQRT2_F, metal::floor(point), 0.25F * M_PI_F};
}

// --- [PATTERNS]

struct Color_field {
    shader_color_field record;

    auto operator()(const Site at) const -> float4 {
        const device shader_color_point* const points = at.items<shader_color_point>();
        const auto position = [points](const uint index) { return float2(points[index].position); };
        const auto color = [&](const uint index) {
            const float4 straight = at.ink(index);
            return float4(rgb_to_oklab(straight.rgb), straight.a);
        };
        const float noise = record.layer.grain > 0.0F ? record.layer.grain * grain_of(at, seeded(record.layer.seed)) : 0.0F;
        return color_field_shade<false>(at.uv(), at.extent() / at.side(), record.layer.falloff, record.layer.hue, noise, metal::min(record.points, uint(shader_most_color_points)), position, color);
    }
};

struct Girih {
    shader_girih record;

    auto straps(const Site at) const -> float2 {
        const float band = at.pixel / record.size;
        const Polygon_cell cell = tiled_cell(placed(at) / record.size, record.sides);
        const float wedge_turn = 2.0F * M_PI_F / float(record.sides);
        const float apothem = metal::fast::cos(0.5F * wedge_turn);
        const float2 across = bearing(wedge_turn);
        const float2 line = float2(-metal::fast::cos(record.contact), metal::fast::sin(record.contact));
        const float2 other = -bearing(wedge_turn + record.contact);
        const float2 displacement = (across - float2(1.0F, 0.0F)) * apothem;
        const float determinant = wedge(line, other);
        const float reach = metal::abs(determinant) > 1e-5F ? wedge(displacement, other) / determinant : 0.5F * metal::fast::length(displacement);
        const float2 near = float2(apothem, 0.0F);
        const float2 join = near + line * metal::clamp(reach, 0.0F, 1.4F * apothem);
        const float2 aligned = cell.local * rotation(cell.turn + 0.5F * wedge_turn);
        const uint parity = as_type<uint>(int(cell.index.x + cell.index.y));
        const metal::float2x2 step_turn = rotation(wedge_turn);
        const float2 lines = fold(Steps<shader_most_tile_sides>(record.sides), float4(float2(INFINITY), aligned), [&](const uint edge, const float4 state) {
            const float d = metal::fast::length(segment_offset(float2(state.z, metal::abs(state.w)), near, join));
            const float2 candidate = ((parity + edge) & 1U) == 0U ? float2(d, INFINITY) : float2(INFINITY, d);
            return float4(metal::min(state.xy, candidate), state.zw * step_turn);
        }).xy;
        const float gap = outline_coverage(lines.x, record.width + record.gap, band) * record.weave;
        return float2(outline_coverage(lines.x, record.width, band), outline_coverage(lines.y, record.width, band) * (1.0F - gap));
    }

    auto operator()(const Site at) const -> float4 {
        const float2 strap = straps(at);
        return unpremultiply(metal::mix(metal::mix(at.linear(at.colors[0]), at.linear(at.colors[2]), strap.y), at.linear(at.colors[1]), strap.x));
    }
};

struct Studio {
    shader_studio record;

    auto operator()(const Site at) const -> float4 {
        const float2 uv = at.uv();
        const float2 plane = (uv - float2(record.pool)) * float2(aspect_of(at), 1.0F);
        const float y = uv.y - record.horizon;
        const float sweep = metal::saturate(0.5F + 0.5F * y * metal::rsqrt(y * y + record.curve * record.curve));
        const float pool = metal::fast::exp(-metal::dot(plane, plane) / (record.radius * record.radius));
        const float2 contact = float2(plane.x, record.flattening * plane.y);
        const float shadow = record.contact * metal::fast::exp(-metal::dot(contact, contact) / (record.radius * record.radius * record.spread));
        const float4 fill = perceptual_mix(at.ink(0U), at.ink(1U), metal::mix(sweep, pool, record.blend));
        const float3 shaded = fill.rgb * (1.0F - shadow);
        const auto dithered = [&] { return srgb_decoded(metal::max(srgb_encoded(shaded) + record.grain * grain_of(at, 0U), 0.0F)); };
        return float4(record.grain > 0.0F ? dithered() : shaded, fill.a);
    }
};

struct Aurora {
    shader_aurora record;

    auto curtain(const Site at, const float index) const -> float4 {
        const float2 uv = at.uv();
        const float2 loop = record.flow * (1.0F + index * record.drift) * bearing(math_tau * record.phase);
        const float crest = record.altitude - record.spacing * index + record.ripple * metal::sinpi(2.0F * (record.ripple_rate * uv.x + record.phase)) - uv.y;
        const auto hung = [&] {
            const uint field = branch(record.seed, uint(index));
            const auto sheet = fbm(field, record.octaves)(float3(uv.x * record.folds, loop));
            const float height = crest + record.noise * sheet.value;
            const float edgewise = metal::length(float2(1.0F, record.noise * record.folds * sheet.slope.x));
            const float shade = 1.0F - record.ray_depth * (0.5F + 0.5F * gradient_noise(float3(uv.x * record.folds * record.rays, loop), branch(field, 1U)));
            const float light = edgewise * shade * metal::smoothstep(record.hem.x, record.hem.y, height) * metal::exp(-metal::max(height, 0.0F) / record.height) / (1.0F + record.attenuation * index);
            return height > record.hem.x ? premultiply(perceptual_mix(at.ink(1U), at.ink(2U), metal::saturate(height / record.height)), light) : float4(0.0F);
        };
        return crest > record.hem.x - record.noise ? hung() : float4(0.0F);
    }

    auto operator()(const Site at) const -> float4 {
        const float4 curtains = fold(Steps<shader_most_curtains>(record.curtains), float4(0.0F), [&](const uint index, const float4 sum) { return sum + curtain(at, float(index)); });
        const float4 light = at.linear(at.colors[0]) + record.intensity * curtains;
        return unpremultiply(float4(light.rgb, metal::saturate(light.a)));
    }
};

struct Silk {
    shader_silk record;

    auto operator()(const Site at) const -> float4 {
        const auto frame = rotation(record.angle);
        const float2 plane = frame * ((at.uv() - 0.5F) * float2(aspect_of(at), 1.0F));
        const float2 loop = bearing(math_tau * record.phase);
        const auto bent = [&](const float rate, const float drift, const uint seed) {
            const float4 noise = gradient_noise<float4>(float3(plane * rate, 0.0F) + drift * float3(loop, 0.0F), seed);
            return float3(rate * noise.xy, noise.w);
        };
        const float3 wide = bent(record.wide_bends, record.wide_drift, record.seed);
        const float3 narrow = bent(record.narrow_bends, record.narrow_drift, branch(record.seed, 1U));
        const float turn = (plane.y + record.wide_depth * wide.z) * record.scale + record.narrow_depth * narrow.z + math_tau * record.phase;
        const float height = metal::sin(turn);
        const float2 derivative = (float2(0.0F, 1.0F) + record.wide_depth * wide.xy) * record.scale + record.narrow_depth * narrow.xy;
        const float2 gradient = (derivative * (record.folds * metal::cos(turn))) * frame;
        const float2 fiber = float2(1.0F, 0.0F) * frame;
        const float3 normal = safe_normalize(float3(-gradient, 1.0F));
        const float4 shade = perceptual_mix(at.ink(0U), at.ink(1U), 0.5F + 0.5F * record.contrast * height);
        const float3 tangent = safe_normalize(float3(fiber, metal::dot(gradient, fiber)));
        const auto woven = [&] {
            auto surface = dielectric_surface(shade.rgb, record.roughness);
            surface.anisotropy = slope_moment(metal::abs(record.anisotropy), record.anisotropy < 0.0F ? M_PI_2_F : 0.0F);
            return surface;
        };
        const auto threads = shading::basis(normal, tangent);
        const auto sheen = shading::fuzz_layer(record.sheen, metal::sqrt(shade.rgb), record.roughness, threads);
        const auto silk = shading::Over{sheen, shading::Base{woven(), threads}};
        const float3 glint = shading::viewed(silk, {float3(0.0F, 0.0F, 1.0F)}).evaluate(float4(record.lamp).xyz, record.lamp.w).value;
        return float4(shade.rgb * record.ambient + metal::min(glint * record.highlight, record.limit), shade.a);
    }
};

struct Threads {
    shader_threads record;

    auto operator()(const Site at) const -> float4 {
        const float2 uv = at.uv();
        const auto wave = [&](const float bends, const float drift, const uint seed) {
            const float4 noise = gradient_noise<float4>(float3(uv.x * bends, drift * bearing(math_tau * record.phase)), seed);
            return float2(noise.w, bends * noise.x);
        };
        const float2 first = wave(record.first_bends, record.first_drift, record.seed);
        const float2 last = wave(record.last_bends, record.last_drift, branch(record.seed, 1U));
        const float4 lower = at.linear(at.colors[1]);
        const float4 upper = at.linear(at.colors[2]);
        const float pixel = at.pixel / at.extent().y;
        const float4 strands = fold(Steps<shader_most_strands>(record.strands), float4(0.0F), [&](const uint index, const float4 glow) {
            const float order = (float(index) + 0.5F) / float(record.strands);
            const float turn = record.ripple * uv.x - math_tau * record.phase + float(index) * record.stagger;
            const float2 path = metal::mix(first, last, order) + record.sway * float2(metal::sin(turn), record.ripple * metal::cos(turn));
            const float rise = uv.y - (record.center + (order - 0.5F) * record.spread + record.amplitude * path.x);
            const float distance = metal::abs(rise) / metal::length(float2(1.0F, record.amplitude * path.y / aspect_of(at)));
            const float light = record.core * outline_coverage(distance, record.width, pixel) + record.halo * metal::exp(-distance / (record.halo_width * record.width));
            return glow + light * metal::mix(lower, upper, order);
        });
        const float4 light = at.linear(at.colors[0]) + strands * record.intensity;
        return unpremultiply(float4(light.rgb, metal::saturate(light.a)));
    }
};

struct Hex_pulse {
    shader_hex_pulse record;

    auto operator()(const Site at) const -> float4 {
        const device shader_hex_wave* const waves = at.items<shader_hex_wave>();
        const Polygon_cell cell = hex_cell(placed(at) / record.size);
        const float pulses = fold(Steps<shader_most_hex_waves>(record.waves), 0.0F, [&](const uint index, const float sum) {
            const shader_hex_wave wave = waves[index];
            const float2 delta = cell.index - hex_cell(float2(wave.origin) * at.extent() / record.size).index;
            const float rings = metal::max3(metal::abs(delta.x), metal::abs(delta.y), metal::abs(delta.x + delta.y));
            const float elapsed = wave.elapsed - rings / record.speed;
            const auto pulse = [&] {
                const float ramp = record.attack > 0.0F ? metal::smoothstep(0.0F, record.attack, elapsed) : 1.0F;
                return wave.strength * ramp * metal::fast::exp(-metal::max(elapsed - record.attack, 0.0F) / record.decay);
            };
            return elapsed >= 0.0F ? sum + pulse() : sum;
        });
        const float2 p = metal::abs(cell.local);
        const float edge = metal::max(p.x * (0.5F * root_three) + p.y * 0.5F, p.y) - 0.5F * root_three;
        const float fill = shape_coverage(edge + record.gap / record.size, at.pixel / record.size);
        return unpremultiply(metal::mix(at.linear(at.colors[0]), at.linear(at.colors[1]), fill * metal::saturate(record.resting + pulses)));
    }
};

struct Truchet {
    shader_truchet record;

    auto operator()(const Site at) const -> float4 {
        const float2 p = placed(at) / record.cell;
        const float2 tile = metal::floor(p);
        const float2 pos = p - tile;
        const float4 draw = white(tile, record.seed);
        const bool east = white(tile.y, branch(record.seed, 1U)).x > 0.5F;
        const bool south = white(tile.x, branch(record.seed, 2U)).x > 0.5F;
        const float2 a = float2(0.0F, float(east == south));
        const float2 b = 1.0F - a;
        const float2 corner = metal::distance_squared(pos, a) < metal::distance_squared(pos, b) ? a : b;
        const float pixel = at.pixel / record.cell;
        const auto strap = [&](const float distance, const float section) {
            const float profile = 1.0F - record.contrast + record.contrast * metal::fast::cospi(2.0F * record.bands * (section + record.phase));
            const float edge = outline_coverage(distance, record.width, pixel);
            const float lip = outline_coverage(distance - 0.5F * record.width * (1.0F - record.lip), record.width * record.lip, pixel);
            return metal::saturate(edge * profile + record.bevel * lip);
        };
        const auto arc = [&]() {
            const float2 local = metal::abs(pos - corner);
            const float distance = metal::abs(metal::fast::length(local) - 0.5F);
            const float section = metal::precise::atan2(local.y, local.x) * (2.0F * M_1_PI_F);
            const bool forward = (corner.y < 0.5F) == south;
            return strap(distance, forward ? section : 1.0F - section);
        };
        const auto crossing = [&]() {
            const float2 distance = metal::abs(pos - 0.5F);
            const float horizontal = strap(distance.y, east ? pos.x : 1.0F - pos.x);
            const float vertical = strap(distance.x, south ? pos.y : 1.0F - pos.y);
            const bool horizontal_over = draw.y > 0.5F;
            const float gap = outline_coverage(horizontal_over ? distance.y : distance.x, record.width + record.gap, pixel);
            return horizontal_over ? horizontal + vertical * (1.0F - gap) : vertical + horizontal * (1.0F - gap);
        };
        return unpremultiply(metal::mix(at.linear(at.colors[0]), at.linear(at.colors[1]), draw.x < record.crossings ? crossing() : arc()));
    }
};

struct Ridges {
    shader_ridges record;

    auto operator()(const Site at) const -> float4 {
        const float2 uv = at.uv();
        const float count = float(record.layers);
        const float4 sky = at.ink(0U);
        const float4 ground = at.ink(1U);
        const float band = at.pixel / at.extent().y;
        const float4 terrain = fold(
            Steps<shader_most_ridges>(record.layers),
            float4(0.0F),
            [&](const uint behind, const float4 gathered) {
                const uint index = record.layers - behind - 1U;
                const float depth = float(behind) / count;
                const float rate = 1.0F + record.parallax * depth;
                const float2 place = float2((uv.x * rate + record.travel / rate) * record.frequency, float(index));
                const float height =
                    gradient_noise(branch(record.seed, index))
                        .octaves(Octaves<metal_fractal_code_ridged_multifractal>{.spectrum = {.detail = 2.0F, .roughness = record.roughness, .lacunarity = 2.0F}, .offset = 1.0F, .gain = 1.0F})(place)
                        .value;
                const float ridge = record.horizon - depth * record.rise - record.relief * height;
                const float coverage = shape_coverage(ridge - uv.y, band);
                const auto rock = [&]() -> float4 {
                    const float below = metal::max(uv.y - ridge, 0.0F);
                    const float shadow = metal::saturate(below * record.sun);
                    const float crest = record.crest_gain / rate * metal::exp(-below / metal::max(record.crest_width / rate, 2.0F * band));
                    const float haze = -expm1(-depth * record.haze);
                    const float4 lit_rock = ground * float4(float3(1.0F - record.shade * shadow), 1.0F) + float4(sky.rgb * crest, 0.0F);
                    return perceptual_mix(lit_rock, sky, haze);
                };
                const float4 ridge_color = coverage > 0.0F ? rock() : float4(0.0F);
                return source_over(premultiply(ridge_color, coverage), gathered);
            },
            [](const float4 accumulated) { return accumulated.a < 1.0F; });
        return unpremultiply(source_over(premultiply(sky), terrain));
    }
};

template <typename Pattern>
struct Backdrop {
    Pattern pattern;

    auto operator()(const Site at) const -> float4 { return at.shown(premultiply(pattern(at))) * at.color.a; }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void girih_relief(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Girih& pattern [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Girih girih = pattern;
    const float2 extent = float2(texture_extent(output)) * frame.pixel;
    const float2 strap = girih.straps({float4(float2(0.0F), extent), shading::sample_position(pixel) * frame.pixel, frame.pixel, frame.encoding, {}});
    output.write(half4(half(metal::max(strap.x, strap.y) * girih.record.relief), 0.0H, 0.0H, 1.0H), pixel);
}

INSTANTIATE_NAMED_VIEW("color_field", Backdrop<Color_field>);
INSTANTIATE_NAMED_EFFECT("image_color_field", Backdrop<Color_field>);
INSTANTIATE_NAMED_VIEW("girih", Backdrop<Girih>);
INSTANTIATE_NAMED_EFFECT("image_girih", Backdrop<Girih>);
INSTANTIATE_NAMED_VIEW("studio", Backdrop<Studio>);
INSTANTIATE_NAMED_EFFECT("image_studio", Backdrop<Studio>);
INSTANTIATE_NAMED_VIEW("aurora", Backdrop<Aurora>);
INSTANTIATE_NAMED_EFFECT("image_aurora", Backdrop<Aurora>);
INSTANTIATE_NAMED_VIEW("silk", Backdrop<Silk>);
INSTANTIATE_NAMED_EFFECT("image_silk", Backdrop<Silk>);
INSTANTIATE_NAMED_VIEW("light_threads", Backdrop<Threads>);
INSTANTIATE_NAMED_EFFECT("image_light_threads", Backdrop<Threads>);
INSTANTIATE_NAMED_VIEW("hex_pulse", Backdrop<Hex_pulse>);
INSTANTIATE_NAMED_EFFECT("image_hex_pulse", Backdrop<Hex_pulse>);
INSTANTIATE_NAMED_VIEW("truchet", Backdrop<Truchet>);
INSTANTIATE_NAMED_EFFECT("image_truchet", Backdrop<Truchet>);
INSTANTIATE_NAMED_VIEW("layered_ridges", Backdrop<Ridges>);
INSTANTIATE_NAMED_EFFECT("image_layered_ridges", Backdrop<Ridges>);
