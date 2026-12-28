#pragma once

#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "signals.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Video_transport {
    float head_step PARAMETER(parameter_unit_second, -3e-5F, 3e-5F, "Time a line jumps by where one head takes over from the other, which stretched tape gives back over the field");
    float head_lines PARAMETER(parameter_unit_one, 0.0F, 2048.0F, "Lines before the end of a field where one head takes over from the other, at any height of the picture") USUAL(0.0F, 20.0F);
    float jitter PARAMETER(parameter_unit_second, 0.0F, 1e-5F, "Deviation of line timing");
    float wow PARAMETER(parameter_unit_second, 0.0F, 3e-5F, "Slow swing of line timing from stretched tape");
    float wow_lines PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Lines one swing spans");
    float tracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Signal lost where the head leaves its track");
    float tracking_position PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of that band down the field");
    float tracking_height PARAMETER(parameter_unit_one, 1e-4F, 1.0F, "Extent of that band as a share of the field");
    float clog PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Signal lost by one of the two heads, which leaves every other pass from switch to switch in noise");
    float correction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the timing error a time base corrector takes out");
    float driven_time PARAMETER(parameter_unit_second, -1e-4F, 1e-4F, "Time a line is moved by where the driving picture is white along it") USUAL(-1e-5F, 1e-5F);
    float driven_tracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Signal lost where the driving picture is white");
} Video_transport;

typedef struct Video_tape {
    Video_decoder input MEANING("How the deck tells color from luma on composite or separate wires");
    Video_band band;
    Video_transport transport;
    float deviation PARAMETER(parameter_unit_hertz, 0.0F, 1e8F, "Swing of the luma carrier from black to white, 0 for no tape") USUAL(5e5F, 5e6F);
    float emphasis PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Boost of fine luma before recording, less 1");
    float emphasis_time PARAMETER(parameter_unit_second, 1e-8F, 1e-4F, "Time constant of that boost");
    float clip PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Boosted level the recorder clips at, which smears bright edges, 0 without limit");
    float carrier_noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tape noise over the recorded carrier, which gives fine luma noise and near 1 clicks") USUAL(0.005F, 0.1F);
    float chroma_noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color noise on a good track") USUAL(0.002F, 0.03F);
    float hue_noise PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of hue from line to line");
    float comb PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of color taken from the line above against crosstalk between tracks");
    float dropouts PARAMETER(parameter_unit_hertz, 0.0F, 1e5F, "Flakes of missing oxide passing the head each second") USUAL(0.0F, 600.0F);
    float driven_dropouts PARAMETER(parameter_unit_hertz, 0.0F, 1e5F, "Flakes added each second where the driving picture is white") USUAL(0.0F, 6000.0F);
    float dropout_length PARAMETER(parameter_unit_second, 0.0F, 1e-3F, "Mean time a dropout hides the signal");
    float compensation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of dropouts the player fills with the line above");
} Video_tape;

static_assert(sizeof(Video_transport) == 48U && alignof(Video_transport) == 4U);
static_assert(sizeof(Video_tape) == 164U && alignof(Video_tape) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Video_transport video_transport_vhs = {.head_step = 4e-6F, .head_lines = 7.0F, .jitter = 2e-8F, .wow = 4e-8F, .wow_lines = 60.0F};
PRESET Video_transport video_transport_vhs_long_play = {.head_step = 7e-6F, .head_lines = 7.0F, .jitter = 5e-8F, .wow = 1.2e-7F, .wow_lines = 60.0F};

PRESET Video_tape video_tape_vhs = {
    .input = video_decoder_trap,
    .band = {.luma = 3e6F, .chroma = {4e5F, 4e5F}, .lobes = 2.0F, .delay = 2.5e-7F},
    .transport = video_transport_vhs,
    .deviation = 0.714e6F,
    .emphasis = 4.0F,
    .emphasis_time = 1.3e-6F,
    .clip = 1.6F,
    .carrier_noise = 0.03F,
    .chroma_noise = 0.0126F,
    .hue_noise = 0.04F,
    .comb = 0.5F,
    .dropouts = 6.0F,
    .dropout_length = 8e-6F,
    .compensation = 0.9F
};
PRESET Video_tape video_tape_vhs_long_play = {
    .input = video_decoder_trap,
    .band = {.luma = 2.4e6F, .chroma = {3e5F, 3e5F}, .lobes = 2.0F, .delay = 4e-7F},
    .transport = video_transport_vhs_long_play,
    .deviation = 0.714e6F,
    .emphasis = 4.0F,
    .emphasis_time = 1.3e-6F,
    .clip = 1.5F,
    .carrier_noise = 0.065F,
    .chroma_noise = 0.025F,
    .hue_noise = 0.08F,
    .comb = 0.5F,
    .dropouts = 60.0F,
    .dropout_length = 1e-5F,
    .compensation = 0.7F
};
PRESET Video_tape video_tape_super_vhs = {
    .input = video_decoder_comb,
    .band = {.luma = 5e6F, .chroma = {4e5F, 4e5F}, .lobes = 2.0F, .delay = 1.5e-7F},
    .transport = video_transport_vhs,
    .deviation = 1.14e6F,
    .emphasis = 4.0F,
    .emphasis_time = 1.3e-6F,
    .clip = 2.1F,
    .carrier_noise = 0.022F,
    .chroma_noise = 0.01F,
    .hue_noise = 0.03F,
    .comb = 0.5F,
    .dropouts = 3.0F,
    .dropout_length = 8e-6F,
    .compensation = 0.95F
};
PRESET Video_tape video_tape_betacam_sp = {
    .input = video_decoder_studio,
    .band = {.luma = 4.5e6F, .chroma = {1.5e6F, 1.5e6F}, .lobes = 3.0F},
    .transport = {.correction = 1.0F},
    .deviation = 1.43e6F,
    .emphasis = 2.0F,
    .emphasis_time = 6e-7F,
    .clip = 2.5F,
    .carrier_noise = 0.0095F,
    .chroma_noise = 0.0022F,
    .dropouts = 0.5F,
    .dropout_length = 6e-6F,
    .compensation = 1.0F
};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace video {

[[gnu::always_inline]] static inline auto clipped(const Video_tape tape, const float level) -> float {
    return tape.clip > 0.0F ? metal::clamp(level, 1.0F + sync_level - tape.clip, tape.clip) : level;
}

// --- [TRANSPORT]

struct Head_pass {
    uint head;
    float share;
};

[[gnu::always_inline]] static inline auto head_pass(const Raster_clock clock, const float head_lines, const uint line) -> Head_pass {
    const uint field = clock.field(line);
    const float passes = (float(clock.within(line)) + 0.5F + head_lines) / float(clock.field_lines(field));
    const float ended = metal::floor(passes);
    return {clock.signal.frame * clock.fields() + field + uint(ended), passes - ended};
}

[[gnu::always_inline]] static inline auto tracked(const Raster_clock clock, const Video_transport transport, const uint line, const float driving) -> float {
    const uint field = clock.field(line);
    const float away = (float(clock.within(line)) + 0.5F) / float(clock.field_lines(field)) - transport.tracking_position;
    const float reach = 2.0F * metal::abs(away - metal::rint(away)) / metal::max(transport.tracking_height, FLT_EPSILON);
    const bool clogged = (head_pass(clock, transport.head_lines, line).head & 1U) != 0U;
    const float strength = (1.0F - transport.tracking * (1.0F - metal::smoothstep(0.0F, 1.0F, reach))) * (1.0F - transport.driven_tracking * metal::saturate(driving));
    return clogged ? strength * (1.0F - transport.clog) : strength;
}

[[gnu::always_inline]] static inline auto line_error(const Raster_clock clock, const Video_transport transport, const uint line, const float driving) -> float {
    const float period = clock.signal.standard.raster.line;
    const float swing = transport.head_step * (1.0F - head_pass(clock, transport.head_lines, line).share);
    const float envelope = metal::max(tracked(clock, transport, line, driving), FLT_EPSILON);
    const float error = swing + clock.wander(Disturbance::wow, transport.wow, transport.wow_lines, line) + clock.wander(Disturbance::jitter, transport.jitter / (envelope * envelope), 1.0F, line)
                        + transport.driven_time * driving;
    return metal::clamp((1.0F - transport.correction) * error, -period, period);
}

// --- [RECORDING]

[[gnu::always_inline]] static inline auto dropout(const Raster_clock clock, const Video_tape tape, const float rate, const int column, const uint line) -> uint {
    constexpr uint bins = 4U;
    constexpr uint bins_per_lifetime = 16U;
    constexpr uint retained_lifetimes = 8U;
    const float span = clock.signal.standard.raster.line;
    const float tick = span / float(ticks_per_line);
    const float interval = metal::min(span / float(bins), 1.0F / (rate * float(bins_per_lifetime)));
    const uint ticks = uint(metal::ceil(metal::max(interval, tape.dropout_length / float(bins_per_lifetime)) / tick));
    const ulong phase = clock.order(line) * ticks_per_line + ulong((float(column) + 0.5F) / clock.rate / tick);
    const ulong address = phase / ticks;
    const float period = float(ticks) * tick;
    const float offset = float(phase - address * ticks) * tick;
    const uint stream = clock.lasting(Disturbance::dropout);
    const float chance = -expm1(-rate * period);
    return fold(
        Steps<bins_per_lifetime * retained_lifetimes + 1U>(metal::ceil(float(retained_lifetimes) * tape.dropout_length / period) + 1.0F),
        0U,
        [&](const uint behind, const uint prior) {
            const ulong at = address - behind;
            const float4 draw = unit_draws(uint(at), uint(at >> 32U), stream);
            const float since = offset + (float(behind) - draw.y) * period;
            const bool lost = draw.x < chance && since >= 0.0F && since < -tape.dropout_length * metal::log(draw.z);
            return prior | (lost ? draw.w < tape.compensation ? 2U : 1U : 0U);
        },
        [](const uint state) { return (state & 1U) == 0U; });
}

template <typename Read>
[[gnu::always_inline]] static inline auto recorded(const Raster_clock clock, const Video_tape tape, const thread Line_group& group, const uint line, const float driving, const Read signal) -> float4 {
    const float decay = metal::exp(-1.0F / metal::max(tape.emphasis_time * clock.rate, FLT_EPSILON));
    const float quick = decay / (1.0F + tape.emphasis * (1.0F - decay));
    const auto lift = [=](const float after) { return float4(after > 0.5F ? (quick - decay) * metal::powr(quick, after - 1.0F) : 1.0F); };
    const Filter filter{0, tape.emphasis > 0.0F ? int(metal::min(-settling / metal::log(quick), float(video_reach_limit))) : 0, lift};
    const float luma = clipped(tape, group(filter, 0.0F, [&](const int column) { return float4(signal(column, int(line)).x); }).x);
    const float2 chroma = signal(group.column, int(line)).yz;
    const float rate = tape.dropouts + tape.driven_dropouts * metal::saturate(driving);
    const uint state = rate > 0.0F && tape.dropout_length > 0.0F ? dropout(clock, tape, rate, group.column, line) : 0U;
    const float strength = (state & 1U) != 0U ? 0.0F : tracked(clock, tape.transport, line, driving);
    const float clarity = strength / metal::max(tape.carrier_noise, FLT_EPSILON);
    const float spread = M_SQRT1_2_F * tape.carrier_noise * metal::sqrt(clock.rate / ((1.0F - sync_level) * tape.deviation + 2.0F * clock.width(tape.band.luma)));
    const float4 grain = clock.grain(Disturbance::carrier, group.column, line);
    const auto turns = [&](const float2 drift) { return metal::fast::atan2(spread * drift.y, strength + spread * drift.x) / math_tau; };
    const float slip = spread > 0.0F ? turns(grain.xy) - turns(clock.grain(Disturbance::carrier, group.column - 1, line).xy) : 0.0F;
    const float heard = luma * -expm1(-clarity * clarity) + (slip - metal::rint(slip)) * clock.rate / tape.deviation;
    return float4(heard, strength * chroma + tape.chroma_noise * clock.density(tape.band.chroma[0]) * grain.zw, float(state == 2U));
}

// --- [PLAYBACK]

template <typename Read>
[[gnu::always_inline]] static inline auto played(const Raster_clock clock, const Video_tape tape, const thread Line_group& group, const uint line, const float driving, const Read track) -> float4 {
    const Low_pass pass = clock.pass(tape.band);
    const float lag = metal::max(tape.emphasis_time * clock.rate, FLT_EPSILON);
    const float lifted = tape.emphasis * -expm1(-1.0F / lag);
    const auto response = [=](const float after) {
        const float4 direct = pass(after);
        const float late = lifted * metal::smoothstep(-0.5F, 0.5F, pass.cutoff.x * after) * metal::fast::exp(-metal::max(after, 0.0F) / lag);
        return float4(2.0F * pass.cutoff.x * direct.x + late, direct.yzw);
    };
    const Filter filter{-pass.reach(), metal::max(pass.reach(), tape.emphasis > 0.0F ? int(metal::min(settling * lag, float(2 * video_reach_limit))) : 0), response};
    const auto filled = [&](const int column, const int row) {
        const float4 own = track(column, row);
        return own.w > 0.0F ? track(column, row - 1) : own;
    };
    const float4 heard = group(filter, -line_error(clock, tape.transport, line, driving) * clock.rate, [&](const int column) {
        const float4 own = filled(column, int(line));
        return tape.comb > 0.0F ? float4(own.x, metal::mix(own.yz, filled(column, int(line) - 1).yz, tape.comb), 0.0F) : own;
    });
    const float turn = clock.wander(Disturbance::hue, tape.hue_noise, 1.0F, line);
    return float4(tape.clip > 0.0F ? metal::clamp(heard.x, 1.5F * sync_level, tape.clip) : heard.x, rotation(turn) * heard.yz, 1.0F);
}

}

#endif
