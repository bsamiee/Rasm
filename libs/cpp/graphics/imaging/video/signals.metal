#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "signals.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [CAMERA]

[[kernel]] void imaging_video_scan(metal::texture2d<float, metal::access::write> signal [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> later [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    constant Video_signal& sent [[buffer(0)]],
    constant Video_camera& camera [[buffer(1)]]) {
    const uint2 at = grid_position();
    const int column = int(at.x);
    const auto clock = video::Raster_clock::of(sent, signal.get_width());
    const Video_raster raster = clock.signal.standard.raster;
    const float gamma = clock.signal.standard.gamma;
    const auto scene = clock.field(at.y) != 0U && !metal::is_null_texture(later) ? later : picture;
    const float2 texels = float2(texture_extent(scene));
    const float2 step(1.0F / (raster.picture * clock.rate), 1.0F / float(raster.active));
    const float2 center(clock.along(column), (float(clock.row(at.y)) + 0.5F) * step.y);
    const auto light = [&](const float2 place) { return metal::max(unpremultiply(area_average(scene, place * texels, step * texels)).rgb, 0.0F); };
    const auto registered = [&](const float2 place) {
        const float2 share(texels.y / texels.x, 1.0F);
        const bool apart = metal::any(float2(camera.red) != 0.0F || float2(camera.blue) != 0.0F);
        const float3 green = light(place);
        return apart ? float3(light(place - share * float2(camera.red)).r, green.g, light(place - share * float2(camera.blue)).b) : green;
    };
    const auto lagging = [&](const float3 seen) {
        const float3 held = metal::powr(metal::max(video::rgb_of(prior.read(at).xyz), 0.0F), gamma);
        return metal::mix(seen, held, metal::exp(-raster.line * float(raster.lines) / camera.lag));
    };
    const auto taken = [&](const float2 place) {
        const float3 seen = metal::exp2(camera.exposure) * registered(place);
        return metal::powr(camera.lag > 0.0F && !metal::is_null_texture(prior) ? lagging(seen) : seen, 1.0F / gamma);
    };
    const auto outlined = [&](const float3 level) {
        const float2 reach = float2(camera.detail_time / raster.picture, step.y);
        const auto luma = [&](const float2 offset) { return metal::dot(video::luma_weights, taken(center + offset)); };
        const float around = 0.25F * (luma(float2(reach.x, 0.0F)) + luma(float2(-reach.x, 0.0F)) + luma(float2(0.0F, reach.y)) + luma(float2(0.0F, -reach.y)));
        return level + camera.detail * (metal::dot(video::luma_weights, level) - around);
    };
    const auto encoded = [&] {
        const float3 level = taken(center);
        const float3 drawn = camera.detail > 0.0F ? outlined(level) : level;
        const float3 cut = metal::max(camera.clip > 0.0F ? metal::min(drawn, camera.clip) : drawn, 0.0F);
        return video::component_of(cut + camera.noise * clock.grain(video::Disturbance::camera, column, at.y).xyz);
    };
    const auto raised = [&] { return encoded() * (1.0F - camera.setup) + float3(camera.setup, 0.0F, 0.0F); };
    signal.write(clock.seen(column, at.y) ? float4(raised(), 1.0F) : clock.blank(column, at.y), at);
}

// --- [ENCODING]

[[kernel, required_threads_per_threadgroup(video_phase_lanes, 1, 1)]] void imaging_video_phase(metal::texture2d<float, metal::access::write> modulated [[texture(0)]],
    metal::texture2d<float, metal::access::read> signal [[texture(1)]],
    constant Video_signal& sent [[buffer(0)]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint line = grid_position().y;
    const uint width = signal.get_width();
    const auto clock = video::Raster_clock::of(sent, width);
    const uint kind = uint(clock.order(line) & 1U);
    fold(Steps<video_sample_limit / video_phase_lanes>((width + video_phase_lanes - 1U) / video_phase_lanes), 0.0F, [&](const uint block, const float turns) {
        const uint2 at(block * video_phase_lanes + lane, line);
        const float4 held = at.x < width ? signal.read(at) : float4(0.0F);
        const float step = metal::clamp(held.yz[kind] * video::secam_deviation[kind], -video::secam_swing, video::secam_swing) / clock.rate;
        const float before = turns + metal::simd_prefix_exclusive_sum(step);
        at.x < width ? modulated.write(float4(held.x, before, 0.0F, 1.0F), at) : void();
        return turns + metal::simd_sum(step);
    });
}

[[kernel, required_threads_per_threadgroup(video_lanes, 1, 1)]] void imaging_video_encode(metal::texture2d<float, metal::access::write> wires [[texture(0)]],
    metal::texture2d<float, metal::access::read> component [[texture(1)]],
    constant Video_signal& sent [[buffer(0)]],
    const uint own [[thread_index_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup float4 weights[video_tap_limit];
    threadgroup float4 samples[video_window_limit];
    const uint2 at = grid_position();
    const video::Line_group stretch{weights, samples, own, group.x, int(at.x)};
    const float4 value = video::encoded(video::Raster_clock::of(sent, component.get_width()), stretch, at.y, video::Scanlines{component});
    metal::all(at < texture_extent(wires)) ? wires.write(value, at) : void();
}

// --- [WIRES]

[[kernel, required_threads_per_threadgroup(video_lanes, 1, 1)]] void imaging_video_patch(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> wires [[texture(1)]],
    metal::texture2d<float, metal::access::read> drive [[texture(2)]],
    constant Video_signal& sent [[buffer(0)]],
    constant Video_patch& patch [[buffer(1)]],
    const uint own [[thread_index_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup float4 weights[video_tap_limit];
    threadgroup float4 samples[video_window_limit];
    const uint2 at = grid_position();
    const auto driving = [&](const int column, const int line) { return metal::is_null_texture(drive) ? float4(0.0F) : video::Scanlines{drive}(column, line); };
    const video::Line_group stretch{weights, samples, own, group.x, int(at.x)};
    const float4 value = video::patched(video::Raster_clock::of(sent, wires.get_width()), patch, stretch, at.y, video::Scanlines{wires}, driving);
    metal::all(at < texture_extent(output)) ? output.write(value, at) : void();
}

[[kernel, required_threads_per_threadgroup(video_lanes, 1, 1)]] void imaging_video_transmit(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> wires [[texture(1)]],
    constant Video_signal& sent [[buffer(0)]],
    constant Video_channel& channel [[buffer(1)]],
    const uint own [[thread_index_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup float4 weights[video_tap_limit];
    threadgroup float4 samples[video_window_limit];
    const uint2 at = grid_position();
    const video::Line_group stretch{weights, samples, own, group.x, int(at.x)};
    const float4 value = video::transmitted(video::Raster_clock::of(sent, wires.get_width()), channel, stretch, at.y, video::Scanlines{wires});
    metal::all(at < texture_extent(output)) ? output.write(value, at) : void();
}

// --- [DECODING]

[[kernel, required_threads_per_threadgroup(video_lanes, 1, 1)]] void imaging_video_demodulate(metal::texture2d<float, metal::access::write> colors [[texture(0)]],
    metal::texture2d<float, metal::access::read> wires [[texture(1)]],
    constant Video_signal& sent [[buffer(0)]],
    constant Video_decoder& decoder [[buffer(1)]],
    const uint own [[thread_index_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup float4 weights[video_tap_limit];
    threadgroup float4 samples[video_window_limit];
    const uint2 at = grid_position();
    const video::Line_group stretch{weights, samples, own, group.x, int(at.x)};
    const float4 value = video::demodulated(video::Raster_clock::of(sent, wires.get_width()), decoder, stretch, at.y, video::Scanlines{wires});
    metal::all(at < texture_extent(colors)) ? colors.write(value, at) : void();
}

[[kernel, required_threads_per_threadgroup(video_lanes, 1, 1)]] void imaging_video_decode(metal::texture2d<float, metal::access::write> component [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    constant Video_signal& sent [[buffer(0)]],
    constant Video_decoder& decoder [[buffer(1)]],
    const uint own [[thread_index_in_threadgroup]],
    const uint2 group [[threads_per_threadgroup]]) {
    threadgroup float4 weights[video_tap_limit];
    threadgroup float4 samples[video_window_limit];
    const uint2 at = grid_position();
    const video::Line_group stretch{weights, samples, own, group.x, int(at.x)};
    const float4 value = video::decoded(video::Raster_clock::of(sent, colors.get_width()), decoder, stretch, at.y, video::Scanlines{colors});
    metal::all(at < texture_extent(component)) ? component.write(value, at) : void();
}

// --- [SYNCHRONIZING]

[[kernel, required_threads_per_threadgroup(video_lanes, 1, 1)]] void imaging_video_measure(metal::texture2d<float, metal::access::write> pulses [[texture(0)]],
    metal::texture2d<float, metal::access::read> component [[texture(1)]],
    constant Video_signal& sent [[buffer(0)]],
    const uint own [[thread_index_in_threadgroup]]) {
    constexpr uint taps = 16U;
    constexpr uint window = 2U * video_lanes;
    threadgroup float depths[video_lanes];
    threadgroup float4 samples[window];
    const uint line = grid_position().y;
    const auto clock = video::Raster_clock::of(sent, component.get_width());
    const video::Scanlines read{component};
    const float period = clock.signal.standard.raster.line;
    const float sync = clock.signal.standard.raster.sync;
    const auto candidate = [&](const uint index) { return float(index) / float(video_lanes) * period; };
    const auto luma = [&](const float time) { return read(int(metal::floor(time * clock.rate)), int(line)).x; };
    depths[own] = fold(Steps<taps>(), 0.0F, [&](const uint tap, const float held) { return held + luma(candidate(own) + (float(tap) + 0.5F) / float(taps) * sync) / float(taps); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const float3 deepest = fold(Steps<video_lanes>(), float3(INFINITY, 0.0F, 0.0F), [&](const uint index, const float3 held) {
        return float3(depths[index] < held.x ? float2(depths[index], float(index)) : held.xy, held.z + depths[index] / float(video_lanes));
    });
    const float start = candidate(uint(deepest.y));
    const int first = int(metal::floor((start - 0.5F * sync) * clock.rate));
    const int stride = int(metal::ceil(2.5F * sync * clock.rate / float(window)));
    each(Steps<2U>(), [&](const uint half_of) {
        const uint index = 2U * own + half_of;
        const int column = first + stride * int(index);
        samples[index] = float4(read(column, int(line)).xyz, (float(column) + 0.5F) / clock.rate - start);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto mean = [&](const float2 span) {
        const float4 sum = fold(Steps<window>(), float4(0.0F), [&](const uint index, const float4 held) {
            const float4 seen = samples[index];
            return seen.w >= span.x && seen.w < span.y ? held + float4(seen.xyz, 1.0F) : held;
        });
        return safe_div(sum.xyz, float3(sum.w));
    };
    const auto publish = [&] {
        const float porch = mean(float2(1.15F, 1.95F) * sync).x;
        const float middle = 0.5F * (porch + deepest.x);
        const float slope = 2.0F / metal::max(porch - deepest.x, FLT_EPSILON);
        const float2 weighed = fold(Steps<window>(), float2(0.0F), [&](const uint index, const float2 held) {
            const float4 seen = samples[index];
            const float weight = metal::abs(seen.w - 0.5F * sync) < sync ? metal::saturate(0.5F + slope * (middle - seen.x)) : 0.0F;
            return held + weight * float2(seen.w, 1.0F);
        });
        const float edge = safe_div(weighed.x, weighed.y, 0.5F * sync) - 0.5F * sync;
        const float offset = (start + edge) / period;
        const float2 burst = edge + metal::mix(float2(video::burst_span.x), float2(video::burst_span.y), float2(0.35F, 0.65F));
        pulses.write(float4(offset - metal::rint(offset), mean(edge + float2(0.25F, 0.75F) * sync).x, porch, deepest.z), uint2(0U, line));
        pulses.write(float4(mean(burst).yz, 0.0F, 1.0F), uint2(1U, line));
    };
    own == 0U ? publish() : void();
}

[[kernel, required_threads_per_threadgroup(1, 1, 1)]] void imaging_video_lock(metal::texture2d<float, metal::access::write> timing [[texture(0)]],
    metal::texture2d<float, metal::access::read> pulses [[texture(1)]],
    metal::texture2d<float, metal::access::read> prior [[texture(2)]],
    constant Video_signal& sent [[buffer(0)]],
    constant Video_receiver& receiver [[buffer(1)]]) {
    const Video_receiver set = receiver;
    const video::Raster_clock clock{sent, 1.0F};
    const Video_raster raster = clock.signal.standard.raster;
    const bool settled = !metal::is_null_texture(prior);
    const uint before = settled ? 0U : metal::min(uint(video_settling_lines), raster.lines);
    const auto kept = [&] {
        const float4 sweep = prior.read(uint2(0U, 0U));
        const float4 levels = prior.read(uint2(0U, 1U));
        return video::Oscillators{sweep.x, sweep.y, uint(sweep.z), levels.xy, levels.zw};
    };
    each(Steps<video_line_limit>(raster.lines), [&](const uint row) { timing.write(float4(0.0F), uint2(2U, row)); });
    const auto last = fold(Steps<video_line_limit + video_settling_lines>(raster.lines + before),
        settled ? kept() : video::Oscillators::resting(clock, (raster.lines - before) % raster.lines),
        [&](const uint index, const video::Oscillators held) {
            const uint line = (index + raster.lines - before) % raster.lines;
            const video::Oscillators next = held.followed(clock, set, pulses.read(uint2(0U, line)), pulses.read(uint2(1U, line)).xy);
            const int row = next.row(clock, set.vertical_roll);
            const auto draw = [&] {
                const float gain = metal::mix(1.0F, -video::sync_level / video::Oscillators::depth(next.levels), set.leveling);
                timing.write(float4(float(line), next.phase, gain, set.leveling * next.levels.y), uint2(1U, uint(row)));
                timing.write(float4(next.color(clock, set), 1.0F, 1.0F), uint2(2U, uint(row)));
            };
            (index >= before && row >= 0 && row < int(raster.active)) ? draw() : void();
            return next;
        });
    timing.write(float4(last.phase, last.down, float(last.field), 1.0F), uint2(0U, 0U));
    timing.write(float4(last.levels, last.burst), uint2(0U, 1U));
}

[[kernel]] void imaging_video_sweep(metal::texture2d<float, metal::access::write> light [[texture(0)]],
    metal::texture2d<float, metal::access::read> component [[texture(1)]],
    metal::texture2d<float, metal::access::read> timing [[texture(2)]],
    constant Video_signal& sent [[buffer(0)]],
    constant Video_receiver& receiver [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float along = (float(at.x) + 0.5F) / float(light.get_width());
    const auto clock = video::Raster_clock::of(sent, component.get_width());
    light.write(float4(video::swept(clock, receiver, along, timing.read(uint2(1U, at.y)), timing.read(uint2(2U, at.y)), video::Scanlines{component}), 1.0F), at);
}
