#include <metal_stdlib>

#include "graphics/effects/glass.h"
#include "graphics/effects/visualization.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "graphics/vector/coverage.h"
#include "graphics/vector/strokes.h"
#include "pigment.h"
#include "visualization.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint glyph_look [[function_constant(1)]];

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OUTLINES]

static inline auto glyph_tangent(const float2 along, const float2 chord) -> float2 { return metal::any(along != 0.0F) ? along : chord; }

struct Glyph_vertex {
    float4 position [[position]];
    float2 local;
    uint glyph [[flat]];
};

struct Glyph_footprint {
    float2 center;
    float2 reach;
    metal::float2x2 to_pixels;
    metal::float2x2 to_box;
    float growth;

    static auto of(const float2 center, const metal::float2x2 jacobian, const float2 size, const float embolden) -> Glyph_footprint {
        const float area = metal::determinant(jacobian);
        const metal::float2x2 inverse = (1.0F / area) * metal::float2x2(float2(jacobian[1].y, -jacobian[0].y), float2(-jacobian[1].x, jacobian[0].x));
        const float2 baseline = safe_normalize(inverse[0] / size);
        const metal::float2x2 turn = metal::transpose(rotation(baseline));
        const metal::float2x2 back = jacobian * metal::float2x2(float2(size.x, 0.0F), float2(0.0F, size.y)) * metal::transpose(turn);
        const float2 grown = embolden * (metal::abs(jacobian[0]) + metal::abs(jacobian[1]));
        return {
            center,
            0.5F * (metal::abs(back[0]) + metal::abs(back[1])) + grown,
            inverse,
            turn * metal::float2x2(float2(1.0F / size.x, 0.0F), float2(0.0F, 1.0F / size.y)),
            -metal::copysign(embolden, area)
        };
    }

    auto boxed(const float2 pixels) const -> float2 { return to_box * pixels + 0.5F; }

    static auto monotone(const Quadratic_arc arc) -> float {
        const float2 low = metal::min(arc.start, arc.end);
        const float2 high = metal::max(arc.start, arc.end);
        return Pixel_segment(vector_segment{packed_float2(arc.start), packed_float2(metal::clamp(arc.control, low, high)), packed_float2(arc.end), NAN, 0U}, float2(0.0F)).area();
    }

    auto area(const Quadratic_arc pixels) const -> float {
        const Quadratic_arc arc{boxed(pixels.start), boxed(pixels.control), boxed(pixels.end)};
        const float rise = arc.control.x - arc.start.x;
        const float turn = safe_div(rise, rise - (arc.end.x - arc.control.x), 0.0F);
        return turn > 0.0F && turn < 1.0F ? monotone(arc.between(float2(0.0F, turn))) + monotone(arc.between(float2(turn, 1.0F))) : monotone(arc);
    }

    auto area(const shader_glyph_curve curve) const -> float {
        const auto placed = [&](const float2 at) { return to_pixels * (at - center); };
        const Quadratic_arc arc{placed(float2(curve.start)), placed(float2(curve.control)), placed(float2(curve.end))};
        const auto grown = [&] {
            const float2 chord = arc.end - arc.start;
            const auto heading = [&](const float2 along) { return safe_normalize(glyph_tangent(along, chord)); };
            const auto moved = [&](const float2 at, const float2 along) { return Boundary{Boundary::beside(at, along, growth), along}; };
            const Boundary first = moved(arc.start, heading(arc.control - arc.start));
            const Boundary last = moved(arc.end, heading(arc.end - arc.control));
            const float2 next = moved(arc.end, heading(to_pixels * float2(curve.following))).point;
            return area(arc_between(first, last)) + area(Quadratic_arc{last.point, 0.5F * (last.point + next), next});
        };
        return growth != 0.0F ? grown() : area(arc);
    }
};

struct Glyph_outline {
    const device shader_glyph_curve* curves;
    const device uint2* bands;
    const device uint* entries;

    auto coverage(const Glyph_footprint footprint, const float2 vertical, const uint count) const -> float {
        struct Walk {
            float winding;
            bool within;
        };

        const float2 rows = float2(count) * (footprint.center.y + footprint.reach.y * float2(-1.0F, 1.0F) - vertical.x) / vertical.y;
        const uint2 span = uint2(metal::clamp(rows, 0.0F, float(count - 1U)));
        const uint2 opening = bands[span.x];
        const uint limit = bands[span.y].y;
        const float2 low = footprint.center - footprint.reach;
        const float2 high = footprint.center + footprint.reach;
        const Walk walk = fold(
            Steps<shader_most_glyph_entries>(metal::subsat(limit, opening.x)),
            Walk{0.0F, true},
            [&](const uint step, const Walk held) {
                const uint index = opening.x + step;
                const uint entry = entries[index];
                const auto crossed = [&] {
                    const shader_glyph_curve curve = curves[entry & ~uint(shader_glyph_entry_continued)];
                    const float2 start(curve.start);
                    const float2 end(curve.end);
                    const bool beyond = metal::min(start.x, end.x) >= high.x;
                    const bool apart = beyond || metal::max(start.y, end.y) <= low.y || metal::min(start.y, end.y) >= high.y;
                    return Walk{apart ? held.winding : held.winding + footprint.area(curve), !beyond || span.x != span.y};
                };
                return index >= opening.y && (entry & shader_glyph_entry_continued) != 0U ? held : crossed();
            },
            [](const Walk held) { return held.within; });
        return Pixel_winding{.mean = walk.winding, .unsettled = 0U, .touching = 0U, .inner_ends = 0U, .directions = 0U}.area(vector_fill_rule_non_zero);
    }
};

struct Glyph_picture {
    const device half4* pixels;
    uint2 size;

    auto get_width() const -> uint { return size.x; }

    auto get_height() const -> uint { return size.y; }

    auto read(const uint2 at) const -> float4 { return float4(pixels[at.y * size.x + at.x]); }

    auto operator()(const float2 uv) const -> float4 {
        const bool inside = metal::all(uv >= 0.0F && uv <= 1.0F);
        return inside ? bilinear(*this, float2(uv.x, 1.0F - uv.y) * float2(size), metal_wrap_mode_code_black, metal_wrap_mode_code_black) : float4(0.0F);
    }
};

// --- [DISTANCES]

struct Glyph_nearest {
    float3 exact;
    float3 extended;
    int winding;

    auto nearer(const Quadratic_arc arc, const uint channels, const float2 at) const -> Glyph_nearest {
        constexpr float tie = 0x1p-17F;
        const float distance = metal::length_squared(arc.closest(at).offset);
        const float2 from = at - arc.start;
        const float2 to = at - arc.end;
        const float2 chord = arc.end - arc.start;
        const float2 leaving = glyph_tangent(arc.control - arc.start, chord);
        const float2 arriving = glyph_tangent(arc.end - arc.control, chord);
        const float2 sides(wedge(leaving, from), wedge(arriving, to));
        const float2 lines = safe_div(sides * sides, float2(metal::length_squared(leaving), metal::length_squared(arriving)));
        const bool2 past(
            metal::dot(leaving, from) < 0.0F && metal::length_squared(from) <= distance * (1.0F + tie), metal::dot(arriving, to) > 0.0F && metal::length_squared(to) <= distance * (1.0F + tie));
        const float2 beyond = metal::select(float2(distance), lines, past);
        const float reach = metal::min(beyond.x, beyond.y);
        const bool3 closer = distance < exact * (1.0F - tie) || (distance <= exact * (1.0F + tie) && reach > extended);
        const bool3 taken = bool3(channels & uint3(1U, 2U, 4U)) && closer;
        return {metal::select(exact, float3(distance), taken), metal::select(extended, float3(reach), taken), winding};
    }
};

struct Glyph_field {
    shader_glyph_tile tile;
    metal::texture2d<float> image;

    auto operator()(const float2 at) const -> float {
        constexpr metal::sampler lookup(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
        const float4 crop(tile.crop);
        const float2 inside = metal::clamp(at, crop.xy + 0.5F, crop.xy + crop.zw - 0.5F);
        const float3 channels = image.sample(lookup, inside).xyz;
        const float level = metal::median3(channels.x, channels.y, channels.z);
        const float beyond = metal::length(at - inside);
        return (beyond > 0.0F ? metal::max(level, 0.0F) + beyond : level) - tile.weight;
    }

    auto slope(const float2 at, const float pixel) const -> float2 { return safe_normalize(central_difference(*this, at, pixel)); }
};

struct Glyph_site {
    Glyph_field field;
    float2 at;
    float pixel;
    float distance;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glow(const shader_glyph_halo halo, const float distance) -> float {
    const float place = safe_div(metal::max(distance, 0.0F), halo.radius, 1.0F);
    return halo.radius > 0.0F ? metal::exp2(-halo.falloff * place) * (1.0F - smootherstep(halo.shoulder, 1.0F, place)) : 0.0F;
}

static inline auto diffused(const Illumination light, const float3 normal) -> float3 {
    const float3 room = shading::studio_radiance(light.held.studio, float3(normal.x, normal.z, -normal.y), 1.0F);
    return fold(Steps<shader_most_lamps>(light.held.lamps), room, [&](const uint index, const float3 sum) {
        const shader_finish_light lamp = light.lamps[index];
        return sum + M_1_PI_F * metal::saturate(metal::dot(normal, lamp.direction.xyz)) * lamp.color.rgb;
    });
}

// --- [SOLIDS]

static inline auto shaded(const shader_glyph_solid record, const Glyph_site site, const device void* const items) -> float4 {
    struct Sweep {
        float travel;
        float distance;
        float nearest;
        float reached;
    };

    const float pixel = site.pixel;
    const Illumination light{record.room, static_cast<const device shader_finish_light*>(items)};
    const auto toned = [&](const float3 color, const float3 normal) { return color * safe_div(diffused(light, normal), diffused(light, float3(0.0F, 0.0F, 1.0F)), float3(1.0F)); };
    const float depth = metal::length(record.extrusion);
    const auto walled = [&] {
        const float2 toward = record.extrusion / depth;
        const Sweep sweep = fold(
            Steps<shader_most_extrusion_steps>(record.steps),
            Sweep{0.0F, site.distance, site.distance, 0.0F},
            [&](const uint, const Sweep held) {
                const float travel = metal::min(depth, held.travel + metal::max(held.distance, pixel));
                const float distance = site.field(site.at - travel * toward);
                return distance < held.nearest ? Sweep{travel, distance, distance, travel} : Sweep{travel, distance, held.nearest, held.reached};
            },
            [&](const Sweep held) { return held.travel < depth && held.nearest > -0.5F * pixel; });
        const auto lit = [&] {
            const float2 slope = site.field.slope(site.at - sweep.reached * toward, pixel);
            const float open = 1.0F - record.occlusion * sweep.reached / depth;
            return premultiply(float4(open * toned(record.wall.rgb, float3(slope, 0.0F)), record.wall.a), shape_coverage(sweep.nearest, pixel));
        };
        return sweep.nearest < 0.5F * pixel ? lit() : float4(0.0F);
    };
    const auto faced = [&] {
        const auto raised = [&] {
            const Shape_contour contour{site.distance, site.field.slope(site.at, pixel)};
            const Glass_form form = beveled(contour, record.bevel, record.height, pixel);
            const auto cut = [&] {
                const auto profile = reinterpret_cast<const device float*>(light.lamps + record.room.lamps);
                const auto level = [&](const float shift) { return ramp_sample(profile, 0U, record.profile, 0.0F, (shift * pixel - contour.distance) / record.bevel).x; };
                return safe_normalize(float3(record.height * (level(0.5F) - level(-0.5F)) / pixel * contour.slope, 1.0F));
            };
            const float3 normal = record.profile > 0U ? cut() : form.surface.normal;
            return toned(record.face.rgb, normal) + light.reflected(normal, record.refractive_index, form.slope_variance);
        };
        const bool solid = record.height != 0.0F && record.bevel > 0.0F;
        return premultiply(float4(solid ? raised() : record.face.rgb, record.face.a), shape_coverage(site.distance, pixel));
    };
    const float shade = record.shadow_feather > 0.0F ? blurred_coverage(site.field(site.at - record.shadow_offset), record.shadow_feather) : 0.0F;
    const float4 behind = blend_normal_premul(premultiply(record.shadow, shade), premultiply(record.glow, glow(record.halo, site.distance)));
    const float4 body = depth > 0.0F ? blend_normal_premul(behind, walled()) : behind;
    const float4 front = site.distance < 0.5F * pixel ? blend_normal_premul(body, faced()) : body;
    return blend_normal_premul(front, premultiply(record.outline, outline_coverage(site.distance, record.outline_width, pixel)));
}

// --- [NEON]

static inline auto shaded(const shader_glyph_neon record, const Glyph_site site, const device void* const items) -> float4 {
    const device shader_tube_break* const breaks = static_cast<const device shader_tube_break*>(items);
    const float4 crop(record.tile.crop);
    const float pixel = site.pixel;
    const float tube = metal::abs(site.distance);
    const float gap = fold(Steps<shader_most_tube_breaks>(record.breaks), float(INFINITY), [&](const uint index, const float nearest) {
        const shader_tube_break broken = breaks[index];
        return metal::min(nearest, metal::distance(site.at, crop.xy + broken.center * crop.zw) - broken.radius);
    });
    const auto flickered = [&] {
        const int tick = int(metal::floor(record.turns));
        const auto draw = [&](const int index) { return unit_draws(int2(int(ushort(index)), 0), record.seed).x; };
        return metal::mix(1.0F, metal::mix(draw(tick), draw(tick + 1), smootherstep(metal::fract(record.turns))), record.flicker);
    };
    const float power = record.power * (record.flicker > 0.0F ? flickered() : 1.0F);
    const float open = shape_coverage(-gap, pixel);
    const float glass = metal::max(record.radius, pixel);
    const float across = metal::min(tube / glass, 1.0F);
    const float chord = metal::sqrt((1.0F - across) * (1.0F + across));
    const float gas = across < 1.0F ? open * record.radius / glass * metal::powr(chord, record.gas_falloff) : 0.0F;
    const float core = open * outline_coverage(tube, 2.0F * record.radius * record.core_share, pixel);
    const float bounce = record.wall_halo.radius > 0.0F ? record.wall_light * glow(record.wall_halo, metal::abs(site.field(site.at - record.wall_offset))) : 0.0F;
    const float bloom = record.bloom_gain * metal::mix(record.bloom_at_break, 1.0F, open) * glow(record.bloom_halo, tube);
    const auto emitted = [](const float4 color, const float amount) { return color.rgb * (color.a * amount); };
    const float3 light = power * (emitted(record.wall, bounce) + emitted(record.bloom, bloom) + emitted(record.gas, record.gas_gain * gas) + emitted(record.core, record.core_gain * core));
    const float filled = metal::saturate((core * record.core.a + gas * record.gas.a * record.gas_opacity) * metal::saturate(power));
    return float4(light, metal::max(filled, -expm1(-record.luminous_opacity * metal::max3(light.r, light.g, light.b))));
}

// --- [INK]

static inline auto shaded(const shader_glyph_ink record, const Glyph_site site, const device void* const) -> float4 {
    const float width = metal::max(record.stroke_width, site.pixel);
    const float reach = metal::min(record.spread, width * record.bleed_share);
    const auto soaked = [&] {
        const float2 at = site.at / record.fiber_scale;
        const float2 along = at * record.fiber_stretch;
        const float footprint = site.pixel / record.fiber_scale;
        const float fibers = 1.0F - metal::abs(gradient_noise(along, record.seed)) * noise_visibility(footprint * metal::max(record.fiber_stretch.x, record.fiber_stretch.y));
        const float paper = gradient_noise(at, branch(record.seed, 1U)) * noise_visibility(footprint);
        const float center = metal::saturate(-2.0F * site.distance / width);
        const float kept = metal::saturate(record.settled_deposit + record.paper_grain * paper - record.center_depletion * center);
        return premultiply(record.color, shape_coverage(site.distance - reach * fibers, site.pixel) * record.density * metal::mix(1.0F, kept, record.paper_height));
    };
    return site.distance < reach + site.pixel ? soaked() : float4(0.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void glyph_atlas(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device shader_glyph_curve* const curves [[buffer(0)]],
    const device uint2* const spans [[buffer(1)]],
    constant shader_glyph_placement* const placements [[buffer(2)]],
    constant shader_glyph_atlas& atlas [[buffer(3)]],
    const uint3 gid [[thread_position_in_grid]]) {
    const uint2 span = spans[gid.z];
    const shader_glyph_placement placement = placements[gid.z];
    const float2 at = (shading::sample_position(uint2(gid.x, atlas.tile.y - 1U - gid.y)) - float2(placement.origin)) / placement.scale;
    const Glyph_nearest nearest =
        fold(Steps<shader_most_atlas_curves>(metal::subsat(span.y, span.x)), Glyph_nearest{float3(INFINITY), float3(-1.0F), 0}, [&](const uint index, const Glyph_nearest held) {
            const shader_glyph_curve curve = curves[span.x + index];
            const Quadratic_arc arc{float2(curve.start), float2(curve.control), float2(curve.end)};
            const float2 low = metal::min3(arc.start, arc.control, arc.end);
            const float2 high = metal::max3(arc.start, arc.control, arc.end);
            const Glyph_nearest wound{held.exact, held.extended, held.winding + (high.x > at.x ? arc.winding(at) : 0)};
            const bool apart = metal::length_squared(metal::max(metal::max(low - at, at - high), 0.0F)) > metal::max3(held.exact.x, held.exact.y, held.exact.z);
            return apart ? wound : wound.nearer(arc, curve.channels, at);
        });
    const float exact = metal::min3(nearest.exact.x, nearest.exact.y, nearest.exact.z);
    const float4 squared(metal::select(float3(exact), nearest.extended, nearest.extended >= 0.0F), exact);
    const float side = nearest.winding == 0 ? 1.0F : -1.0F;
    const float4 distance = span.x < span.y ? side * placement.scale * metal::sqrt(squared) : float4(atlas.reach);
    output.write(metal::clamp(distance, -atlas.reach, atlas.reach), uint2(gid.z % atlas.columns, gid.z / atlas.columns) * atlas.tile + gid.xy);
}

[[vertex]] auto glyph_vertex(
    const device shader_glyph_instance* const glyphs [[buffer(0)]], constant shader_glyph_drawing& drawing [[buffer(4)]], const uint corner [[vertex_id]], const uint instance [[instance_id]])
    -> Glyph_vertex {
    const device shader_glyph_instance& glyph = glyphs[instance];
    const float2 at = glyph.extent.xy + quad_corner(corner) * glyph.extent.zw;
    const float4 clip = transform(glyph.transform) * float4(at, 0.0F, 1.0F);
    return {float4(clip.xy + drawing.step * (clip.w * glyph.rise), clip.zw), at, instance};
}

[[fragment]] auto glyph_fragment(const Glyph_vertex input [[stage_in]],
    const device shader_glyph_instance* const glyphs [[buffer(0)]],
    const device shader_glyph_curve* const curves [[buffer(1)]],
    const device uint2* const bands [[buffer(2)]],
    const device uint* const entries [[buffer(3)]],
    constant shader_glyph_drawing& drawing [[buffer(4)]],
    const device half4* const pixels [[buffer(5)]]) -> float4 {
    const float3 place = float3(input.local * input.position.w, input.position.w);
    const float3 across = metal::dfdx(place);
    const float3 down = metal::dfdy(place);
    const metal::float2x2 jacobian((across.xy - input.local * across.z) / place.z, (down.xy - input.local * down.z) / place.z);
    const device shader_glyph_instance& glyph = glyphs[input.glyph];
    const float2 moving = float2(drawing.step != 0.0F);
    const float opacity = glyph.color.a * reveal_opacity(input.position.xy, glyph.phase, glyph.grain, drawing.softness);
    const auto outlined = [&] {
        const auto footprint = Glyph_footprint::of(input.local, jacobian, 1.0F + 2.0F * glyph.blur * moving, drawing.embolden);
        const auto covered = [&] { return Glyph_outline{curves, bands + input.glyph * drawing.bands, entries}.coverage(footprint, glyph.extent.yw, drawing.bands); };
        return premultiply(float4(glyph.color.rgb, 1.0F), present(footprint.reach) && metal::determinant(jacobian) != 0.0F ? covered() : 0.0F);
    };
    const auto pictured = [&] {
        const Glyph_picture picture{pixels + glyph.first_texel, glyph.texels};
        const auto sample = [&](const float2 offset) { return picture((input.local + jacobian * offset - glyph.picture.xy) / glyph.picture.zw); };
        const float4 color = swept([&](const float shift) { return sample(shift * moving); }, glyph.blur);
        const auto strengthened = [&] {
            const float2 step(drawing.embolden, 0.0F);
            const float4 grown = swept(
                [&](const float shift) {
                    const float2 at = shift * moving;
                    return 0.25F * (sample(at + step) + sample(at - step) + sample(at + step.yx) + sample(at - step.yx));
                },
                glyph.blur);
            return grown.a > color.a ? grown : color;
        };
        return drawing.embolden > 0.0F ? strengthened() : color;
    };
    return opacity > 0.0F ? opacity * (glyph.texels.x > 0U ? pictured() : outlined()) : float4(0.0F);
}

[[kernel]] void glyph_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> field [[texture(1)]],
    constant uchar* const record [[buffer(0)]],
    const device void* const items [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const auto styled = [&](const auto style) {
        const Glyph_field source{style.tile, field};
        const float4 crop(style.tile.crop);
        const float2 scale = crop.zw / float2(texture_extent(output));
        const float2 at = crop.xy + shading::sample_position(gid) * scale;
        output.write(shaded(style, Glyph_site{source, at, metal::max(scale.x, scale.y), source(at)}, items), gid);
    };
    switch (shader_glyph_look(glyph_look)) {
    case shader_glyph_look_solid:
        return styled(*reinterpret_cast<constant shader_glyph_solid*>(record));
    case shader_glyph_look_neon:
        return styled(*reinterpret_cast<constant shader_glyph_neon*>(record));
    case shader_glyph_look_ink:
        return styled(*reinterpret_cast<constant shader_glyph_ink*>(record));
    }
}

[[kernel]] void dry_media(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> stroke [[texture(1)]],
    const metal::texture2d<float> height [[texture(2), function_constant(has_dry_substrate)]],
    constant shader_dry_media& medium [[buffer(0)]],
    constant shader_dry_substrate& substrate [[buffer(1), function_constant(has_dry_substrate)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 position = shading::sample_position(gid);
    const float4 input = stroke.sample(lookup, position / float2(texture_extent(output)));
    const auto page = [&] { return Dry_page{medium, has_dry_substrate ? shader_dry_substrate(substrate) : shader_dry_substrate{}, has_dry_substrate ? height : metal::texture2d<float>()}; };
    const float coverage = metal::saturate(input.x);
    output.write(coverage > 0.0F ? premultiply(medium.color, coverage * page().deposit(position, input.zw, input.y)) : float4(0.0F), gid);
}
