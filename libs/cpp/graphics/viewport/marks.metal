#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "marks.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_marked(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> tone [[texture(2)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(4)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(5)]],
    const constant viewport_marks& settings [[buffer(0)]],
    constant viewport_mark* const rows [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const viewport_marks marks = settings;
    const viewport::View view = viewport::View::from(marks.camera);
    const viewport::Surfaces surfaces{positions, normals, identities, depths, marks.camera.depth};
    const viewport::Surface surface = surfaces.at(pixel, view);
    const auto darkness = [&] {
        const float held = metal::dot(unpremultiply_translucent(clamped(tone, int2(pixel))).rgb, float3(marks.weights));
        const float share = metal::saturate(safe_div(held - marks.tone[0], marks.tone[1] - marks.tone[0], float(held >= marks.tone[1])));
        return present(marks.gamma == 1.0F ? share : 1.0F - metal::powr(1.0F - share, 1.0F / marks.gamma), present(held));
    };
    const float dark = metal::is_null_texture(tone) ? 1.0F : darkness();
    const auto drawn = [&] {
        const float4 inside = viewport::marked(marks, rows, surface, pixel, dark);
        const auto place = surfaces.placed(view);
        const int2 last = int2(surfaces.extent()) - 1;
        const auto open = [&](const int2 way) { return 1.0F - metal::saturate(place(metal::clamp(int2(pixel) + int(marks.outline_width) * way, int2(0), last)).w); };
        const auto edge = [&] { return metal::max(metal::max(open(int2(1, 0)), open(int2(-1, 0))), metal::max(open(int2(0, 1)), open(int2(0, -1)))); };
        const float4 layer = marks.outline_width > 0U ? source_over(inside, premultiply(float4(marks.outline), edge())) : inside;
        return layer * (surface.coverage * viewport::faded(marks.reach, view.distance(surface.position)));
    };
    output.write(surface.coverage > 0.0F && present(dark) ? drawn() : float4(0.0F), pixel);
}

[[kernel]] void viewport_plane_marked(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const constant viewport_marks& settings [[buffer(0)]],
    constant viewport_mark* const rows [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const viewport_marks marks = settings;
    const viewport::View view = viewport::View::from(marks.camera);
    const auto met = [&](const float2 offset) {
        const Ray ray = view.ray(shading::sample_position(pixel) + offset);
        const float way = marks.frame.hit(ray);
        return present(ray.origin + way * ray.direction, way > 0.0F && metal::isfinite(way));
    };
    const float3 center = met(float2(0.0F));
    const auto step = [&](const float2 way) {
        const float3 after = met(way);
        const auto before = [&] {
            const float3 behind = center - met(-way);
            return present(behind) ? behind : float3(0.0F);
        };
        return present(after) ? after - center : before();
    };
    const float distance = view.distance(center);
    const auto drawn = [&] {
        const viewport::Surface surface{
            center, marks.frame.normal(), step(float2(1.0F, 0.0F)), step(float2(0.0F, 1.0F)), -view.ray(shading::sample_position(pixel)).direction, 1.0F, viewport_identity{}
        };
        return viewport::marked(marks, rows, surface, pixel, 1.0F) * viewport::faded(marks.reach, distance);
    };
    output.write(present(center) && distance <= view.distance(positions.read(pixel)) ? drawn() : float4(0.0F), pixel);
}
