#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/background.h"
#include "graphics/imaging/procedural/patterns.h"
#include "graphics/shading/brdf.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/perceptual.h"
#include "materials/surface_words.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Backdrop_site {
    float2 position;
    float2 extent;
    float footprint;
    const device uchar* payload;

    auto uv() const -> float2 { return position / extent; }

    auto aspect() const -> float { return extent.x / extent.y; }

    auto grain(const float2 shift = 0.0F) const -> float { return (ign_dither(metal::floor(position / footprint) + shift) - 0.5F) / 255.0F; }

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

// --- [PATTERNS]

struct Color_field {
    shader_color_field record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const device shader_color_point* const points = at.items<shader_color_point>();
        const auto position = [points](const uint index) { return points[index].position; };
        const auto color = [points](const uint index) {
            const shader_color_point point = points[index];
            return float4(point.lightness, point.chroma, point.turn, point.opacity);
        };
        const float noise = record.grain > 0.0F ? record.grain * at.grain(float2(float(record.seed & 0xFFFFU), float(record.seed >> 16U))) : 0.0F;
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
        const auto nearest = [&](const auto& self, const float2 held, const float2 local, const uint edge) -> float2 {
            const auto next = [&] {
                const float reached = metal::fast::length(segment_offset(float2(local.x, metal::abs(local.y)), near, join));
                const float2 candidate = ((parity + edge) & 1U) == 0U ? float2(reached, 1e3F) : float2(1e3F, reached);
                return self(self, metal::min(held, candidate), local * step_turn, edge + 1U);
            };
            return edge < record.sides ? next() : held;
        };
        const float2 lines = nearest(nearest, float2(1e3F), aligned, 0U);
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

    auto operator()(const Backdrop_site at) const -> float4 {
        const float2 uv = at.uv();
        const auto curtain = [&](const float index) __attribute__((always_inline)) {
            const float time = record.phase * (1.0F + index * record.drift);
            const float x = uv.x * record.folds;
            const float crest = record.altitude - record.spacing * index + record.ripple * metal::fast::sin(uv.x * 8.0F + time) - uv.y;
            const auto hung = [&]() __attribute__((always_inline)) -> float4 {
                const float wave = record.noise > 0.0F ? fbm(float2(x + 3.3F * index, 0.21F * time), {2.0F, 0.52F, 2.13F}, branch(record.seed, uint(index))) : 0.0F;
                const float height = crest + record.noise * wave;
                const auto lit = [&]() __attribute__((always_inline)) -> float4 {
                    const float fade = metal::fast::exp(-metal::max(height, 0.0F) / record.height);
                    const float fringe = 0.56F + 0.44F * gradient_noise(float2(x * 6.0F, 0.63F * time + index), record.seed);
                    const float border = metal::smoothstep(record.hem.x, record.hem.y, height);
                    const float4 band = perceptual_mix(record.lower, record.upper, metal::saturate(height / record.height));
                    return float4(band.rgb, 1.0F) * (band.a * fade * fringe * border / (1.0F + record.attenuation * index));
                };
                return height > record.hem.x ? lit() : float4(0.0F);
            };
            return crest > record.hem.x - record.noise ? hung() : float4(0.0F);
        };
        const auto curtains = [=](const auto& self, const float4 sum, const uint index)
                                  __attribute__((always_inline)) -> float4 { return index < record.curtains ? self(self, sum + curtain(float(index)), index + 1U) : sum; };
        const float4 light = premultiply(record.sky) + record.intensity * curtains(curtains, float4(0.0F), 0U);
        return unpremultiply(float4(light.rgb, metal::saturate(light.a)));
    }
};

struct Silk {
    shader_silk record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const auto frame = rotation(record.angle);
        const float2 plane = frame * ((at.uv() - 0.5F) * float2(at.aspect(), 1.0F));
        const float4 warp = gradient_noise_slope(float3(plane * 1.6F, record.phase * 0.19F), record.seed);
        const float4 recess = gradient_noise_slope(float3(plane * 3.2F, -record.phase * 0.15F), branch(record.seed, 1U));
        const float phase = (plane.y + record.noise.x * warp.w) * record.scale + record.noise.y * recess.w + record.phase;
        const float height = metal::fast::sin(phase);
        const float2 derivative = (float2(0.0F, 1.0F) + 1.6F * record.noise.x * warp.xy) * record.scale + 3.2F * record.noise.y * recess.xy;
        const float2 gradient = (derivative * (record.folds * metal::fast::cos(phase))) * frame;
        const float2 fiber = float2(1.0F, 0.0F) * frame;
        const float3 normal = safe_normalize(float3(-gradient, 1.0F));
        const float4 shade = perceptual_mix(record.shadow, record.light, 0.5F + 0.4F * height);
        const float3 tangent = safe_normalize(float3(fiber, metal::dot(gradient, fiber)));
        const auto silk = shading::make_brdf_lobes(
            normal, tangent, float3(0.0F, 0.0F, 1.0F), {.base_color = packed_float3(shade.rgb), .roughness = record.roughness, .anisotropy = record.anisotropy, .sheen = record.sheen});
        const float3 glint = shading::evaluate_brdf_lobe(silk, record.lamp);
        return float4(shade.rgb * record.ambient + metal::min(glint * record.highlight, record.limit), shade.a);
    }
};

struct Threads {
    shader_threads record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const float2 uv = at.uv();
        const float one = gradient_noise(float2(uv.x * 2.6F, 0.33F * record.phase), record.seed);
        const float two = gradient_noise(float2(uv.x * 3.1F, 1.0F + 0.29F * record.phase), branch(record.seed, 2U));
        const float pixel = at.footprint / at.extent.y;
        const float inv_strands = 1.0F / float(record.strands);
        const float inv_halo = 1.0F / (record.halo_width * record.width);
        const auto strands = [&](const auto& self, const float4 glow, const uint index) -> float4 {
            const auto next = [&]() -> float4 {
                const float order = (float(index) + 0.5F) * inv_strands;
                const float sway = metal::mix(one, two, order) + record.sway * metal::fast::sin(uv.x * 7.0F - record.phase + float(index) * 0.73F);
                const float d = metal::abs(uv.y - (record.center + (order - 0.5F) * record.spread + record.amplitude * sway));
                const float4 color = metal::mix(record.lower, record.upper, order);
                const float light = record.core * field_stroke(d, record.width, pixel) + record.halo * metal::fast::exp(-d * inv_halo);
                return self(self, glow + premultiply(color) * light, index + 1U);
            };
            return index < record.strands ? next() : glow;
        };
        const float4 light = premultiply(record.ground) + strands(strands, float4(0.0F), 0U) * record.intensity;
        return unpremultiply(float4(light.rgb, metal::saturate(light.a)));
    }
};

struct Hex_pulse {
    shader_hex_pulse record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const device shader_hex_wave* const waves = at.items<shader_hex_wave>();
        const Polygon_cell cell = hex_cell(at.position / record.size);
        const auto gather = [&](const auto& self, const float sum, const uint index) -> float {
            const auto next = [&]() -> float {
                const shader_hex_wave wave = waves[index];
                const float2 delta = cell.index - hex_cell(wave.origin * at.extent / record.size).index;
                const float rings = metal::max3(metal::abs(delta.x), metal::abs(delta.y), metal::abs(delta.x + delta.y));
                const float elapsed = wave.elapsed - rings / record.speed;
                const auto pulse = [&] {
                    const float ramp = record.attack > 0.0F ? metal::smoothstep(0.0F, record.attack, elapsed) : 1.0F;
                    return wave.strength * ramp * metal::fast::exp(-metal::max(elapsed - record.attack, 0.0F) / record.decay);
                };
                return self(self, sum + (elapsed >= 0.0F ? pulse() : 0.0F), index + 1U);
            };
            return index < record.waves ? next() : sum;
        };
        const float2 p = metal::abs(cell.local);
        const float edge = metal::max(p.x * (0.5F * material_sqrt_three) + p.y * 0.5F, p.y) - 0.5F * material_sqrt_three;
        const float fill = field_coverage(edge + record.gap / record.size, at.footprint / record.size);
        return unpremultiply(metal::mix(premultiply(record.ground), premultiply(record.active), fill * metal::saturate(record.resting + gather(gather, 0.0F, 0U))));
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
        const auto strap = [&](const float distance, const float section, const float level) {
            const float profile = 1.0F - record.contrast + record.contrast * metal::fast::cospi(2.0F * record.bands * (section + record.phase));
            const float edge = field_stroke(distance, record.width, pixel);
            const float lip = field_stroke(metal::abs(distance - record.width * 0.38F), record.width * 0.22F, pixel);
            return metal::saturate(level * (edge * profile + record.bevel * lip));
        };
        const auto arc = [&]() {
            const float2 local = metal::abs(pos - corner);
            const float distance = metal::abs(metal::fast::length(local) - 0.5F);
            const float section = metal::precise::atan2(local.y, local.x) * (2.0F * M_1_PI_F);
            const bool forward = (corner.y < 0.5F) == south;
            return strap(distance, forward ? section : 1.0F - section, 1.0F);
        };
        const auto crossing = [&]() {
            const float2 distance = metal::abs(pos - 0.5F);
            const float horizontal = strap(distance.y, east ? pos.x : 1.0F - pos.x, 0.92F);
            const float vertical = strap(distance.x, south ? pos.y : 1.0F - pos.y, 0.92F);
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
        const auto terrain = [&](const auto& self, const float4 gathered, const float open, const uint behind) -> float4 {
            const uint index = record.layers - behind - 1U;
            const float depth = float(behind) / count;
            const float rate = 1.0F + record.parallax * depth;
            const float2 place = float2((uv.x * rate + record.travel / rate) * record.frequency, float(index) * 1.31F);
            const float height = fractal(place, {2.0F, record.roughness, 2.23F}, {metal_fractal_code_ridged_multifractal, 1.0F, 0.82F}, branch(record.seed, index));
            const float ridge = record.horizon - depth * record.rise - record.relief * height;
            const float coverage = field_coverage(ridge - uv.y, band);
            const auto rock = [&]() -> float4 {
                const float below = metal::max(uv.y - ridge, 0.0F);
                const float shadow = metal::saturate(below * record.sun);
                const float crest =
                    record.crest_gain > 0.0F ? record.crest_gain * metal::fast::exp(-below / metal::max(record.crest_width * (1.0F - 0.45F * depth), band * 2.0F)) * (1.0F - 0.5F * depth) : 0.0F;
                const float haze = 1.0F - metal::fast::exp(-depth * record.haze * 0.72F);
                const float4 lit_rock = record.terrain * float4(float3(1.0F - record.shade * shadow), 1.0F) + float4(record.sky.rgb * crest, 0.0F);
                return perceptual_mix(lit_rock, record.sky, haze);
            };
            const float4 ridge_color = coverage > 0.0F ? rock() : float4(0.0F);
            const float4 next = gathered + premultiply(ridge_color, open * coverage);
            const float rest = open * (1.0F - coverage * ridge_color.a);
            return rest > 0.0F && behind + 1U < record.layers ? self(self, next, rest, behind + 1U) : next + premultiply(record.sky, rest);
        };
        return unpremultiply(terrain(terrain, float4(0.0F), 1.0F, 0U));
    }
};

// --- [SURFACES]

template <typename Pattern>
struct Backdrop {
    Pattern pattern;

    auto operator()(const Site at) const -> half4 { return at.shown(premultiply(pattern(Backdrop_site{at.position - at.bounds.xy, at.extent(), at.pixel, at.payload}))) * at.color.a; }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

template <typename Pattern>
static inline auto generated_site(const metal::texture2d<half, metal::access::write> output, const uint2 pixel, const float width, const device void* const record) -> Backdrop_site {
    return {(float2(pixel) + 0.5F) * width, float2(output.get_width(), output.get_height()) * width, width, payload_of<Pattern>(record)};
}

template <typename Pattern>
[[kernel]] void generated(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Pattern& pattern [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Pattern painted = pattern;
    output.write(half4(display_encoded_premultiplied(premultiply(painted(generated_site<Pattern>(output, pixel, frame.pixel, &pattern))), frame.encoding)), pixel);
}

[[kernel]] void girih_relief(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Girih& pattern [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Girih girih = pattern;
    const float2 strap = girih.straps(generated_site<Girih>(output, pixel, frame.pixel, &pattern));
    output.write(half4(half(metal::max(strap.x, strap.y) * girih.record.relief), 0.0H, 0.0H, 1.0H), pixel);
}

// --- [VIEWS]

INSTANTIATE_EFFECT("color_field", color_effect, Backdrop<Color_field>);
INSTANTIATE_EFFECT("girih", color_effect, Backdrop<Girih>);
INSTANTIATE_EFFECT("studio", color_effect, Backdrop<Studio>);
INSTANTIATE_EFFECT("aurora", color_effect, Backdrop<Aurora>);
INSTANTIATE_EFFECT("silk", color_effect, Backdrop<Silk>);
INSTANTIATE_EFFECT("light_threads", color_effect, Backdrop<Threads>);
INSTANTIATE_EFFECT("hex_pulse", color_effect, Backdrop<Hex_pulse>);
INSTANTIATE_EFFECT("truchet", color_effect, Backdrop<Truchet>);
INSTANTIATE_EFFECT("layered_ridges", color_effect, Backdrop<Ridges>);

// --- [TEXTURES]

INSTANTIATE_KERNEL("image_color_field", image_effect, Backdrop<Color_field>);
INSTANTIATE_KERNEL("image_girih", image_effect, Backdrop<Girih>);
INSTANTIATE_KERNEL("image_studio", image_effect, Backdrop<Studio>);
INSTANTIATE_KERNEL("image_aurora", image_effect, Backdrop<Aurora>);
INSTANTIATE_KERNEL("image_silk", image_effect, Backdrop<Silk>);
INSTANTIATE_KERNEL("image_light_threads", image_effect, Backdrop<Threads>);
INSTANTIATE_KERNEL("image_hex_pulse", image_effect, Backdrop<Hex_pulse>);
INSTANTIATE_KERNEL("image_truchet", image_effect, Backdrop<Truchet>);
INSTANTIATE_KERNEL("image_layered_ridges", image_effect, Backdrop<Ridges>);

// --- [GENERATORS]

INSTANTIATE_KERNEL("generated_color_field", generated, Color_field);
INSTANTIATE_KERNEL("generated_girih", generated, Girih);
INSTANTIATE_KERNEL("generated_studio", generated, Studio);
INSTANTIATE_KERNEL("generated_aurora", generated, Aurora);
INSTANTIATE_KERNEL("generated_silk", generated, Silk);
INSTANTIATE_KERNEL("generated_light_threads", generated, Threads);
INSTANTIATE_KERNEL("generated_hex_pulse", generated, Hex_pulse);
INSTANTIATE_KERNEL("generated_truchet", generated, Truchet);
INSTANTIATE_KERNEL("generated_layered_ridges", generated, Ridges);
