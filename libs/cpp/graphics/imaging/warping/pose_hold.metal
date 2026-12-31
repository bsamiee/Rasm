#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "pose_hold.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_pose_timing(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> objects [[texture(1)]],
    const device uint* table [[buffer(0)]],
    constant uint& last [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float number = metal::round(objects.read(at).r);
    const uint timing = number >= 0.0F && number <= float(last) ? table[uint(number)] : 1U;
    output.write(float4(float(timing)), at);
}

[[kernel]] void imaging_pose_kept(metal::texture2d<float, metal::access::write> light [[texture(0)]],
    metal::texture2d<float, metal::access::write> labels [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    metal::texture2d<float, metal::access::read> timing [[texture(3)]],
    metal::texture2d<float> camera [[texture(4)]],
    metal::texture2d<float> previous [[texture(5)]],
    metal::texture2d<float> silhouette [[texture(6)]],
    constant shading_motion_field& field [[buffer(0)]],
    constant float& seconds [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float2 point = graphics::shading::sample_position(at);
    const auto movement = graphics::shading::Motion_reader::over(camera, field, float2(texture_extent(picture)));
    const auto motion = movement(point, seconds);
    const float2 place = point + motion.offset;
    const bool held = !metal::is_null_texture(previous) && !metal::is_null_texture(silhouette) && motion.confidence > 0.0F && !movement.cut(point, seconds)
                      && graphics::shading::inside_extent(place, texture_extent(picture));
    const float2 residual = held ? silhouette.sample(edge_texels, place).yz : float2(0.0F);
    const float2 source = place + residual;
    const bool known = held && graphics::shading::inside_extent(source, texture_extent(picture));
    const float drawing = known ? silhouette.sample(edge_texels, source).r : timing.read(at).r;
    light.write(known ? previous.sample(edge_texels, source) : picture.read(at), at);
    labels.write(float4(drawing, known ? metal::fract(source) - 0.5F : float2(0.0F), 0.0F), at);
}

[[kernel]] void imaging_pose_ground(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> timing [[texture(2)]]) {
    const uint2 at = grid_position();
    output.write(uint(timing.read(at).r) % imaging_pose_stride == 1U ? picture.read(at) : float4(0.0F), at);
}

[[kernel]] void imaging_pose_shown(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> timing [[texture(2)]],
    metal::texture2d<float, metal::access::read> plate [[texture(3)]],
    metal::texture2d<float, metal::access::read> fill [[texture(4)]],
    const metal::array<metal::texture2d<float, metal::access::read>, imaging_pose_layers> light [[texture(5)]],
    const metal::array<metal::texture2d<float, metal::access::read>, imaging_pose_layers> labels [[texture(5 + imaging_pose_layers)]],
    constant uint& frame [[buffer(0)]]) {
    struct Scene {
        uint top;
        uint layer;
        uint donor;
    };

    const uint2 at = grid_position();
    const uint current = uint(timing.read(at).r);
    const uint duration = current % imaging_pose_stride;
    const uint live = frame % duration == 0U ? current : 0U;
    const Scene scene = fold(Steps<imaging_pose_layers>(), Scene{live, imaging_pose_layers, imaging_pose_layers}, [&](const uint index, const Scene seen) {
        const uint frames = index + 2U;
        const uint past = !metal::is_null_texture(labels[index]) && frame % frames != 0U ? uint(labels[index].read(at).r) : 0U;
        const bool front = past % imaging_pose_stride == frames && past > seen.top;
        const bool clear = past == 1U && (frames == duration || seen.donor == imaging_pose_layers);
        return Scene{front ? past : seen.top, front ? index : seen.layer, clear ? index : seen.donor};
    });
    const auto spread = [&] {
        const float4 sum = metal::is_null_texture(fill) ? float4(0.0F) : fill.read(at);
        return sum.a > 0.0F ? float4(sum.rgb / sum.a, 1.0F) : float4(0.0F);
    };
    const auto ground = [&] { return !metal::is_null_texture(plate) ? plate.read(at) : scene.donor < imaging_pose_layers ? light[scene.donor].read(at) : spread(); };
    output.write(scene.layer < imaging_pose_layers ? light[scene.layer].read(at) : live > 0U ? picture.read(at) : ground(), at);
}
