#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "marks.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_marked(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(3)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(4)]],
    const metal::texture2d<float, metal::access::read> tone [[texture(5)]],
    const constant viewport_marks& settings [[buffer(0)]],
    constant viewport_mark* const rows [[buffer(1)]],
    constant viewport_plane* const cuts [[buffer(2)]],
    constant hatch_start* const starts [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const viewport_marks marks = settings;
    const viewport::View view = viewport::View::from(marks.camera);
    const viewport::Surfaces surfaces{positions, normals, identities, depths, marks.camera.depth};
    const auto place = surfaces.placed(view);
    const bool grounded = marks.paper == viewport_paper_ground;
    const auto ground = [&] {
        const float2 here = shading::sample_position(pixel);
        const Ray ray = view.ray(here);
        const float way = marks.frame.hit(ray);
        const float3 point = ray.origin + way * ray.direction;
        const float3 normal = marks.frame.normal();
        const bool shown = way > 0.0F && metal::isfinite(way) && view.distance(point) <= view.distance(place(int2(pixel)));
        return viewport::Surface::on(view, here, float4(point, float(shown)), metal::faceforward(normal, ray.direction, normal), viewport_identity{});
    };
    const viewport::Surface surface = grounded ? ground() : surfaces.at(pixel, view);
    const auto darkness = [&] {
        const float held = luminance(clamped(tone, int2(pixel)), float3(marks.weights));
        const float share = metal::saturate(safe_div(held - marks.tone[0], marks.tone[1] - marks.tone[0], float(held >= marks.tone[1])));
        return present(marks.gamma == 1.0F ? share : 1.0F - metal::powr(1.0F - share, 1.0F / marks.gamma), present(held));
    };
    const float dark = metal::is_null_texture(tone) ? 1.0F : darkness();
    const auto drawn = [&] {
        const float4 inside = viewport::marked(marks, rows, cuts, starts, surface, pixel, dark);
        const int2 last = int2(surfaces.extent()) - 1;
        const int rim = view.pixels(marks.outline_width, marks.pixel);
        const auto open = [&](const int2 way) { return 1.0F - metal::saturate(place(metal::clamp(int2(pixel) + rim * way, int2(0), last)).w); };
        const auto edge = [&] { return metal::max(metal::max(open(int2(1, 0)), open(int2(-1, 0))), metal::max(open(int2(0, 1)), open(int2(0, -1)))); };
        const float4 layer = marks.outline_width > 0.0F && !grounded ? source_over(inside, premultiply(float4(marks.outline), edge())) : inside;
        return layer * (surface.coverage * viewport::faded(marks.reach, view.distance(surface.position)));
    };
    output.write(surface.coverage > 0.0F && present(dark) ? drawn() : float4(0.0F), pixel);
}
