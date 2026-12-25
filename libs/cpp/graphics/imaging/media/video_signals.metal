#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/imaging/media/video_signals.h"
#include "graphics/shading/color.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto along(const metal::texture2d<float, metal::access::read> signal, const uint2 at) {
    return [=](const int tap) { return clamped(signal, int2(at) + int2(tap, 0)).xyz; };
}

inline auto wired(const video::Clock clock, const metal::texture2d<float, metal::access::read> wires, const uint2 at) {
    return [=, width = int(wires.get_width())](const int tap) {
        const int column = int(at.x) + tap;
        return column >= 0 && column < width ? wires.read(uint2(uint(column), at.y)).xyz : clock.blank((float(column) + 0.5F) / clock.rate);
    };
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void video_scan(metal::texture2d<float, metal::access::write> signal [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float2 step = float2(texture_extent(picture)) / float2(texture_extent(signal));
    const float4 seen = area_average(picture, (float2(at) + 0.5F) * step, step);
    signal.write(float4(video::component_of(metal::powr(metal::max(unpremultiply(seen).rgb, 0.0F), 1.0F / path.raster.gamma)), 0.0F), at);
}

[[kernel]] void video_frequency(metal::texture2d<float, metal::access::write> modulated [[texture(0)]],
    metal::texture2d<float, metal::access::read> signal [[texture(1)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    const video::Clock clock(path, signal.get_width());
    modulated.write(float4(signal.read(at).xyz, video::secam_frequency(clock, at.y, along(signal, at)) / clock.rate), at);
}

[[kernel]] void video_phase(metal::texture2d<float, metal::access::write> modulated [[texture(0)]],
    metal::texture2d<float, metal::access::read> frequency [[texture(1)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 line = grid_position();
    const uint order = video::Clock(path, frequency.get_width()).order(line.y);
    fold(Steps<video_sample_limit>(frequency.get_width()), order % 3U == 2U ? 0.5F : 0.0F, [&](const uint column, const float phase) {
        const uint2 at(column, line.y);
        const float4 held = frequency.read(at);
        modulated.write(float4(held.xyz, phase), at);
        return metal::fract(phase + held.w);
    });
}

[[kernel]] void video_encode(metal::texture2d<float, metal::access::write> wires [[texture(0)]],
    metal::texture2d<float, metal::access::read> signal [[texture(1)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    const video::Clock clock(path, signal.get_width());
    wires.write(float4(video::encoded(clock, at, signal.read(at).w, along(signal, at)), 1.0F), at);
}

[[kernel]] void video_transmit(metal::texture2d<float, metal::access::write> received [[texture(0)]],
    metal::texture2d<float, metal::access::read> wires [[texture(1)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    const video::Clock clock(path, wires.get_width());
    received.write(float4(video::transmitted(clock, at, wired(clock, wires, at)), 1.0F), at);
}

[[kernel]] void video_demodulate(metal::texture2d<float, metal::access::write> colors [[texture(0)]],
    metal::texture2d<float, metal::access::read> wires [[texture(1)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    const video::Clock clock(path, wires.get_width());
    colors.write(video::demodulated(clock, at, wired(clock, wires, at)), at);
}

[[kernel]] void video_decode(metal::texture2d<float, metal::access::write> signal [[texture(0)]],
    metal::texture2d<float, metal::access::read> wires [[texture(1)]],
    metal::texture2d<float, metal::access::read> colors [[texture(2)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    const auto color = [&](const int tap, const uint row) { return clamped(colors, int2(int(at.x) + tap, int(row))); };
    const video::Clock clock(path, wires.get_width());
    signal.write(float4(video::decoded(clock, at, wired(clock, wires, at), color), 1.0F), at);
}

[[kernel]] void video_synchronize(metal::texture2d<float, metal::access::write> light [[texture(0)]],
    metal::texture2d<float, metal::access::read> signal [[texture(1)]],
    constant Video_path& path [[buffer(0)]]) {
    const uint2 at = grid_position();
    const video::Clock clock(path, signal.get_width());
    const float error = video::line_error(clock, at.y);
    const auto component = [&](const float column, const uint row) {
        return sampled(signal, float2(column, float(row) + 0.5F), metal_sampling_code_cubic, 2, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp).xyz;
    };
    light.write(float4(video::shown(clock, float(at.x) + 0.5F, at.y, error, component), 1.0F), at);
}
