#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

#include "displays.h"
#include "signals.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float sync_level = -0.4F;
constexpr constant float dark_clip = 2.0F / 3.0F;
constexpr constant float carrier_depth = 0.625F;
constexpr constant float burst_level = 0.2F;
constexpr constant float2 burst_span(5.3e-6F, 7.8e-6F);
constexpr constant float3 color_scale(1.0F, 0.492F, 0.877F);
constexpr constant float2 secam_rest(4.25e6F, 4.40625e6F);
constexpr constant float2 secam_deviation(2.3e5F * 1.505F / 0.492F, 2.8e5F * -1.902F / 0.877F);
constexpr constant float secam_level = 0.115F;
constexpr constant float secam_swing = 5.06e5F;
constexpr constant float uniform_width = 3.46410162F;
constexpr constant uint ticks_per_line = 1U << 16U;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Disturbance : uint { camera, receiver, cable, jitter, wow, head_switch, carrier, dropout, hue, count };

// --- [FILTERS]

struct Low_pass {
    float4 cutoff;
    float4 delay;
    float lobes;

    auto reach() const -> int {
        const float4 span = lobes / (2.0F * cutoff) + metal::abs(delay);
        return int(metal::ceil(metal::min(metal::max3(span.x, span.y, metal::max(span.z, span.w)), float(imaging_video_reach_limit))));
    }

    auto operator()(const float after) const -> float4 {
        const float4 lobe = math_tau * cutoff * (after - delay);
        const float4 window = metal::fast::cos(metal::min(metal::abs(lobe) * (0.5F / lobes), M_PI_2_F));
        return window * window * metal::select(metal::fast::sin(lobe) / lobe, float4(1.0F), metal::abs(lobe) < FLT_EPSILON);
    }
};

template <typename Weight>
struct Filter {
    int first;
    int last;
    Weight weight;

    auto taps() const -> Steps<imaging_video_tap_limit> { return Steps<imaging_video_tap_limit>(uint(metal::max(last - first + 1, 0))); }

    template <typename Read>
    auto operator()(const float place, const Read read) const -> float4 {
        const int middle = int(metal::floor(place));
        const float offset = place - 0.5F - float(middle);
        const metal::float2x4 sum = fold(taps(), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 held) {
            const int tap = first + int(index);
            const float4 share = weight(float(tap) + offset);
            return held + metal::float2x4(share * read(middle - tap), share);
        });
        return sum[0] / sum[1];
    }
};

template <typename Weight>
Filter(int, int, Weight) -> Filter<Weight>;

// --- [CLOCK]

struct Scanlines {
    metal::texture2d<float, metal::access::read> signal;

    auto operator()(const int column, const int line) const -> float4 {
        const int2 extent = int2(texture_extent(signal));
        const int at = wrapped_index(shading_texture_wrap_periodic, column, extent.x);
        return signal.read(uint2(uint(at), uint(wrapped_index(shading_texture_wrap_periodic, line + (column - at) / extent.x, extent.y))));
    }
};

struct Raster_clock {
    imaging_video_signal signal;
    float rate;

    static auto of(const imaging_video_signal signal, const uint width) -> Raster_clock { return {signal, float(width) / signal.standard.raster.line}; }

    // --- [BANDS]

    auto width(const float hertz) const -> float { return hertz > 0.0F ? metal::min(hertz, 0.5F * rate) : 0.5F * rate; }

    auto density(const float hertz) const -> float { return metal::sqrt(0.5F * rate / width(hertz)); }

    auto pass(const float hertz, const float lobes) const -> Low_pass { return {float4(width(hertz) / rate), float4(0.0F), metal::max(lobes, 1.0F)}; }

    auto pass(const imaging_video_band band) const -> Low_pass {
        return {float4(width(band.luma), width(band.chroma[0]), width(band.chroma[1]), width(band.chroma[0])) / rate, float4(0.0F, float3(band.delay * rate)), metal::max(band.lobes, 1.0F)};
    }

    auto between() const -> Filter<Low_pass>;

    // --- [LINES]

    auto fields() const -> uint { return imaging_raster_fields(signal.standard.raster.active); }

    auto field_start(const uint field) const -> uint { return (field * signal.standard.raster.lines + fields() - 1U) / fields(); }

    auto field(const uint line) const -> uint { return line * fields() / signal.standard.raster.lines; }

    auto field_lines(const uint field) const -> uint { return field_start(field + 1U) - field_start(field); }

    auto parity(const uint field) const -> uint { return (field + signal.standard.raster.active.first) % fields(); }

    auto top(const uint field) const -> uint { return metal::subsat(field_lines(field), (signal.standard.raster.active.count + fields() - 1U - parity(field)) / fields()); }

    auto within(const uint line) const -> uint { return line - field_start(field(line)); }

    auto row(const uint line) const -> int {
        const uint held = field(line);
        return row(held, int(line - field_start(held)));
    }

    auto row(const uint field, const int at) const -> int {
        const int active = at - int(top(field));
        return active >= 0 ? active * int(fields()) + int(parity(field)) : -1;
    }

    auto order(const uint line) const -> ulong { return ulong(signal.frame) * signal.standard.raster.lines + line; }

    auto along(const int column) const -> float { return ((float(column) + 0.5F) / rate - signal.standard.raster.lead) / signal.standard.raster.picture; }

    auto seen(const int column, const uint line) const -> bool {
        const float place = along(column);
        return row(line) >= 0 && place >= 0.0F && place < 1.0F;
    }

    // --- [BLANKING]

    auto burst() const -> float2 {
        switch (signal.standard.carrier.system) {
        case imaging_video_color_system_ntsc:
            return float2(-burst_level, 0.0F);
        case imaging_video_color_system_pal:
            return burst_level * M_SQRT1_2_F * float2(-1.0F, 1.0F);
        case imaging_video_color_system_secam:
            return float2(0.0F);
        }
    }

    auto blank(const int column, const uint line) const -> float4 {
        const imaging_video_raster raster = signal.standard.raster;
        const float time = (float(column) + 0.5F) / rate;
        const bool broad = within(line) < raster.field_sync;
        const bool low = time < (broad ? raster.line - raster.sync : raster.sync);
        const bool bursting = !broad && time >= burst_span.x && time < burst_span.y;
        return float4(low ? sync_level : 0.0F, bursting ? burst() : float2(0.0F), 1.0F);
    }

    // --- [DISTURBANCES]

    auto noise(const Disturbance kind) const -> uint { return pcg(uint3(signal.seed, signal.frame, uint(Disturbance::count) * signal.place + uint(kind))).x; }

    auto grain(const Disturbance kind, const int column, const uint line) const -> float4 { return uniform_width * (unit_draws(int2(column, int(line)), noise(kind)) - 0.5F); }

    auto lasting(const Disturbance kind) const -> uint { return pcg(uint3(signal.seed, signal.place, uint(kind))).x; }

    auto wander(const Disturbance kind, const float amount, const float lines, const uint line) const -> float {
        const ulong tick = order(line) * ticks_per_line;
        const uint interval = uint(metal::max(lines, 1.0F) * float(ticks_per_line));
        const ulong cell = tick / interval;
        const float share = float(tick - cell * interval) / float(interval);
        const uint stream = lasting(kind);
        const auto drawn = [&](const ulong at) { return normal_draws(int4(int(uint(at)), int(uint(at >> 32U)), 0, 0), stream).x; };
        return amount > 0.0F ? amount * metal::mix(drawn(cell), drawn(cell + 1U), smootherstep(share)) : 0.0F;
    }

    // --- [CARRIERS]

    auto sequential() const -> bool { return signal.standard.carrier.system == imaging_video_color_system_secam && signal.wiring != imaging_video_wiring_component; }

    struct Wave {
        float start;
        float step;

        auto operator()(int column) const -> float2;
    };

    auto oscillator(const uint turn, const float hertz, const uint line, const float lead) const -> Wave { return {lead + float(turn * uint(order(line))) * 0x1p-32F, hertz / rate}; }

    auto oscillator(const float hertz, const uint line) const -> Wave { return oscillator(uint(metal::fract(hertz * signal.standard.raster.line) * 0x1p32F), hertz, line, 0.0F); }

    auto axes(const uint line) const {
        const imaging_video_carrier carrier = signal.standard.carrier;
        const ulong count = order(line);
        const uint turn = uint((ulong(carrier.cycles % carrier.run) << 32U) / carrier.run);
        const float hertz = float(carrier.cycles) / (float(carrier.run) * signal.standard.raster.line);
        const float side = carrier.system == imaging_video_color_system_pal && (count & 1U) != 0U ? -1.0F : 1.0F;
        const auto wave = sequential() ? oscillator(0U, secam_rest[uint(count & 1U)], line, count % 3U == 2U ? 0.5F : 0.0F) : oscillator(turn, hertz, line, 0.0F);
        return [side, wave](const int column) { return wave(column).yx * float2(1.0F, side); };
    }

    auto wired(const float3 component, const int column, const uint line) const -> float3 {
        const auto modulated = [&] {
            const float carried = metal::dot(component.yz, axes(line)(column));
            return signal.wiring == imaging_video_wiring_composite ? float3(component.x + carried, 0.0F, 0.0F) : float3(component.x, carried, 0.0F);
        };
        return signal.wiring == imaging_video_wiring_component ? component : modulated();
    }
};

// --- [LINES]

struct Signal_line {
    Raster_clock clock;
    Scanlines signal;
    Scanlines drive;
    threadgroup float4* weights;
    threadgroup float4* samples;
    uint own;
    int column;
    uint line;

    auto read(const int at, const int lines = 0) const -> float4 { return signal(at, int(line) + lines); }

    // --- [DRIVING]

    auto driven(const int at) const -> float4 { return !metal::is_null_texture(drive.signal) && clock.seen(at, line) ? drive(at, int(line)) : float4(0.0F); }

    auto driven() const -> float {
        constexpr uint taps = 8U;
        const imaging_video_raster raster = clock.signal.standard.raster;
        return fold(
            Steps<taps>(), 0.0F, [&](const uint tap, const float held) { return held + driven(int((raster.lead + (float(tap) + 0.5F) / float(taps) * raster.picture) * clock.rate)).x / float(taps); });
    }

    // --- [FILTERING]

    template <typename Weight, typename Load>
    [[gnu::always_inline]] auto operator()(const thread Filter<Weight>& filter, const float shift, const Load load) const -> float4 {
        const uint taps = filter.taps().count;
        const int whole = int(metal::floor(shift + 0.5F));
        const float offset = shift - float(whole);
        const int first = column - int(own) + whole - filter.last;
        const Worker worker{own, imaging_video_lanes};
        each_share<imaging_video_window_limit>(taps, worker, [&](const uint tap) { weights[tap] = filter.weight(float(filter.first + int(tap)) + offset); });
        each_share<imaging_video_window_limit>(imaging_video_lanes + taps - 1U, worker, [&](const uint at) { samples[at] = load(first + int(at)); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const metal::float2x4 sum = fold(filter.taps(), metal::float2x4(0.0F), [&](const uint tap, const metal::float2x4 held) {
            const float4 share = weights[tap];
            return held + metal::float2x4(share * samples[own + taps - 1U - tap], share);
        });
        return sum[0] / sum[1];
    }

    template <typename Weight>
    auto held(const thread Filter<Weight>& filter, const int offset = 0) const -> float4 {
        return samples[int(own) + metal::clamp(filter.last + offset, 0, filter.last - filter.first)];
    }
};

struct Head_pass {
    float share;
    float strength;
    float lines MEANING("Lines since the pass began");
    uint number;

    static auto of(const Raster_clock& clock, const imaging_video_transport transport, const uint line, const float driving) -> Head_pass {
        constexpr float slowest = 0.2F;
        const uint field = clock.field(line);
        const uint count = metal::max(transport.passes, 1U);
        const float lines = float(clock.field_lines(field));
        const float down = float(clock.within(line)) + 0.5F;
        const float swing = 0.5F / (metal::max(transport.switch_rate, slowest) * clock.signal.standard.raster.line);
        const float place = transport.head_lines + clock.wander(Disturbance::head_switch, transport.switch_sway, swing, clock.field_start(field));
        const float passes = (down + place) * float(count) / lines;
        const float ended = metal::floor(passes);
        const uint number = (clock.signal.frame * clock.fields() + field) * count + uint(int(ended));
        const float away = down / lines - transport.tracking_position;
        const float reach = 2.0F * metal::abs(away - metal::rint(away)) / metal::max(transport.tracking_height, FLT_EPSILON);
        const float tracked = (1.0F - transport.tracking * (1.0F - metal::smoothstep(0.0F, 1.0F, reach))) * (1.0F - transport.driven_tracking * metal::saturate(driving));
        return {passes - ended, number % metal::max(transport.heads, 2U) == 1U ? tracked * (1.0F - transport.clog) : tracked, (passes - ended) * lines / float(count), number};
    }

    auto error(const imaging_video_transport transport) const -> float { return (1.0F - share) * (transport.head_step - 4.0F * share * transport.head_bow); }

    auto color(const Raster_clock& clock, const imaging_video_transport transport) const -> metal::float2x2 {
        const float4 draws = unit_draws(hashed(int4(int(number), 0, 1, 0), clock.lasting(Disturbance::hue)));
        const auto left = [&](const float span) { return metal::exp(-lines / metal::max(span, FLT_EPSILON)); };
        const float turned = transport.head_hue * normal_quantile(draws.x) * left(transport.head_hue_lines);
        return rotation(turned) * (1.0F - transport.head_paling * draws.y * left(transport.head_paling_lines));
    }
};

struct Oscillators {
    float phase;
    float down;
    float end;
    uint field;
    float2 levels;
    float2 burst;
    float before MEANING("Mean level of the line before");
    bool heard MEANING("Whether a field pulse has reached the set");

    static auto resting(const Raster_clock& clock, const imaging_video_receiver receiver, const float before) -> Oscillators {
        const uint last = clock.fields() - 1U;
        const float lines = float(clock.field_lines(last));
        const uint turned = 4U * uint(int(receiver.horizontal_slip * 0x1p30F)) * (uint(clock.order(0U)) - clock.signal.standard.raster.lines);
        return {float(int(turned)) * 0x1p-32F, lines - 1.0F, lines, last, float2(sync_level, 0.0F), clock.burst(), before, false};
    }

    auto running(const Raster_clock& clock, const imaging_video_receiver receiver) const -> Oscillators {
        const auto lasting = [&](const float swept) { return float(clock.field_lines(uint(swept))) + receiver.vertical_slip; };
        const float round = float(clock.signal.standard.raster.lines) + float(clock.fields()) * receiver.vertical_slip;
        const ulong ticks = ulong(metal::max(round, 1.0F) * float(ticks_per_line));
        const float passed = float(clock.order(0U) * ticks_per_line % ticks) / float(ticks_per_line);
        const auto over = [&](const uint, const float2 held) { return float2(held.x - lasting(held.y), held.y + 1.0F); };
        const float2 free = fold(Steps<imaging_display_field_limit>(clock.fields() - 1U), float2(passed, 0.0F), over, [&](const float2 held) { return held.x >= lasting(held.y); });
        return heard ? *this : Oscillators{phase, free.x - 1.0F, lasting(free.y), uint(free.y), levels, burst, before, false};
    }

    static auto depth(const float2 levels) -> float { return metal::max(levels.y - levels.x, 0.02F); }

    [[gnu::always_inline]] auto followed(const Raster_clock clock, const imaging_video_receiver receiver, const uint line, const float4 pulse, const float2 seen_burst) const -> Oscillators {
        constexpr float level_lines = 16.0F;
        constexpr float burst_lines = 8.0F;
        const float firmness = metal::saturate((pulse.z - pulse.y) / depth(levels));
        const float2 seen = metal::mix(levels, pulse.yz, firmness / level_lines);
        const float away = pulse.x - phase;
        const float next = phase + receiver.horizontal_slip + firmness * (away - metal::rint(away)) / (1.0F + receiver.flywheel);
        const auto broad = [&](const float mean) { return seen.y - mean > 0.5F * depth(seen); };
        const float lines = float(clock.field_lines(field));
        const float place = down + 1.0F;
        const bool ending = place > 0.5F * lines;
        const bool locks = (receiver.vertical_flywheel > 0.0F || place > imaging_video_pull_in * lines) && broad(pulse.w) && !broad(before);
        const float ends = locks ? lines + (place - (ending ? lines : 0.0F)) / (1.0F + receiver.vertical_flywheel) : end;
        const uint swept = locks ? (clock.field(line) + (ending ? clock.fields() - 1U : 0U)) % clock.fields() : field;
        const uint following = (swept + 1U) % clock.fields();
        const bool turned_over = place >= ends;
        return {
            next - metal::rint(next),
            turned_over ? place - ends : place,
            turned_over ? float(clock.field_lines(following)) + receiver.vertical_slip : ends,
            turned_over ? following : swept,
            seen,
            metal::mix(burst, seen_burst, 1.0F / burst_lines),
            pulse.w,
            heard || locks
        };
    }

    auto row(const Raster_clock clock, const float roll) const -> int {
        const float lines = float(clock.field_lines(field));
        const float place = metal::floor(down + roll * lines + 0.5F);
        return clock.row(field, int(place - lines * metal::floor(place / lines)));
    }

    auto color(const Raster_clock& clock, const imaging_video_receiver receiver) const -> float2 {
        const float2 wanted = clock.burst();
        const float strength = metal::length(burst);
        const float share = strength / burst_level;
        const float gain = receiver.color_gain > 0.0F ? metal::min(1.0F / metal::max(share, FLT_EPSILON), receiver.color_gain) : 1.0F;
        const float2 turn = rotation(float2(burst.x, -burst.y)) * wanted / metal::max(strength * burst_level, FLT_EPSILON);
        const bool carried = clock.signal.wiring != imaging_video_wiring_component && !clock.sequential();
        return carried ? (share < receiver.killer ? float2(0.0F) : gain * (rotation(-receiver.hue) * turn)) : float2(1.0F, 0.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto phasor(const float turns) -> float2 {
    float cosine;
    const float sine = metal::fast::sincos(math_tau * (turns - metal::rint(turns)), cosine);
    return float2(cosine, sine);
}

inline auto Raster_clock::Wave::operator()(const int column) const -> float2 { return phasor(start + step * (float(column) + 0.5F)); }

static inline auto symmetric(const Low_pass pass) -> Filter<Low_pass> { return Filter{-pass.reach(), pass.reach(), pass}; }

inline auto Raster_clock::between() const -> Filter<Low_pass> { return symmetric(pass(0.0F, 2.0F)); }

// --- [ENCODING]

inline auto encoded(const imaging_video_band band, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const float2 heading = bearing(band.axis);
    const metal::float2x2 basis(float2(-heading.y, heading.x), heading);
    const float4 narrow = at(symmetric(clock.pass(band)), 0.0F, [&](const int column) {
        const float4 held = at.read(column);
        return float4(held.x, basis * held.yz, held.y);
    });
    const float2 chroma = clock.sequential() ? secam_level * phasor(narrow.w).yx * float2(-1.0F, 1.0F) : basis * narrow.yz;
    return float4(clock.wired(float3(narrow.x, chroma), at.column, at.line), at.read(at.column).w);
}

// --- [PATCHING]

inline auto patched(const imaging_video_patch patch, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const auto between = clock.between();
    const auto pulled = [&](const int column) {
        return patch.pull != 0.0F ? between(float(column) + 0.5F - patch.pull * at.driven(column).x * clock.rate, [&](const int source) { return at.read(source); }) : at.read(column);
    };
    const float decay = 1.0F / metal::max(patch.smear_time * clock.rate, FLT_EPSILON);
    const int reach = patch.smear != 0.0F ? int(metal::min(imaging_video_settling / decay + 1.0F, float(imaging_video_tap_limit - 1))) : 0;
    const auto tail = [=](const float after) {
        return float4(after < 0.5F ? 1.0F : patch.smear * -expm1(-decay) * metal::exp(-decay * (after - 1.0F)) * metal::fast::cos(math_tau * patch.ringing / clock.rate * after));
    };
    const Filter filter{0, reach, tail};
    const float3 bent = (1.0F + patch.gain) * at(filter, 0.0F, pulled).xyz + float3(patch.bias, 0.0F, 0.0F);
    const auto folded = [&] { return patch.fold * (1.0F - 2.0F * metal::abs(2.0F * metal::fract(bent.x / (4.0F * patch.fold) + 0.25F) - 1.0F)); };
    const float3 heard = float3(patch.fold > 0.0F ? folded() : bent.x, bent.yz) + float3(patch.oscillator * clock.oscillator(patch.frequency, at.line)(at.column).y, 0.0F, 0.0F);
    const float4 other = at.driven(at.column);
    const float3 beside = clock.wired(other.xyz, at.column, at.line);
    const float3 mixed = heard * metal::mix(1.0F, other.x, patch.product) + patch.mix * beside;
    const float taken = patch.key_width > 0.0F ? metal::smoothstep(patch.key - 0.5F * patch.key_width, patch.key + 0.5F * patch.key_width, other.x) : 0.0F;
    const bool kept = patch.kept_sync != 0U && !clock.seen(at.column, at.line);
    return kept ? at.read(at.column) : float4(metal::mix(mixed, beside, taken), metal::mix(metal::saturate(at.held(filter).w), 1.0F, taken));
}

// --- [TRANSMISSION]

inline auto transmitted(const imaging_video_channel channel, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const bool airborne = clock.signal.wiring == imaging_video_wiring_composite && (channel.carrier_noise > 0.0F || channel.echo > 0.0F || channel.beat > 0.0F);
    const float2 echo = channel.echo * bearing(channel.echo_phase);
    const int late = int(metal::rint(channel.echo_delay * clock.rate));
    const float spread = M_SQRT1_2_F * channel.carrier_noise * clock.density(channel.bandwidth);
    const auto beat = clock.oscillator(channel.beat_frequency, at.line);
    const auto amplitude = [](const float level) { return 1.0F - carrier_depth * (level - sync_level); };
    const auto wave = [&](const int column) {
        const float4 sample = at.read(column);
        const float2 heard = float2(amplitude(sample.x), 0.0F) + (channel.echo > 0.0F ? echo * amplitude(at.read(column - late).x) : float2(0.0F)) + channel.beat * beat(column);
        return float4(heard + spread * clock.grain(Disturbance::receiver, column, at.line).xy, 0.0F, sample.w);
    };
    const auto whole = symmetric(clock.pass(channel.bandwidth, 2.0F));
    const Filter<Low_pass> filter = airborne || channel.bandwidth > 0.0F ? whole : Filter<Low_pass>{0, 0, whole.weight};
    const float4 received = at(filter, 0.0F, [&](const int column) { return airborne ? wave(column) : at.read(column); });
    const auto detected = [&] {
        const float peak = channel.carrier_noise * metal::sqrt(metal::log(metal::max(2.0F * clock.width(channel.bandwidth) * clock.signal.standard.raster.sync, 1.0F)));
        return float3((1.0F - metal::length(received.xy) / metal::length(float3(1.0F + echo.x, echo.y, peak))) / carrier_depth + sync_level, 0.0F, 0.0F);
    };
    const float hum = channel.hum * clock.oscillator(channel.mains, at.line)(at.column).y;
    const float3 added = channel.noise * clock.density(channel.bandwidth) * clock.grain(Disturbance::cable, at.column, at.line).xyz;
    return float4(metal::exp2(-channel.loss) * (airborne ? detected() : received.xyz) + float3(hum, 0.0F, 0.0F) + added, at.held(filter).w);
}

// --- [DECODING]

inline auto demodulated(const imaging_video_decoder decoder, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const bool shared = clock.signal.wiring == imaging_video_wiring_composite;
    const auto axes = clock.axes(at.line);
    const auto filter = symmetric(clock.pass(decoder.band.chroma[0], decoder.band.lobes));
    const float4 mixed = at(filter, 0.0F, [&](const int column) {
        const float4 held = at.read(column);
        return float4(held.w, clock.signal.wiring == imaging_video_wiring_component ? held.yz : 2.0F * (shared ? held.x : held.y) * axes(column), held.x);
    });
    const float4 own = at.held(filter);
    const uint comparison = (as_type<uint>(mixed.w) & ~1U) | uint(own.x < 0.5F);
    return float4(own.w - (shared ? metal::dot(mixed.yz, axes(at.column)) : 0.0F), mixed.yz, as_type<float>(comparison));
}

inline auto decoded(const imaging_video_decoder decoder, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const bool sequential = clock.sequential();
    const bool combs = sequential || (clock.signal.wiring != imaging_video_wiring_component && decoder.comb > 0.0F);
    const float shared = clock.signal.wiring == imaging_video_wiring_composite && !sequential ? decoder.comb_luma : 0.0F;
    const int apart = sequential ? 1 : int(metal::max(decoder.comb_lines, 1U));
    const int span = int(metal::max(0.5F * clock.rate / metal::max(clock.width(decoder.band.chroma[0]), secam_swing), 1.0F));
    const auto discriminated = [&](const int column, const int lines) {
        const float2 before = at.read(column - span / 2, lines).yz;
        const float2 after = at.read(column + span - span / 2, lines).yz;
        const uint kind = uint((clock.order(at.line) + ulong(lines)) & 1U);
        const float slip = metal::fast::atan2(wedge(before, after), metal::dot(before, after)) / math_tau;
        const float level = slip * clock.rate / (float(span) * secam_deviation[kind]);
        return kind == 0U ? float2(level, 0.0F) : float2(0.0F, level);
    };
    const auto combed = [&](const int column, const float4 own) {
        const float4 upper = at.read(column, -apart);
        const float4 lower = at.read(column, apart);
        const float2 step = (float2(upper.w, lower.w) - own.w) * decoder.comb_caution;
        const float2 likeness = 1.0F / (1.0F + step * step);
        const float2 share = 0.5F * decoder.comb * metal::max(likeness.x, likeness.y) / (likeness.x + likeness.y) * likeness;
        return own.yz + share.x * (upper.yz - own.yz) + share.y * (lower.yz - own.yz);
    };
    const auto axes = clock.axes(at.line);
    const Low_pass whole = clock.pass(decoder.band);
    const auto filter = symmetric(Low_pass{whole.cutoff * float4(1.0F, 0.5F, 1.0F, 1.0F), whole.delay, whole.lobes});
    const float4 bands = at(filter, 0.0F, [&](const int column) {
        const float4 own = at.read(column);
        const float2 color = sequential ? discriminated(column, 0) + discriminated(column, -1) : combs ? combed(column, own) : own.yz;
        return float4(float2(own.x + (shared > 0.0F ? shared * metal::dot(own.yz - color, axes(column)) : 0.0F)), color);
    });
    return float4(bands.x + decoder.peaking * (bands.x - bands.y), at.held(filter, -int(metal::rint(decoder.band.delay * clock.rate))).zw, float((as_type<uint>(at.read(at.column).w) & 1U) == 0U));
}

// --- [TAPE]

static inline auto dropout(const Raster_clock clock, constant imaging_video_tape& tape, const float rate, const int column, const uint line) -> uint {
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

inline auto recorded(constant imaging_video_tape& tape, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const float driving = at.driven(at.column).x;
    const float decay = metal::exp(-1.0F / metal::max(tape.emphasis_time * clock.rate, FLT_EPSILON));
    const float quick = decay / (1.0F + tape.emphasis * (1.0F - decay));
    const auto lift = [=](const float after) { return float4(after > 0.5F ? (quick - decay) * metal::powr(quick, after - 1.0F) : 1.0F); };
    const Filter filter{0, tape.emphasis > 0.0F ? int(metal::min(-imaging_video_settling / metal::log(quick), float(imaging_video_reach_limit))) : 0, lift};
    const float boosted = at(filter, 0.0F, [&](const int column) { return at.read(column); }).x;
    const float4 own = at.held(filter);
    const float luma = tape.clip > 0.0F ? metal::clamp(boosted, sync_level - dark_clip * metal::max(tape.clip - 1.0F, 0.0F), tape.clip) : boosted;
    const float rate = tape.dropouts + tape.driven_dropouts * metal::saturate(driving);
    const uint state = rate > 0.0F && tape.dropout_length > 0.0F ? dropout(clock, tape, rate, at.column, at.line) : 0U;
    const float strength = (state & 1U) != 0U ? 0.0F : Head_pass::of(clock, tape.transport, at.line, driving).strength;
    const float clarity = strength / metal::max(tape.carrier_noise, FLT_EPSILON);
    const float spread = M_SQRT1_2_F * tape.carrier_noise * metal::sqrt(clock.rate / ((1.0F - sync_level) * tape.deviation + 2.0F * clock.width(tape.band.luma)));
    const float4 grain = clock.grain(Disturbance::carrier, at.column, at.line);
    const auto turns = [&](const float2 drift) { return metal::fast::atan2(spread * drift.y, strength + spread * drift.x) / math_tau; };
    const float slip = spread > 0.0F ? turns(grain.xy) - turns(clock.grain(Disturbance::carrier, at.column - 1, at.line).xy) : 0.0F;
    const float heard = luma * -expm1(-clarity * clarity) + (slip - metal::rint(slip)) * clock.rate / tape.deviation;
    return float4(heard, strength * own.yz + tape.chroma_noise * clock.density(tape.band.chroma[0]) * grain.zw, state == 2U ? -1.0F : strength > 0.0F ? own.w : 0.0F);
}

inline auto played(constant imaging_video_tape& tape, const thread Signal_line& at) -> float4 {
    const Raster_clock clock = at.clock;
    const imaging_video_transport transport = tape.transport;
    const float driving = at.driven();
    const Low_pass pass = clock.pass(tape.band);
    const float lag = metal::max(tape.emphasis_time * clock.rate, FLT_EPSILON);
    const float lifted = tape.emphasis * -expm1(-1.0F / lag);
    const auto response = [=](const float after) {
        const float4 direct = pass(after);
        const float late = lifted * metal::smoothstep(-0.5F, 0.5F, pass.cutoff.x * after) * metal::fast::exp(-metal::max(after, 0.0F) / lag);
        return float4(2.0F * pass.cutoff.x * direct.x + late, direct.yzw);
    };
    const Filter filter{-pass.reach(), metal::max(pass.reach(), tape.emphasis > 0.0F ? int(metal::min(imaging_video_settling * lag, float(2 * imaging_video_reach_limit))) : 0), response};
    const Head_pass head = Head_pass::of(clock, transport, at.line, driving);
    const float envelope = metal::max(head.strength, FLT_EPSILON);
    const float error = head.error(transport) + clock.wander(Disturbance::wow, transport.wow, transport.wow_lines, at.line)
                        + clock.wander(Disturbance::jitter, transport.jitter / (envelope * envelope), 1.0F, at.line) + transport.driven_time * driving;
    const float period = clock.signal.standard.raster.line;
    const float late = metal::clamp((1.0F - transport.correction) * error, -period, period);
    const imaging_video_color_system system = clock.signal.standard.carrier.system;
    const int apart = system == imaging_video_color_system_pal ? 2 : 1;
    const float combed = system == imaging_video_color_system_secam ? 0.0F : tape.comb;
    const auto filled = [&](const int column, const int lines) {
        const float4 own = at.read(column, lines);
        return own.w < 0.0F ? at.read(column, lines - 1) : own;
    };
    const float shift = -late * clock.rate;
    const float4 heard = at(filter, shift, [&](const int column) {
        const float4 own = filled(column, 0);
        return combed > 0.0F ? float4(own.x, metal::mix(own.yz, filled(column, -apart).yz, combed), own.w) : own;
    });
    const float turn = clock.wander(Disturbance::hue, tape.hue_noise, 1.0F, at.line);
    const float level = clock.wander(Disturbance::carrier, tape.level_noise, 1.0F, at.line);
    const float light = heard.x + level * metal::max(heard.x, 0.0F);
    const float2 color = rotation(turn) * heard.yz;
    const bool wrong = transport.head_hue > 0.0F || transport.head_paling > 0.0F;
    const int nearest = int(metal::rint(shift)) - int(metal::floor(shift + 0.5F));
    return float4(tape.clip > 0.0F ? metal::clamp(light, 1.5F * sync_level, tape.clip) : light, wrong ? head.color(clock, transport) * color : color, metal::saturate(at.held(filter, nearest).w));
}

// --- [SYNCHRONIZING]

template <typename Read>
[[gnu::always_inline]] static inline auto swept(const Raster_clock clock, const imaging_video_receiver receiver, const float along, const float4 drawn, const float4 color, const Read signal)
    -> float4 {
    const imaging_video_raster raster = clock.signal.standard.raster;
    const float place = (raster.lead + along * raster.picture + drawn.y * raster.line) * clock.rate;
    const float4 held = clock.between()(place, [&](const int column) { return signal(column, int(drawn.x)); });
    const float contrast = metal::exp2(receiver.contrast);
    const float luma = metal::fma((held.x - drawn.w) * drawn.z, contrast, receiver.brightness);
    const float3 drive = component_code(float3(luma, contrast * metal::exp2(receiver.saturation) * (rotation(color.xy) * held.yz)) / color_scale);
    const float3 light = metal::powr(metal::max(drive, 0.0F), receiver.gamma);
    const float coverage = receiver.open_lines != 0U ? metal::saturate(held.w) : 1.0F;
    return float4(light * coverage, coverage);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [CAMERA]

[[kernel]] void imaging_video_scan(metal::texture2d<float, metal::access::write> signal [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> later [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    constant imaging_video_signal& sent [[buffer(0)]],
    constant imaging_video_camera& camera [[buffer(1)]]) {
    const uint2 at = grid_position();
    const int column = int(at.x);
    const auto clock = Raster_clock::of(sent, signal.get_width());
    const imaging_video_raster raster = clock.signal.standard.raster;
    const float gamma = clock.signal.standard.gamma;
    const auto scene = clock.field(at.y) != 0U && !metal::is_null_texture(later) ? later : picture;
    const float2 texels = float2(texture_extent(scene));
    const float2 step(1.0F / (raster.picture * clock.rate), 1.0F / float(raster.active.count));
    const float2 center(clock.along(column), (float(clock.row(at.y)) + 0.5F) * step.y);
    const auto light = [&](const float2 place) { return metal::max(unpremultiply(area_average(scene, place * texels, step * texels)).rgb, 0.0F); };
    const auto registered = [&](const float2 place) {
        const float2 share(texels.y / texels.x, 1.0F);
        const bool apart = metal::any(float2(camera.red) != 0.0F || float2(camera.blue) != 0.0F);
        const float3 green = light(place);
        return apart ? float3(light(place - share * float2(camera.red)).r, green.g, light(place - share * float2(camera.blue)).b) : green;
    };
    const auto lagging = [&](const float3 seen) {
        const float3 held = metal::powr(metal::max(component_code(prior.read(at).xyz / color_scale), 0.0F), gamma);
        return metal::mix(seen, held, metal::exp(-raster.line * float(raster.lines) / camera.lag));
    };
    const auto taken = [&](const float2 place) {
        const float3 seen = metal::exp2(camera.exposure) * registered(place);
        return metal::powr(camera.lag > 0.0F && !metal::is_null_texture(prior) ? lagging(seen) : seen, 1.0F / gamma);
    };
    const auto outlined = [&](const float3 level) {
        const float2 reach = float2(camera.detail_time / raster.picture, step.y);
        const auto luma = [&](const float2 offset) __attribute__((always_inline)) { return metal::dot(rec601_luma_weights, taken(center + offset)); };
        const float around = 0.25F * (luma(float2(reach.x, 0.0F)) + luma(float2(-reach.x, 0.0F)) + luma(float2(0.0F, reach.y)) + luma(float2(0.0F, -reach.y)));
        return level + camera.detail * (metal::dot(rec601_luma_weights, level) - around);
    };
    const auto encoded = [&] {
        const float3 level = taken(center);
        const float3 drawn = camera.detail > 0.0F ? outlined(level) : level;
        const float3 cut = metal::max(camera.clip > 0.0F ? metal::min(drawn, camera.clip) : drawn, 0.0F);
        return color_scale * component_signal(cut + camera.noise * clock.grain(Disturbance::camera, column, at.y).xyz) * (1.0F - camera.setup) + float3(camera.setup, 0.0F, 0.0F);
    };
    signal.write(clock.seen(column, at.y) ? float4(encoded(), 1.0F) : clock.blank(column, at.y), at);
}

// --- [PHASE]

[[kernel]] void imaging_video_phase(
    metal::texture2d<float, metal::access::write> modulated [[texture(0)]], metal::texture2d<float, metal::access::read> signal [[texture(1)]], constant imaging_video_signal& sent [[buffer(0)]]) {
    const uint line = grid_position().y;
    const auto clock = Raster_clock::of(sent, signal.get_width());
    const uint kind = uint(clock.order(line) & 1U);
    const auto turned = [&](const uint column) { return metal::clamp(signal.read(uint2(column, line)).yz[kind] * secam_deviation[kind], -secam_swing, secam_swing) / clock.rate; };
    simd_scan<imaging_video_sample_limit / least_lanes>(signal.get_width(), turned, [&](const uint column, const float through, const float own) {
        const float4 sample = signal.read(uint2(column, line));
        modulated.write(float4(sample.x, through - own, 0.0F, sample.w), uint2(column, line));
    });
}

// --- [LINES]

template <typename Stage, auto& Passed>
[[kernel, required_threads_per_threadgroup(imaging_video_lanes, 1, 1)]] void line_stage(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> drive [[texture(2)]],
    constant imaging_video_signal& sent [[buffer(0)]],
    constant Stage& stage [[buffer(1)]],
    const uint own [[thread_index_in_threadgroup]]) {
    threadgroup float4 weights[imaging_video_tap_limit];
    threadgroup float4 samples[imaging_video_window_limit];
    const uint2 at = grid_position();
    const Signal_line line{Raster_clock::of(sent, input.get_width()), {input}, {drive}, weights, samples, own, int(at.x), at.y};
    const float4 value = Passed(stage, line);
    metal::all(at < texture_extent(output)) ? output.write(value, at) : void();
}

INSTANTIATE("imaging_video_encode", kernel, line_stage, imaging_video_band, encoded);
INSTANTIATE("imaging_video_patch", kernel, line_stage, imaging_video_patch, patched);
INSTANTIATE("imaging_video_transmit", kernel, line_stage, imaging_video_channel, transmitted);
INSTANTIATE("imaging_video_demodulate", kernel, line_stage, imaging_video_decoder, demodulated);
INSTANTIATE("imaging_video_decode", kernel, line_stage, imaging_video_decoder, decoded);
INSTANTIATE("imaging_tape_record", kernel, line_stage, imaging_video_tape, recorded);
INSTANTIATE("imaging_tape_play", kernel, line_stage, imaging_video_tape, played);

// --- [SYNCHRONIZING]

[[kernel, required_threads_per_threadgroup(imaging_video_lanes, 1, 1)]] void imaging_video_measure(metal::texture2d<float, metal::access::write> pulses [[texture(0)]],
    metal::texture2d<float, metal::access::read> component [[texture(1)]],
    constant imaging_video_signal& sent [[buffer(0)]],
    const uint own [[thread_index_in_threadgroup]],
    const uint wave_index [[simdgroup_index_in_threadgroup]],
    const uint wave_count [[simdgroups_per_threadgroup]]) {
    constexpr uint taps = 16U;
    constexpr uint per_lane = 2U;
    constexpr uint waves = imaging_video_lanes / least_lanes;
    threadgroup float4 sums[waves];
    threadgroup float4 sum;
    threadgroup float lows[waves];
    threadgroup float low;
    const Worker wave{wave_index, wave_count};
    const uint line = grid_position().y;
    const auto clock = Raster_clock::of(sent, component.get_width());
    const Scanlines read{component};
    const float period = clock.signal.standard.raster.line;
    const float sync = clock.signal.standard.raster.sync;
    const auto candidate = [&](const uint index) { return float(index) / float(imaging_video_lanes) * period; };
    const float depth = fold(Steps<taps>(), 0.0F, [&](const uint tap, const float held) {
        return held + read(int(metal::floor((candidate(own) + (float(tap) + 0.5F) / float(taps) * sync) * clock.rate)), int(line)).x / float(taps);
    });
    const auto least = [&](const float value) {
        return group_reduced(value, INFINITY, lows, low, wave, [](const float share) { return metal::simd_min(share); }, [](const float a, const float b) { return metal::min(a, b); });
    };
    const float deepest = least(depth);
    const float chosen = least(depth == deepest ? float(own) : INFINITY);
    const float average = group_sum(depth, lows, low, wave) / float(imaging_video_lanes);
    const float start = candidate(metal::isfinite(chosen) ? uint(chosen) : 0U);
    const int first = int(metal::floor((start - 0.5F * sync) * clock.rate));
    const int stride = int(metal::ceil(2.5F * sync * clock.rate / float(per_lane * imaging_video_lanes)));
    const auto seen = collected<per_lane>([&](const uint tap) {
        const int column = first + stride * int(own + tap * imaging_video_lanes);
        return float4(read(column, int(line)).xyz, (float(column) + 0.5F) / clock.rate - start);
    });
    const auto totaled = [&](const auto part) { return group_sum(part(seen[0]) + part(seen[1]), sums, sum, wave); };
    const auto mean = [&](const float2 span) {
        const float4 held = totaled([&](const float4 value) { return value.w >= span.x && value.w < span.y ? float4(value.xyz, 1.0F) : float4(0.0F); });
        return safe_div(held.xyz, float3(held.w));
    };
    const float porch = mean(float2(1.15F, 1.95F) * sync).x;
    const float lowest = metal::isnan(deepest) ? INFINITY : deepest;
    const float middle = 0.5F * (porch + lowest);
    const float slope = 2.0F / metal::max(porch - lowest, FLT_EPSILON);
    const float2 weighed = totaled([&](const float4 value) {
        const float weight = metal::abs(value.w - 0.5F * sync) < sync ? metal::saturate(0.5F + slope * (middle - value.x)) : 0.0F;
        return float4(weight * float2(value.w, 1.0F), 0.0F, 0.0F);
    }).xy;
    const float edge = safe_div(weighed.x, weighed.y, 0.5F * sync) - 0.5F * sync;
    const float offset = (start + edge) / period;
    const float sync_seen = mean(edge + float2(0.25F, 0.75F) * sync).x;
    const float2 burst_seen = mean(edge + metal::mix(float2(burst_span.x), float2(burst_span.y), float2(0.35F, 0.65F))).yz;
    const auto publish = [&] {
        pulses.write(float4(offset - metal::rint(offset), sync_seen, porch, average), uint2(0U, line));
        pulses.write(float4(burst_seen, 0.0F, 1.0F), uint2(1U, line));
    };
    own == 0U ? publish() : void();
}

[[kernel, required_threads_per_threadgroup(1, 1, 1)]] void imaging_video_lock(metal::texture2d<float, metal::access::write> timing [[texture(0)]],
    metal::texture2d<float, metal::access::read> pulses [[texture(1)]],
    metal::texture2d<float, metal::access::read> prior [[texture(2)]],
    constant imaging_video_signal& sent [[buffer(0)]],
    constant imaging_video_receiver& receiver [[buffer(1)]]) {
    const imaging_video_receiver set = receiver;
    const Raster_clock clock{sent, 1.0F};
    const imaging_video_raster raster = clock.signal.standard.raster;
    const Steps<imaging_video_line_limit> lines(raster.lines);
    const float before = pulses.read(uint2(0U, raster.lines - 1U)).w;
    const auto followed = [&](const uint line, const Oscillators held) { return held.followed(clock, set, line, pulses.read(uint2(0U, line)), pulses.read(uint2(1U, line)).xy); };
    const auto kept = [&] {
        const float4 sweep = prior.read(uint2(0U, 0U));
        const float4 levels = prior.read(uint2(0U, 1U));
        return Oscillators{sweep.x, sweep.y, sweep.w, uint(sweep.z), levels.xy, levels.zw, before, true};
    };
    const auto watched = [&] { return fold(lines, Oscillators::resting(clock, set, before), followed).running(clock, set); };
    each(lines, [&](const uint row) { timing.write(float4(0.0F), uint2(2U, row)); });
    const auto last = fold(lines, metal::is_null_texture(prior) ? watched() : kept(), [&](const uint line, const Oscillators held) {
        const Oscillators next = followed(line, held);
        const int row = next.row(clock, set.vertical_roll);
        const auto draw = [&] {
            const float gain = metal::mix(1.0F, -sync_level / Oscillators::depth(next.levels), set.leveling);
            timing.write(float4(float(line), next.phase, gain, set.leveling * next.levels.y), uint2(1U, uint(row)));
            timing.write(float4(next.color(clock, set), 1.0F, 1.0F), uint2(2U, uint(row)));
        };
        (row >= 0 && row < int(raster.active.count)) ? draw() : void();
        return next;
    });
    timing.write(float4(last.phase, last.down, float(last.field), last.end), uint2(0U, 0U));
    timing.write(float4(last.levels, last.burst), uint2(0U, 1U));
}

[[kernel]] void imaging_video_sweep(metal::texture2d<float, metal::access::write> light [[texture(0)]],
    metal::texture2d<float, metal::access::read> component [[texture(1)]],
    metal::texture2d<float, metal::access::read> timing [[texture(2)]],
    constant imaging_video_signal& sent [[buffer(0)]],
    constant imaging_video_receiver& receiver [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float along = graphics::shading::sample_position(at).x / float(light.get_width());
    const auto clock = Raster_clock::of(sent, component.get_width());
    const float4 color = timing.read(uint2(2U, at.y));
    const float4 blank(0.0F, 0.0F, 0.0F, float(receiver.open_lines == 0U));
    light.write(color.z > 0.0F ? swept(clock, receiver, along, timing.read(uint2(1U, at.y)), color, Scanlines{component}) : blank, at);
}
