#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/background.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/perceptual.h"
#include "materials/finish_lighting.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Tiling : uint {
    square,
    hexagonal,
    triangular,
};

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
    const float2 phase = metal::fract(axial);
    const bool turned = phase.x + phase.y > 1.0F;
    const float2 center = id + (turned ? 2.0F / 3.0F : 1.0F / 3.0F);
    const float2 local = point - float2(center.x + 0.5F * center.y, 0.5F * material_sqrt_three * center.y);
    return {local * material_sqrt_three, id + float2(float(turned), 0.0F), turned ? -0.5F * M_PI_F : 0.5F * M_PI_F};
}

template <Tiling Tiled>
static inline auto tiled_cell(const float2 point) -> Polygon_cell {
    switch (Tiled) {
    case Tiling::square:
        return {(metal::fract(point) - 0.5F) * M_SQRT2_F, metal::floor(point), 0.25F * M_PI_F};
    case Tiling::hexagonal:
        return hex_cell(point);
    case Tiling::triangular:
        return triangle_cell(point);
    }
}

static constexpr auto tiling_sides(const Tiling tiled) -> uint {
    switch (tiled) {
    case Tiling::square:
        return 4U;
    case Tiling::hexagonal:
        return 6U;
    case Tiling::triangular:
        return 3U;
    }
}

// --- [PATTERNS]

struct Color_field {
    shader_color_field record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const device shader_color_point* const points = at.items<shader_color_point>();
        const float noise = record.grain * at.grain(float2(float(record.seed & 0xFFFFU), float(record.seed >> 16U)));
        const auto painted = [&](const float4 moments, const float2 weights) {
            const bool reached = weights.x > 1e-18F;
            const float4 average = reached ? moments / weights.x : float4(points[0].lightness, points[0].chroma, 0.0F, points[0].opacity);
            const float angle = record.hue + moments.z / metal::max(weights.y, 1e-18F);
            return float4(metal::max(oklab_to_rgb(float3(average.x, average.y * bearing(angle))) + noise, 0.0F), average.w);
        };
        const auto gather = [&](const auto& self, const float4 moments, const float2 weights, const uint index) -> float4 {
            const auto next = [&]() -> float4 {
                const shader_color_point point = points[index];
                const float weight = metal::fast::exp(-record.falloff * metal::length_squared((at.uv() - point.position) * float2(at.aspect(), 1.0F)));
                const float4 weighted = weight * float4(point.lightness, point.chroma, point.turn * point.chroma, point.opacity);
                return self(self, moments + weighted, weights + weight * float2(1.0F, point.chroma), index + 1U);
            };
            return index < record.points ? next() : painted(moments, weights);
        };
        return gather(gather, float4(0.0F), float2(0.0F), 0U);
    }
};

template <Tiling Tiled>
struct Girih {
    static constexpr constant uint sides = tiling_sides(Tiled);

    shader_girih record;

    auto straps(const Backdrop_site at) const -> float2 {
        const float band = at.footprint / record.size;
        const Polygon_cell cell = tiled_cell<Tiled>(at.position / record.size);
        const float wedge_turn = 2.0F * M_PI_F / float(sides);
        const float apothem = metal::cos(0.5F * wedge_turn);
        const float2 across = bearing(wedge_turn);
        const float2 line = float2(-metal::cos(record.contact), metal::sin(record.contact));
        const float2 other = -bearing(wedge_turn + record.contact);
        const float2 displacement = (across - float2(1.0F, 0.0F)) * apothem;
        const float determinant = wedge(line, other);
        const float reach = metal::abs(determinant) > 1e-5F ? wedge(displacement, other) / determinant : 0.5F * metal::fast::length(displacement);
        const float2 near = float2(apothem, 0.0F);
        const float2 join = near + line * metal::clamp(reach, 0.0F, 1.4F * apothem);
        const float2 aligned = cell.local * rotation(cell.turn + 0.5F * wedge_turn);
        const uint parity = as_type<uint>(int(cell.index.x + cell.index.y));
        const auto distance = [&](const uint edge) {
            const float2 local = aligned * rotation(float(edge) * wedge_turn);
            const float reached = metal::fast::length(segment_offset(float2(local.x, metal::abs(local.y)), near, join));
            return ((parity + edge) & 1U) == 0U ? float2(reached, 1e3F) : float2(1e3F, reached);
        };
        const auto nearest = [&](const auto& self, const float2 held, const uint edge) -> float2 { return edge < sides ? self(self, metal::min(held, distance(edge)), edge + 1U) : held; };
        const float2 lines = nearest(nearest, float2(1e3F), 0U);
        const float gap = field_stroke(lines.x, record.width + record.gap, band) * record.weave;
        return float2(field_stroke(lines.x, record.width, band), field_stroke(lines.y, record.width, band) * (1.0F - gap));
    }

    auto operator()(const Backdrop_site at) const -> float4 {
        const float2 strap = straps(at);
        return metal::mix(metal::mix(record.ground, record.lower, strap.y), record.upper, strap.x);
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
        const float2 contact = float2(plane.x, 3.2F * plane.y);
        const float shadow = record.contact * metal::fast::exp(-metal::dot(contact, contact) / (record.radius * record.radius * 0.12F));
        const float4 fill = perceptual_mix(record.wall, record.floor, metal::saturate(0.65F * sweep + 0.35F * pool));
        return float4(metal::max(fill.rgb * (1.0F - shadow) + at.grain(), 0.0F), fill.a);
    }
};

struct Aurora {
    shader_aurora record;

    auto operator()(const Backdrop_site at) const -> float4 {
        constexpr float hem_softness = -0.008F;
        const float2 uv = at.uv();
        const auto curtain = [&](const float index) {
            const float time = record.phase * (1.0F + index * 0.23F);
            const float x = uv.x * record.folds;
            const float crest = record.altitude - 0.06F * index + 0.02F * metal::fast::sin(uv.x * 8.0F + time) - uv.y;
            const auto hung = [&]() -> float4 {
                const float wave = fbm(float2(x + 3.3F * index, 0.21F * time), {2.0F, 0.52F, 2.13F}, branch(record.seed, uint(index)));
                const float height = crest + 0.19F * wave;
                const auto lit = [&]() -> float4 {
                    const float fade = metal::fast::exp(-metal::max(height, 0.0F) / record.height);
                    const float fringe = 0.56F + 0.44F * gradient_noise(float2(x * 6.0F, 0.63F * time + index), record.seed);
                    const float border = metal::smoothstep(hem_softness, 0.012F, height);
                    const float4 band = perceptual_mix(record.lower, record.upper, metal::saturate(height / record.height));
                    return float4(band.rgb, 1.0F) * (band.a * fade * fringe * border / (1.0F + 0.55F * index));
                };
                return height > hem_softness ? lit() : float4(0.0F);
            };
            return crest > hem_softness - 0.25F ? hung() : float4(0.0F);
        };
        const float4 bloom = (curtain(0.0F) + curtain(1.0F) + curtain(2.0F) + curtain(3.0F)) * record.intensity;
        return float4(record.sky.rgb + bloom.rgb, metal::saturate(record.sky.a + bloom.a));
    }
};

struct Silk {
    shader_silk record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const float2 plane = rotation(record.angle) * ((at.uv() - 0.5F) * float2(at.aspect(), 1.0F));
        const auto ridge = [&](const float2 p) {
            const float warp = gradient_noise(float3(p * 1.6F, record.phase * 0.19F), record.seed);
            const float recess = gradient_noise(float3(p * 3.2F, -record.phase * 0.15F), branch(record.seed, 1U));
            return metal::fast::sin((p.y + 0.36F * warp) * record.scale + 1.7F * recess + record.phase);
        };
        const float height = ridge(plane);
        const float shift = 0.0025F;
        const float2 slope = (float2(ridge(plane + float2(shift, 0.0F)), ridge(plane + float2(0.0F, shift))) - height) * record.folds / shift;
        const float3 normal = safe_normalize(float3(-slope, 1.0F));
        const float4 shade = perceptual_mix(record.shadow, record.light, 0.5F + 0.4F * height);
        const Surface_lighting silk{
            normal, safe_normalize(float3(1.0F, 0.0F, slope.x)), shade.rgb, float3(0.0F, 0.0F, 1.0F), 0.41F, 0.0F, 0.68F, 0.0F, 0.28F, record.sheen, float4(0.0F, 1.0F, 1.0F, 0.0F)};
        const float3 glint = lit_lobe(surface_lobes(silk), float4(-0.32F, -0.22F, 0.91F, 0.45F));
        return float4(shade.rgb * 0.76F + metal::min(glint * record.highlight, 0.55F), shade.a);
    }
};

struct Threads {
    shader_threads record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const float2 uv = at.uv();
        const float one = gradient_noise(float2(uv.x * 2.6F, 0.33F * record.phase), record.seed);
        const float two = gradient_noise(float2(uv.x * 3.1F, 1.0F + 0.29F * record.phase), branch(record.seed, 2U));
        const float pixel = at.footprint / at.extent.y;
        const auto strands = [&](const auto& self, const float4 glow, const uint index) -> float4 {
            const auto next = [&]() -> float4 {
                const float order = (float(index) + 0.5F) / float(record.strands);
                const float sway = metal::mix(one, two, order) + 0.18F * metal::fast::sin(uv.x * 7.0F - record.phase + float(index) * 0.73F);
                const float d = metal::abs(uv.y - (record.center + (order - 0.5F) * record.spread + record.amplitude * sway));
                const float4 color = metal::mix(record.lower, record.upper, order);
                const float light = 0.72F * field_stroke(d, record.width, pixel) + 0.17F * metal::fast::exp(-d / (4.0F * record.width));
                return self(self, glow + premultiply(color) * light, index + 1U);
            };
            return index < record.strands ? next() : glow;
        };
        const float4 emission = strands(strands, float4(0.0F), 0U) * record.intensity;
        return float4(record.ground.rgb + emission.rgb, metal::saturate(record.ground.a + emission.a));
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
                return self(self, sum + (elapsed >= 0.0F ? wave.strength * metal::fast::exp(-elapsed / record.decay) : 0.0F), index + 1U);
            };
            return index < record.waves ? next() : sum;
        };
        const float2 p = metal::abs(cell.local);
        const float edge = metal::max(p.x * (0.5F * material_sqrt_three) + p.y * 0.5F, p.y) - 0.5F * material_sqrt_three;
        const float fill = field_coverage(edge + record.gap / record.size, at.footprint / record.size);
        return metal::mix(record.ground, record.active, fill * metal::saturate(record.resting + gather(gather, 0.0F, 0U)));
    }
};

struct Truchet {
    shader_truchet record;

    auto operator()(const Backdrop_site at) const -> float4 {
        const float2 p = at.position / record.cell;
        const float2 tile = metal::floor(p);
        const float2 pos = metal::fract(p);
        const float4 draw = white(tile, record.seed);
        const bool east = white(tile.y, branch(record.seed, 1U)).x > 0.5F;
        const bool south = white(tile.x, branch(record.seed, 2U)).x > 0.5F;
        const float2 a = float2(0.0F, float(east == south));
        const float2 b = 1.0F - a;
        const float2 corner = metal::distance_squared(pos, a) < metal::distance_squared(pos, b) ? a : b;
        const float pixel = at.footprint / record.cell;
        const auto strap = [&](const float distance, const float section, const float level) {
            const float profile = 0.76F + 0.24F * metal::fast::cospi(2.0F * record.bands * (section + record.phase));
            const float edge = field_stroke(distance, record.width, pixel);
            const float lip = field_stroke(metal::abs(distance - record.width * 0.38F), record.width * 0.22F, pixel);
            return metal::saturate(level * (edge * profile + 0.15F * lip));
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
        return metal::mix(record.ground, record.path, draw.x < record.crossings ? crossing() : arc());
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
            const float rate = 1.0F + 2.7F * depth;
            const float2 place = float2((uv.x * rate + record.travel) * record.frequency, float(index) * 1.31F);
            const float height = fractal(place, {2.0F, record.roughness, 2.23F}, {rasm_metal_fractal_code_ridged_multifractal, 1.0F, 0.82F}, branch(record.seed, index));
            const float ridge = 0.83F - depth * 0.39F - 0.22F * height;
            const float coverage = field_coverage(ridge - uv.y, band);
            const auto rock = [&]() -> float4 {
                const float shadow = metal::saturate((uv.y - ridge) * record.sun);
                const float haze = 1.0F - metal::fast::exp(-depth * record.haze);
                return perceptual_mix(record.terrain * float4(float3(1.0F - 0.48F * shadow), 1.0F), record.sky, haze);
            };
            const float4 next = coverage > 0.0F ? gathered + rock() * (open * coverage) : gathered;
            const float rest = open * (1.0F - coverage);
            return rest > 0.0F && behind + 1U < record.layers ? self(self, next, rest, behind + 1U) : next + record.sky * rest;
        };
        return terrain(terrain, float4(0.0F), 1.0F, 0U);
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

template <Tiling Tiled>
[[kernel]] void girih_relief(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Girih<Tiled>& pattern [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Girih<Tiled> girih = pattern;
    const float2 strap = girih.straps(generated_site<Girih<Tiled>>(output, pixel, frame.pixel, &pattern));
    output.write(half4(half(metal::max(strap.x, strap.y) * girih.record.relief), 0.0H, 0.0H, 1.0H), pixel);
}

// --- [VIEWS]

template [[host_name("color_field")]] [[stitchable]] decltype(color_effect<Backdrop<Color_field>>) color_effect<Backdrop<Color_field>>;
template [[host_name("girih_square")]] [[stitchable]] decltype(color_effect<Backdrop<Girih<Tiling::square>>>) color_effect<Backdrop<Girih<Tiling::square>>>;
template [[host_name("girih_hexagonal")]] [[stitchable]] decltype(color_effect<Backdrop<Girih<Tiling::hexagonal>>>) color_effect<Backdrop<Girih<Tiling::hexagonal>>>;
template [[host_name("girih_triangular")]] [[stitchable]] decltype(color_effect<Backdrop<Girih<Tiling::triangular>>>) color_effect<Backdrop<Girih<Tiling::triangular>>>;
template [[host_name("studio")]] [[stitchable]] decltype(color_effect<Backdrop<Studio>>) color_effect<Backdrop<Studio>>;
template [[host_name("aurora")]] [[stitchable]] decltype(color_effect<Backdrop<Aurora>>) color_effect<Backdrop<Aurora>>;
template [[host_name("silk")]] [[stitchable]] decltype(color_effect<Backdrop<Silk>>) color_effect<Backdrop<Silk>>;
template [[host_name("light_threads")]] [[stitchable]] decltype(color_effect<Backdrop<Threads>>) color_effect<Backdrop<Threads>>;
template [[host_name("hex_pulse")]] [[stitchable]] decltype(color_effect<Backdrop<Hex_pulse>>) color_effect<Backdrop<Hex_pulse>>;
template [[host_name("truchet")]] [[stitchable]] decltype(color_effect<Backdrop<Truchet>>) color_effect<Backdrop<Truchet>>;
template [[host_name("layered_ridges")]] [[stitchable]] decltype(color_effect<Backdrop<Ridges>>) color_effect<Backdrop<Ridges>>;

// --- [TEXTURES]

template [[host_name("image_color_field")]] [[kernel]] decltype(image_effect<Backdrop<Color_field>>) image_effect<Backdrop<Color_field>>;
template [[host_name("image_girih_square")]] [[kernel]] decltype(image_effect<Backdrop<Girih<Tiling::square>>>) image_effect<Backdrop<Girih<Tiling::square>>>;
template [[host_name("image_girih_hexagonal")]] [[kernel]] decltype(image_effect<Backdrop<Girih<Tiling::hexagonal>>>) image_effect<Backdrop<Girih<Tiling::hexagonal>>>;
template [[host_name("image_girih_triangular")]] [[kernel]] decltype(image_effect<Backdrop<Girih<Tiling::triangular>>>) image_effect<Backdrop<Girih<Tiling::triangular>>>;
template [[host_name("image_studio")]] [[kernel]] decltype(image_effect<Backdrop<Studio>>) image_effect<Backdrop<Studio>>;
template [[host_name("image_aurora")]] [[kernel]] decltype(image_effect<Backdrop<Aurora>>) image_effect<Backdrop<Aurora>>;
template [[host_name("image_silk")]] [[kernel]] decltype(image_effect<Backdrop<Silk>>) image_effect<Backdrop<Silk>>;
template [[host_name("image_light_threads")]] [[kernel]] decltype(image_effect<Backdrop<Threads>>) image_effect<Backdrop<Threads>>;
template [[host_name("image_hex_pulse")]] [[kernel]] decltype(image_effect<Backdrop<Hex_pulse>>) image_effect<Backdrop<Hex_pulse>>;
template [[host_name("image_truchet")]] [[kernel]] decltype(image_effect<Backdrop<Truchet>>) image_effect<Backdrop<Truchet>>;
template [[host_name("image_layered_ridges")]] [[kernel]] decltype(image_effect<Backdrop<Ridges>>) image_effect<Backdrop<Ridges>>;

// --- [GENERATORS]

template [[host_name("generated_color_field")]] [[kernel]] decltype(generated<Color_field>) generated<Color_field>;
template [[host_name("generated_girih_square")]] [[kernel]] decltype(generated<Girih<Tiling::square>>) generated<Girih<Tiling::square>>;
template [[host_name("generated_girih_hexagonal")]] [[kernel]] decltype(generated<Girih<Tiling::hexagonal>>) generated<Girih<Tiling::hexagonal>>;
template [[host_name("generated_girih_triangular")]] [[kernel]] decltype(generated<Girih<Tiling::triangular>>) generated<Girih<Tiling::triangular>>;
template [[host_name("generated_studio")]] [[kernel]] decltype(generated<Studio>) generated<Studio>;
template [[host_name("generated_aurora")]] [[kernel]] decltype(generated<Aurora>) generated<Aurora>;
template [[host_name("generated_silk")]] [[kernel]] decltype(generated<Silk>) generated<Silk>;
template [[host_name("generated_light_threads")]] [[kernel]] decltype(generated<Threads>) generated<Threads>;
template [[host_name("generated_hex_pulse")]] [[kernel]] decltype(generated<Hex_pulse>) generated<Hex_pulse>;
template [[host_name("generated_truchet")]] [[kernel]] decltype(generated<Truchet>) generated<Truchet>;
template [[host_name("generated_layered_ridges")]] [[kernel]] decltype(generated<Ridges>) generated<Ridges>;
template [[host_name("girih_square_relief")]] [[kernel]] decltype(girih_relief<Tiling::square>) girih_relief<Tiling::square>;
template [[host_name("girih_hexagonal_relief")]] [[kernel]] decltype(girih_relief<Tiling::hexagonal>) girih_relief<Tiling::hexagonal>;
template [[host_name("girih_triangular_relief")]] [[kernel]] decltype(girih_relief<Tiling::triangular>) girih_relief<Tiling::triangular>;
