#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/background.h"
#include "graphics/imaging/procedural/patterns.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surface_layers.h"
#include "materials/surface_words.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Backdrop_site {
    float2 position;
    float2 extent;
    float footprint;
    const device uchar* payload;

    auto uv() const -> float2 { return position / extent; }

    auto aspect() const -> float { return extent.x / extent.y; }

    auto grain(const uint seed = 0U) const -> float { return (sample_sequence(as_type<uint2>(int2(metal::floor(position / footprint))), 0U, seed)(0U).scalar() - 0.5F) / float(UCHAR_MAX); }

    template <typename T>
    auto items() const -> const device T* {
        return reinterpret_cast<const device T*>(payload);
    }
};

struct Polygon_cell {
    float2 local;
    float2 index;
    float turn;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto hex_cell(const float2 point) -> Polygon_cell {
    const float2 axial = hexagon_rounded(float2(point.x * (2.0F / 3.0F), point.y / material_sqrt_three - point.x / 3.0F));
    return {point - float2(1.5F * axial.x, material_sqrt_three * (axial.y + 0.5F * axial.x)), axial, 0.0F};
}

static inline auto triangle_cell(const float2 point) -> Polygon_cell {
    const float2 axial = float2(point.x - point.y / material_sqrt_three, 2.0F * point.y / material_sqrt_three);
    const float2 id = metal::floor(axial);
    const float2 phase = axial - id;
    const bool turned = phase.x + phase.y > 1.0F;
    const float2 center = id + (turned ? 2.0F / 3.0F : 1.0F / 3.0F);
    const float2 local = point - float2(center.x + 0.5F * center.y, 0.5F * material_sqrt_three * center.y);
    return {local * material_sqrt_three, id + float2(float(turned), 0.0F), turned ? -0.5F * M_PI_F : 0.5F * M_PI_F};
}

static inline auto tiled_cell(const float2 point, const uint sides) -> Polygon_cell {
    return sides == 6U ? hex_cell(point) : sides == 3U ? triangle_cell(point) : Polygon_cell{(metal::fract(point) - 0.5F) * M_SQRT2_F, metal::floor(point), 0.25F * M_PI_F};
}

struct Color_field {
    shader_color_field record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const device shader_color_point* const points = at.items<shader_color_point>();
        const auto position = [points](const uint index) { return points[index].position; };
        const auto color = [points](const uint index) {
            const shader_color_point point = points[index];
            return float4(point.lightness, point.chroma, point.turn, point.opacity);
        };
        const float noise = record.grain > 0.0F ? record.grain * at.grain(record.seed) : 0.0F;
        return color_field_shade(at.uv(), float2(at.aspect(), 1.0F), record.falloff, record.hue, noise, record.points, position, color);
    }
};

struct Girih {
    shader_girih record;

    auto straps(const Backdrop_site at) const -> float2 {
        const float band = at.footprint / record.size;
        const Polygon_cell cell = tiled_cell(at.position / record.size, record.sides);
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
        const float gap = field_stroke(lines.x, record.width + record.gap, band) * record.weave;
        return float2(field_stroke(lines.x, record.width, band), field_stroke(lines.y, record.width, band) * (1.0F - gap));
    }

    auto operator()(const Backdrop_site at) const -> float4 {
        const float2 strap = straps(at);
        return unpremultiply(metal::mix(metal::mix(premultiply(record.ground), premultiply(record.lower), strap.y), premultiply(record.upper), strap.x));
    }
};

struct Studio {
    shader_studio record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const float2 uv = at.uv();
        const float2 plane = float2((uv.x - record.pool.x) * at.aspect(), uv.y - record.pool.y);
        const float y = uv.y - record.horizon;
        const float sweep = metal::saturate(0.5F + 0.5F * y * metal::rsqrt(y * y + record.curve * record.curve));
        const float pool = metal::fast::exp(-metal::dot(plane, plane) / (record.radius * record.radius));
        const float2 contact = float2(plane.x, record.flattening * plane.y);
        const float shadow = record.contact * metal::fast::exp(-metal::dot(contact, contact) / (record.radius * record.radius * record.spread));
        const float4 fill = perceptual_mix(record.wall, record.floor, metal::mix(sweep, pool, record.blend));
        const float3 shaded = fill.rgb * (1.0F - shadow);
        const auto dithered = [&] { return srgb_decoded(metal::max(srgb_encoded(shaded) + record.grain * at.grain(), 0.0F)); };
        return float4(record.grain > 0.0F ? dithered() : shaded, fill.a);
    }
};

struct Aurora {
    shader_aurora record;

    auto curtain(const float2 uv, const float index) const -> float4 {
        const float time = record.phase * (1.0F + index * record.drift);
        const float crest = record.altitude - record.spacing * index + record.ripple * metal::sinpi(2.0F * record.ripple_rate * uv.x + M_1_PI_F * time) - uv.y;
        const auto hung = [&] {
            const auto sheet = fractal_sample<true>(float3(uv.x * record.folds, record.flow * time, 0.0F), record.octaves, {metal_fractal_code_fbm, 0.0F, 0.0F}, branch(record.seed, uint(index)), 0.0F);
            const float height = crest + record.noise * sheet.value;
            const float seen_along = metal::length(float2(1.0F, record.noise * record.folds * sheet.derivative.x));
            const float rays = 1.0F - record.rays.y * (0.5F + 0.5F * gradient_noise(float2(uv.x * record.folds * record.rays.x, 3.0F * record.flow * time + index), record.seed));
            const float light = seen_along * rays * metal::smoothstep(record.hem.x, record.hem.y, height) * metal::exp(-metal::max(height, 0.0F) / record.height) / (1.0F + record.attenuation * index);
            return height > record.hem.x ? premultiply(perceptual_mix(record.lower, record.upper, metal::saturate(height / record.height)), light) : float4(0.0F);
        };
        return crest > record.hem.x - record.noise ? hung() : float4(0.0F);
    }

    auto operator()(const Backdrop_site at) const -> float4 {
        const float4 curtains = fold(Steps<shader_most_curtains>(record.curtains), float4(0.0F), [&](const uint index, const float4 sum) { return sum + curtain(at.uv(), float(index)); });
        const float4 light = premultiply(record.sky) + record.intensity * curtains;
        return unpremultiply(float4(light.rgb, metal::saturate(light.a)));
    }
};

struct Silk {
    shader_silk record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const auto frame = rotation(record.angle);
        const float2 plane = frame * ((at.uv() - 0.5F) * float2(at.aspect(), 1.0F));
        const float4 warp = gradient_noise_slope(float3(plane * record.warp.x, record.phase * record.drift.x), record.seed);
        const float4 recess = gradient_noise_slope(float3(plane * record.warp.y, record.phase * record.drift.y), branch(record.seed, 1U));
        const float phase = (plane.y + record.noise.x * warp.w) * record.scale + record.noise.y * recess.w + record.phase;
        const float height = metal::fast::sin(phase);
        const float2 derivative = (float2(0.0F, 1.0F) + record.warp.x * record.noise.x * warp.xy) * record.scale + record.warp.y * record.noise.y * recess.xy;
        const float2 gradient = (derivative * (record.folds * metal::fast::cos(phase))) * frame;
        const float2 fiber = float2(1.0F, 0.0F) * frame;
        const float3 normal = safe_normalize(float3(-gradient, 1.0F));
        const float4 shade = perceptual_mix(record.shadow, record.light, 0.5F + 0.5F * record.contrast * height);
        const float3 tangent = safe_normalize(float3(fiber, metal::dot(gradient, fiber)));
        const auto woven = [&] {
            auto surface = dielectric_surface(shade.rgb, record.roughness);
            surface.anisotropy = slope_moment(metal::abs(record.anisotropy), record.anisotropy < 0.0F ? M_PI_2_F : 0.0F);
            return surface;
        };
        const auto threads = shading::basis(normal, tangent);
        const shading::Fuzz sheen{record.sheen, metal::sqrt(shade.rgb), shading::Microflakes::upright(record.roughness), threads};
        const auto silk = shading::Over{sheen, shading::Base{woven(), threads}};
        const float3 glint = shading::viewed(silk, {float3(0.0F, 0.0F, 1.0F)})(record.lamp);
        return float4(shade.rgb * record.ambient + metal::min(glint * record.highlight, record.limit), shade.a);
    }
};

struct Threads {
    shader_threads record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const float2 uv = at.uv();
        const auto wave = [&](const float rate, const float drift, const uint seed) {
            const float4 noise = gradient_noise_slope(float3(uv.x * rate, drift * record.phase, 0.0F), seed);
            return float2(noise.w, rate * noise.x);
        };
        const float2 first = wave(record.waves.x, record.drift.x, record.seed);
        const float2 last = wave(record.waves.y, record.drift.y, branch(record.seed, 2U));
        const float pixel = at.footprint / at.extent.y;
        const float4 strands = fold(Steps<shader_most_strands>(record.strands), float4(0.0F), [&](const uint index, const float4 glow) {
            const float order = (float(index) + 0.5F) / float(record.strands);
            const float turn = record.ripple * uv.x - record.phase + float(index) * record.stagger;
            const float2 path = metal::mix(first, last, order) + record.sway * float2(metal::sin(turn), record.ripple * metal::cos(turn));
            const float rise = uv.y - (record.center + (order - 0.5F) * record.spread + record.amplitude * path.x);
            const float distance = metal::abs(rise) / metal::length(float2(1.0F, record.amplitude * path.y / at.aspect()));
            const float light = record.core * field_stroke(distance, record.width, pixel) + record.halo * metal::exp(-distance / (record.halo_width * record.width));
            return glow + premultiply(metal::mix(record.lower, record.upper, order)) * light;
        });
        const float4 light = premultiply(record.ground) + strands * record.intensity;
        return unpremultiply(float4(light.rgb, metal::saturate(light.a)));
    }
};

struct Hex_pulse {
    shader_hex_pulse record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const device shader_hex_wave* const waves = at.items<shader_hex_wave>();
        const Polygon_cell cell = hex_cell(at.position / record.size);
        const float pulses = fold(Steps<shader_most_hex_waves>(record.waves), 0.0F, [&](const uint index, const float sum) {
            const shader_hex_wave wave = waves[index];
            const float2 delta = cell.index - hex_cell(wave.origin * at.extent / record.size).index;
            const float rings = metal::max3(metal::abs(delta.x), metal::abs(delta.y), metal::abs(delta.x + delta.y));
            const float elapsed = wave.elapsed - rings / record.speed;
            const auto pulse = [&] {
                const float ramp = record.attack > 0.0F ? metal::smoothstep(0.0F, record.attack, elapsed) : 1.0F;
                return wave.strength * ramp * metal::fast::exp(-metal::max(elapsed - record.attack, 0.0F) / record.decay);
            };
            return elapsed >= 0.0F ? sum + pulse() : sum;
        });
        const float2 p = metal::abs(cell.local);
        const float edge = metal::max(p.x * (0.5F * material_sqrt_three) + p.y * 0.5F, p.y) - 0.5F * material_sqrt_three;
        const float fill = field_coverage(edge + record.gap / record.size, at.footprint / record.size);
        return unpremultiply(metal::mix(premultiply(record.ground), premultiply(record.active), fill * metal::saturate(record.resting + pulses)));
    }
};

struct Truchet {
    shader_truchet record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const float2 p = at.position / record.cell;
        const float2 tile = metal::floor(p);
        const float2 pos = p - tile;
        const float4 draw = white(tile, record.seed);
        const bool east = white(tile.y, branch(record.seed, 1U)).x > 0.5F;
        const bool south = white(tile.x, branch(record.seed, 2U)).x > 0.5F;
        const float2 a = float2(0.0F, float(east == south));
        const float2 b = 1.0F - a;
        const float2 corner = metal::distance_squared(pos, a) < metal::distance_squared(pos, b) ? a : b;
        const float pixel = at.footprint / record.cell;
        const auto strap = [&](const float distance, const float section) {
            const float profile = 1.0F - record.contrast + record.contrast * metal::fast::cospi(2.0F * record.bands * (section + record.phase));
            const float edge = field_stroke(distance, record.width, pixel);
            const float lip = field_stroke(distance - 0.5F * record.width * (1.0F - record.lip), record.width * record.lip, pixel);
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
            const float gap = field_stroke(horizontal_over ? distance.y : distance.x, record.width + record.gap, pixel);
            return horizontal_over ? horizontal + vertical * (1.0F - gap) : vertical + horizontal * (1.0F - gap);
        };
        return unpremultiply(metal::mix(premultiply(record.ground), premultiply(record.path), draw.x < record.crossings ? crossing() : arc()));
    }
};

struct Ridges {
    shader_ridges record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const float2 uv = at.uv();
        const float count = float(record.layers);
        const float band = at.footprint / at.extent.y;
        const float4 terrain = fold(
            Steps<shader_most_ridges>(record.layers),
            float4(0.0F),
            [&](const uint behind, const float4 gathered) {
                const uint index = record.layers - behind - 1U;
                const float depth = float(behind) / count;
                const float rate = 1.0F + record.parallax * depth;
                const float2 place = float2((uv.x * rate + record.travel / rate) * record.frequency, float(index));
                const float height = fractal(place, {2.0F, record.roughness, 2.0F}, {metal_fractal_code_ridged_multifractal, 1.0F, 1.0F}, branch(record.seed, index));
                const float ridge = record.horizon - depth * record.rise - record.relief * height;
                const float coverage = field_coverage(ridge - uv.y, band);
                const auto rock = [&]() -> float4 {
                    const float below = metal::max(uv.y - ridge, 0.0F);
                    const float shadow = metal::saturate(below * record.sun);
                    const float crest = record.crest_gain / rate * metal::exp(-below / metal::max(record.crest_width / rate, 2.0F * band));
                    const float haze = 1.0F - metal::exp(-depth * record.haze);
                    const float4 lit_rock = record.terrain * float4(float3(1.0F - record.shade * shadow), 1.0F) + float4(record.sky.rgb * crest, 0.0F);
                    return perceptual_mix(lit_rock, record.sky, haze);
                };
                const float4 ridge_color = coverage > 0.0F ? rock() : float4(0.0F);
                return blend_normal_premul(premultiply(ridge_color, coverage), gathered);
            },
            [](const float4 accumulated) { return accumulated.a < 1.0F; });
        return unpremultiply(blend_normal_premul(premultiply(record.sky), terrain));
    }
};

template <typename Pattern>
struct Backdrop {
    Pattern pattern;

    auto operator()(const Site at) const -> half4 { return at.shown(premultiply(pattern(Backdrop_site{at.position - at.bounds.xy, at.extent(), at.pixel, at.payload}))) * at.color.a; }
};

template <typename Pattern>
static inline auto generated_site(const metal::texture2d<half, metal::access::write> output, const uint2 pixel, const float width, const device void* const record) -> Backdrop_site {
    return {(float2(pixel) + 0.5F) * width, float2(output.get_width(), output.get_height()) * width, width, step_after<Pattern>(record)};
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Pattern>
[[kernel]] void generated(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Pattern& pattern [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Pattern painted = pattern;
    output.write(half4(display_encoded_premultiplied(premultiply(painted(generated_site<Pattern>(output, pixel, frame.pixel, &pattern))), frame.encoding)), pixel);
}

INSTANTIATE_KERNEL("generated_color_field", generated, Color_field);
INSTANTIATE_KERNEL("generated_girih", generated, Girih);
INSTANTIATE_KERNEL("generated_studio", generated, Studio);
INSTANTIATE_KERNEL("generated_aurora", generated, Aurora);
INSTANTIATE_KERNEL("generated_silk", generated, Silk);
INSTANTIATE_KERNEL("generated_light_threads", generated, Threads);
INSTANTIATE_KERNEL("generated_hex_pulse", generated, Hex_pulse);
INSTANTIATE_KERNEL("generated_truchet", generated, Truchet);
INSTANTIATE_KERNEL("generated_layered_ridges", generated, Ridges);

[[kernel]] void girih_relief(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Girih& pattern [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Girih girih = pattern;
    const float2 strap = girih.straps(generated_site<Girih>(output, pixel, frame.pixel, &pattern));
    output.write(half4(half(metal::max(strap.x, strap.y) * girih.record.relief), 0.0H, 0.0H, 1.0H), pixel);
}

INSTANTIATE_IMAGE_EFFECT("color_field", half4, Backdrop<Color_field>);
INSTANTIATE_IMAGE_EFFECT("girih", half4, Backdrop<Girih>);
INSTANTIATE_IMAGE_EFFECT("studio", half4, Backdrop<Studio>);
INSTANTIATE_IMAGE_EFFECT("aurora", half4, Backdrop<Aurora>);
INSTANTIATE_IMAGE_EFFECT("silk", half4, Backdrop<Silk>);
INSTANTIATE_IMAGE_EFFECT("light_threads", half4, Backdrop<Threads>);
INSTANTIATE_IMAGE_EFFECT("hex_pulse", half4, Backdrop<Hex_pulse>);
INSTANTIATE_IMAGE_EFFECT("truchet", half4, Backdrop<Truchet>);
INSTANTIATE_IMAGE_EFFECT("layered_ridges", half4, Backdrop<Ridges>);
