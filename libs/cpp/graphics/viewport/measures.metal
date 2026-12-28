#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "measures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_measured(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(3)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(4)]],
    const constant viewport_measure& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const viewport_measure measure = settings;
    const viewport::View view = viewport::View::from(measure.camera);
    const viewport::Surfaces surfaces{positions, normals, {}, depths, measure.camera.depth};
    const viewport::Surface surface = surfaces.at(pixel, view);
    const float3 axis(measure.axis);
    const float3 normal = measure.faceted != 0U ? viewport::face_normal(surface.across, surface.down, surface.normal) : surface.normal;
    const auto behind = [&] {
        const float front = metal::is_null_texture(scene) ? INFINITY : view.distance(scene.read(pixel));
        const float depth = view.distance(surface.position);
        return present(depth - front, depth > front * (1.0F + measure.tolerance));
    };
    const auto read = [&] {
        switch (measure.reading) {
        case viewport_reading_angle:
            return viewport::angle_between(normal, axis);
        case viewport_reading_heading:
            return viewport::turn_about(normal, axis, float3(measure.north));
        case viewport_reading_reflection:
            return viewport::angle_between(metal::reflect(-surface.eye, normal), axis);
        case viewport_reading_height:
            return metal::dot(surface.position - float3(measure.origin), axis);
        case viewport_reading_depth:
            return view.distance(surface.position);
        case viewport_reading_hidden:
            return behind();
        case viewport_reading_curvature:
            return viewport::curvature(surfaces, pixel, surface, view, measure.reach);
        }
    };
    output.write(surface.coverage > 0.0F ? float4(read(), surface.coverage, 0.0F, 1.0F) : float4(0.0F), pixel);
}

[[kernel]] void viewport_lit(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(3)]],
    const constant viewport_light& settings [[buffer(0)]],
    constant metal_light* const lamps [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const viewport::Surface surface = viewport::Surfaces{positions, normals, {}, depths, settings.camera.depth}.at(pixel, viewport::View::from(settings.camera));
    const float3 ground(settings.ground);
    const auto read = [&] {
        const auto light = [&](const float3 normal, const float aspect) { return settings.ambient + viewport::received(lamps, settings.lamps, surface.position, normal, ground, aspect); };
        const float held = light(surface.normal, settings.aspect);
        return metal::any(ground != 0.0F) ? safe_div(held, light(ground, 1.0F), float(NAN)) : held;
    };
    output.write(surface.coverage > 0.0F ? float4(read(), surface.coverage, 0.0F, 1.0F) : float4(0.0F), pixel);
}
