#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/special_functions.h"
#include "optics.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace shading {

constexpr constant float isotropic_phase = 0.25F * M_1_PI_F;
constexpr constant float two_stream_scattering = 0.75F;

}
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [PHASE_PARAMETERS]

typedef struct SUBJECT(light) shading_medium_phase_lobe {
    float asymmetry PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Lean of the lobe. 1 is forward, 0 even, -1 back toward the light") USUAL(-0.5F, 0.98F);
    float alpha PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Weight of the squared cosine. 0 is Henyey-Greenstein, 1 with no asymmetry is Rayleigh") USUAL(0.0F, 50.0F);
#ifdef __METAL_VERSION__
    MEANING("Light sent on per steradian at the cosine of a turn") auto operator()(const float cosine) const -> float;
    MEANING("Cosine of a turn drawn as often as the lobe sends light there") auto cosine(const float draw) const -> float;
#endif
} shading_medium_phase_lobe;

typedef struct SUBJECT(light) shading_medium_phase {
    shading_medium_phase_lobe first;
    shading_medium_phase_lobe second;
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the second lobe scatters");
#ifdef __METAL_VERSION__
    MEANING("Light sent on per steradian at the cosine of a turn") auto operator()(const float cosine) const -> float;
    MEANING("Mean cosine of the turns") auto asymmetry() const -> float;
    MEANING("Cosine of a turn drawn as often as the medium sends light there") auto cosine(const float2 draw) const -> float;
#endif
} shading_medium_phase;

// --- [MEDIUM_PARAMETERS]

typedef enum __attribute__((enum_extensibility(closed))) shading_medium_form : uint32_t {
    shading_medium_form_coefficients,
    shading_medium_form_tint,
    shading_medium_form_free_path,
    shading_medium_form_droplets,
    shading_medium_form_smoke
} shading_medium_form;

typedef struct SUBJECT(light) shading_medium {
    packed_float3 absorption PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Light turned to heat along each meter");
    packed_float3 scattering PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Light sent another way along each meter");
} shading_medium;

typedef struct SUBJECT(light) shading_medium_tint {
    packed_float3 color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of white light left at the depth");
    float depth PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance at which light reaches the color");
    packed_float3 albedo PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of removed light that scatters") USUAL(0.0F, 1.0F);
} shading_medium_tint;

typedef struct SUBJECT(light) shading_medium_free_path {
    packed_float3 length PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Mean distance light travels between two events");
    packed_float3 albedo PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of events that scatter") USUAL(0.9F, 1.0F);
} shading_medium_free_path;

typedef struct SUBJECT(light) shading_medium_droplets {
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 50.0e-6F, "Width of a drop") USUAL(2.0e-6F, 30.0e-6F);
    float content PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, INFINITY, "Liquid held by a cubic meter of air. 0.05e-3 in fog, 0.3e-3 in cumulus") USUAL(0.01e-3F, 3.0e-3F);
    float liquid_density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, INFINITY, "Mass of the liquid. 1000 for water");
    float liquid_ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of the liquid. 1.333 for water");
    packed_float3 liquid_absorption PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Absorption inside the liquid");
} shading_medium_droplets;

typedef struct SUBJECT(light) shading_medium_smoke {
    float extinction PARAMETER(parameter_unit_square_meter_per_kilogram, 0.0F, 50000.0F, "Light at 0.55 um that one kilogram takes away. The density then counts kilograms in a cubic meter")
        USUAL(1000.0F, 10000.0F);
    float exponent PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Power of wavelength by which that falls. 1 for fine soot, which looks brown against the light, 0 for large drops");
    packed_float3 albedo PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it sent on. 0.2 for soot and near 1 for steam and the smoke of oil") USUAL(0.1F, 1.0F);
} shading_medium_smoke;

typedef struct __attribute__((swift_attr("BitwiseCopyable"))) SUBJECT(light) shading_medium_settings {
    shading_medium_form code;
    shading_medium_phase phase MEANING("Directions the medium scatters into. Droplets derive theirs from the diameter");
    packed_float3 emission PARAMETER(parameter_unit_watt_per_cubic_meter_steradian, 0.0F, INFINITY, "Light the medium gives off along each meter");

    union {
        shading_medium coefficients;
        shading_medium_tint tint;
        shading_medium_free_path free_path;
        shading_medium_droplets droplets;
        shading_medium_smoke smoke;
    };
} shading_medium_settings;

static_assert(sizeof(shading_medium_phase) == 20U && alignof(shading_medium_phase) == 4U);
static_assert(
    sizeof(shading_medium) == 24U && sizeof(shading_medium_tint) == 28U && sizeof(shading_medium_free_path) == 24U && sizeof(shading_medium_droplets) == 28U && sizeof(shading_medium_smoke) == 20U);
static_assert(sizeof(shading_medium_settings) == 64U && alignof(shading_medium_settings) == 4U);
static_assert(__builtin_offsetof(shading_medium_settings, emission) == 24U && __builtin_offsetof(shading_medium_settings, coefficients) == 36U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
namespace shading {

// --- [PHASE_FUNCTIONS]

template <typename T>
static inline auto draine(const float cosine, const T asymmetry, const float alpha) -> T {
    const T lean = metal::abs(asymmetry);
    const T squared = asymmetry * asymmetry;
    const T away = metal::max(1.0F - cosine * metal::copysign(T(1.0F), asymmetry), T(0.0F));
    const T axis = metal::max(metal::fma(2.0F * lean, away, (1.0F - lean) * (1.0F - lean)), T(FLT_EPSILON * FLT_EPSILON));
    return isotropic_phase * (1.0F - squared) * metal::fma(alpha, cosine * cosine, 1.0F) / ((1.0F + alpha * (1.0F + 2.0F * squared) / 3.0F) * axis * metal::sqrt(axis));
}

struct Tabulated_phase {
    shading_texture_table table;

    auto operator()(const float cosine) const -> float3 {
        const float at = metal::acos(metal::clamp(cosine, -1.0F, 1.0F)) * M_1_PI_F * float(table.get_width() - 1U);
        const uint first = metal::min(uint(at), table.get_width() - 2U);
        return metal::mix(table.read(uint2(first, 0U)).rgb, table.read(uint2(first + 1U, 0U)).rgb, at - float(first));
    }

    auto asymmetry() const -> float3 { return table.read(uint2(0U, 1U)).rgb; }

    auto cosine(const float draw) const -> float {
        const uint last = table.get_width() - 1U;
        const uint next = metal::clamp(partition_point(0U, last, [&](const uint index) { return table.read(uint2(index, 0U)).a < draw; }), 1U, last);
        const float2 bounds(table.read(uint2(next - 1U, 0U)).a, table.read(uint2(next, 0U)).a);
        return metal::mix(metal::cospi(float(next - 1U) / float(last)), metal::cospi(float(next) / float(last)), metal::saturate(safe_div(draw - bounds.x, bounds.y - bounds.x)));
    }
};

static inline auto droplet_phase(const float diameter) -> shading_medium_phase {
    const float d = diameter * 1e6F;
    const float log_d = metal::log(d);
    const auto molecular = [&] { return float4(13.8F * d * d, 1.1456F * d * metal::sin(9.29044F * d), 250.0F, 0.252977F - 312.983F * metal::powr(d, 4.3F)); };
    const auto aerosol = [&] {
        const float turn = (log_d - 0.238604F) * (log_d + 1.00667F) / (0.507522F - 0.15677F * log_d);
        const float lean = 1.19692F * metal::cos(turn) + 1.37932F * log_d + 0.0625835F;
        return float4(0.862F - 0.143F * log_d * log_d, 0.379685F * metal::cos(lean) + 0.344213F, 250.0F, 0.146209F * metal::cos(3.38707F * log_d + 2.11193F) + 0.316072F + 0.0778917F * log_d);
    };
    const auto mist = [&] {
        const float double_log = metal::log(log_d);
        return float4(0.0604931F * double_log + 0.940256F,
            0.500411F - 0.081287F / (metal::tan(log_d) - 2.0F * log_d + 1.27551F),
            7.30354F * log_d + 6.31675F,
            0.026914F * (log_d - metal::cos(5.68947F * (double_log - 0.0292149F))) + 0.3764F);
    };
    const auto fog = [&] {
        constexpr float4 scale(-0.0990567F, -2.20679F, -8.29288F, -0.599085F);
        constexpr float4 shift(-1.67154F, 3.91029F, 5.52825F, -0.641583F);
        constexpr float4 level(0.0F, -0.428934F, 3.62489F, -0.665888F);
        return metal::exp(scale / (d + shift) + level);
    };
    const float4 fit = d <= 0.1F ? molecular() : d < 1.5F ? aerosol() : d < 5.0F ? mist() : fog();
    return {{fit.x, 0.0F}, {fit.y, fit.z}, fit.w};
}

// --- [OPTICAL_COEFFICIENTS]

template <int N>
static inline auto channel_mean(const metal::vec<float, N> spectrum) -> float {
    return metal::dot(spectrum, metal::vec<float, N>(1.0F / float(N)));
}

struct Sheet {
    float3 reflected;
    float3 transmitted;

    friend auto operator+(const Sheet a, const Sheet b) -> Sheet { return {a.reflected + b.reflected, a.transmitted + b.transmitted}; }

    friend auto operator*(const Sheet a, const float3 share) -> Sheet { return {a.reflected * share, a.transmitted * share}; }

    static auto clear(const float3 face, const float3 passed) -> Sheet {
        const float3 entering = 1.0F - face;
        const float3 returned = face * passed;
        const float3 remaining = entering + face * (1.0F - passed);
        const float3 transmitted = entering * passed * safe_div(entering, remaining) / (1.0F + returned);
        return {metal::fma(transmitted, returned, face), transmitted};
    }

    static auto leaf(const float asymmetry) -> Sheet { return {float3(0.5F * (1.0F - asymmetry)), float3(0.5F * (1.0F + asymmetry))}; }

    MEANING("What matter sends back and lets through once a face on both its sides keeps that share in, by its light alike on both and against each other. A share below 0 takes the faces off") auto
    faced(const float share) const -> Sheet {
        const float farthest = 1.0F / (2.0F * metal::min(share, 0.0F) - 1.0F);
        const auto leaving = [&](const float3 inside) { return (1.0F - share) * inside / (1.0F - share * inside); };
        const float3 alike = leaving(reflected + transmitted);
        const float3 against = leaving(metal::max(reflected - transmitted, farthest));
        return {0.5F * (alike + against), 0.5F * (alike - against)};
    }
};

template <typename T>
struct Two_flux_layer {
    T absorbed MEANING("Loss of the light on one way through the whole layer");
    T turned MEANING("Light it turns back on that way");
};

template <int N>
struct Free_path;

template <int N = 3>
struct Medium {
    metal::vec<float, N> absorption;
    metal::vec<float, N> scattering;
    metal::vec<float, N> emission = metal::vec<float, N>(0.0F);

    static constexpr constant int lanes = N;
    static constexpr constant float2 van_de_hulst = float2(0.139F, 1.17F);

    auto extinction() const -> metal::vec<float, N> { return absorption + scattering; }

    auto transmission(const float distance) const -> metal::vec<float, N> { return metal::exp(-extinction() * metal::min(distance, FLT_MAX)); }

    MEANING("Draws how far light goes before it meets matter, by one band picked for the light it carries") auto free_path(const metal::vec<float, N> carried, const float2 random) const
        -> Free_path<N>;

    auto reduced(const float asymmetry) const -> Medium { return {absorption, (1.0F - asymmetry) * scattering, emission}; }

    auto attenuation() const -> metal::vec<float, N> {
        const metal::vec<float, N> similarity = metal::sqrt(safe_div(absorption, extinction()));
        return extinction() * (1.0F + similarity) * (1.0F + van_de_hulst.y * similarity) / (1.0F - van_de_hulst.x * similarity);
    }

    auto color() const -> metal::vec<float, N> { return safe_div(scattering, attenuation()); }

    auto sheet(const float thickness) const -> Sheet {
        const metal::vec<float, N> deep = color();
        const metal::vec<float, N> gap = (1.0F - deep) * (1.0F + deep);
        const float span = metal::min(thickness, FLT_MAX);
        const metal::vec<float, N> crossed = span * metal::select(2.0F * absorption, two_stream_scattering * gap * attenuation(), scattering > 0.0F);
        const metal::vec<float, N> decay = metal::exp(-0.5F * crossed);
        const metal::vec<float, N> removed = -expm1(-crossed, decay * decay);
        const metal::vec<float, N> loss = gap + deep * deep * removed;
        const metal::vec<float, N> limit = 1.0F / (1.0F + two_stream_scattering * scattering * span);
        const auto conservative = gap <= 0.0F;
        return {metal::select(safe_div(deep * removed, loss), 1.0F - limit, conservative), metal::select(safe_div(gap * decay, loss), limit, conservative)};
    }

    MEANING("Weight a body of it has as a clear one. All of it while light still comes straight through, as its scattering is counted on the way, and less for a dense one, which its flesh lights as "
            "well") auto
    clearness(const float asymmetry, const float thickness) const -> float {
        constexpr float faintest = 0.05F;
        const float turns = (1.0F - asymmetry) * channel_mean(scattering);
        return thickness > 0.0F ? metal::min(metal::exp(-turns * thickness) / faintest, 1.0F) : float(turns <= 0.0F);
    }

    MEANING("Light it turns aside, over what it stops, of which its faces keep that share in. A fit to followed light: turned once it leaves where it lies steep enough and meets no more matter, back "
            "out from one free path deep at most, turned often it goes by the law of two streams") auto
    cloud(const float asymmetry, const float thickness, const float kept = 0.0F) const -> Sheet {
        constexpr float slant = 1.2F;
        constexpr float endless = 0x1p64F;
        const float span = metal::min(thickness, FLT_MAX);
        const float turning = 1.0F - asymmetry;
        const float leaving = 1.0F - kept;
        const metal::vec<float, N> met = metal::min(extinction() * span, endless);
        const auto once = [&] {
            const float back = 0.5F * metal::powr(turning, 0.7F * metal::powr(leaving, 0.6F));
            const float steep = metal::powr(leaving, 1.6F * metal::powr(1.0F - metal::abs(asymmetry), 1.1F));
            const auto sent = [&](const metal::vec<float, N> way) {
                const metal::vec<float, N> gone = scattering * (steep / (1.0F + 1.5F * way));
                return safe_div(gone, absorption + gone);
            };
            return Sheet{back * sent(metal::min(met, 1.0F)), (1.0F - back) * sent(met)};
        };
        const auto often = [&] {
            const Sheet whole = reduced(asymmetry).sheet(thickness);
            const metal::vec<float, N> straight = metal::min(metal::exp(-slant * met), whole.transmitted);
            const metal::vec<float, N> turned = whole.transmitted - straight;
            const auto sent = [&](const metal::vec<float, N> inside, const metal::vec<float, N> layer) { return leaving * safe_div(inside, 1.0F - straight) / (1.0F - kept * layer); };
            const metal::vec<float, N> alike = sent(whole.reflected + turned, whole.reflected + whole.transmitted);
            const metal::vec<float, N> against = sent(whole.reflected - turned, whole.reflected - whole.transmitted);
            return Sheet{0.5F * (alike + against), 0.5F * (alike - against)};
        };
        const metal::vec<float, N> single = metal::exp(-0.9F * metal::powr(turning, 0.65F) * scattering * span);
        return once() * single + often() * (1.0F - single);
    }

    friend auto operator+(const Medium a, const Medium b) -> Medium { return {a.absorption + b.absorption, a.scattering + b.scattering, a.emission + b.emission}; }

    friend auto operator*(const Medium medium, const float density) -> Medium { return {medium.absorption * density, medium.scattering * density, medium.emission * density}; }
};

template <int N, typename... Rest>
Medium(metal::vec<float, N>, Rest...) -> Medium<N>;

template <int N>
struct Free_path {
    Medium<N> medium;
    metal::vec<float, N> share MEANING("Chance of each band to be the one that gave the distance");
    float distance MEANING("Way to the next collision, infinite where nothing scatters");

    MEANING("Weight of light that gets this far without a collision, up to the distance drawn") auto passed(const float reach) const -> metal::vec<float, N> {
        const metal::vec<float, N> kept = medium.transmission(reach);
        return metal::any(medium.scattering > 0.0F) ? safe_div(kept, metal::vec<float, N>(metal::dot(share, kept))) : kept;
    }

    MEANING("Weight of light that collides at the distance drawn and scatters on") auto scattered() const -> metal::vec<float, N> {
        const metal::vec<float, N> kept = medium.transmission(distance);
        return safe_div(medium.scattering * kept, metal::vec<float, N>(metal::dot(share, medium.extinction() * kept)));
    }
};

template <int N>
inline auto Medium<N>::free_path(const metal::vec<float, N> carried, const float2 random) const -> Free_path<N> {
    struct Pick {
        float below;
        int band;
    };

    const metal::vec<float, N> weight = metal::abs(carried);
    const metal::vec<float, N> share = safe_div(weight, metal::vec<float, N>(metal::dot(weight, metal::vec<float, N>(1.0F))), metal::vec<float, N>(1.0F / float(N)));
    const Pick picked = unrolled<0, N - 1>(Pick{0.0F, 0}, [&](const int band, const Pick held) {
        const float below = held.below + share[band];
        return Pick{below, held.band + int(random.x >= below)};
    });
    const float rate = extinction()[picked.band];
    return {*this, share, metal::any(scattering > 0.0F) && rate > 0.0F ? -metal::log(random.y) / rate : INFINITY};
}

static inline auto extinguishing(const float3 extinction, const float3 albedo) -> Medium<> { return {extinction * (1.0F - albedo), extinction * albedo}; }

static inline auto scattering_albedo(const float3 color, const float asymmetry) -> float3 {
    const float3 level = (1.0F + Medium<>::van_de_hulst.y) * color;
    const float3 slope = 1.0F - Medium<>::van_de_hulst.x + Medium<>::van_de_hulst.y * color;
    const float3 rise = 2.0F * level / (slope + metal::sqrt(slope * slope + 4.0F * Medium<>::van_de_hulst.x * level));
    const float3 scattering = rise * (2.0F - rise);
    return metal::saturate(safe_div(scattering, 1.0F - asymmetry + asymmetry * scattering));
}

template <typename T>
static inline auto two_flux_layer(const T reflected, const T transmitted) -> Two_flux_layer<T> {
    constexpr float faintest = 0x1p-60F;
    constexpr float straight = 0x1p-10F;
    const T passed = metal::max(transmitted, faintest);
    const T lost = metal::max(0.5F * (1.0F - reflected - passed) * (1.0F - reflected + passed), 0.0F);
    const T across = metal::max(metal::sqrt(lost * (lost + 2.0F * reflected)) / passed, straight);
    const T rate = metal::asinh(across) / (across * passed);
    return {lost * rate, reflected * rate};
}

static inline auto medium_of(const Sheet light, const float thickness, const float asymmetry) -> Medium<> {
    const auto [absorbed, turned] = two_flux_layer(light.reflected, light.transmitted);
    const float3 deep = safe_div(turned, absorbed + turned + metal::sqrt(absorbed * (absorbed + 2.0F * turned)), float3(1.0F));
    const float3 albedo = scattering_albedo(deep, asymmetry);
    return extinguishing(safe_div(turned, two_stream_scattering * (1.0F - asymmetry) * albedo, absorbed) / thickness, albedo);
}

static inline auto medium_of(const float3 color, const float3 transmitted, const float thickness, const float asymmetry) -> Medium<> {
    const float3 gap = (1.0F - color) * (1.0F + color);
    const float3 decay = metal::min(2.0F * transmitted / (gap + metal::sqrt(gap * gap + 4.0F * color * color * transmitted * transmitted)), 1.0F);
    const float3 returned = color * (1.0F - decay) * (1.0F + decay) / (1.0F - color * color * decay * decay);
    return medium_of(Sheet{returned, transmitted}, thickness, asymmetry);
}

static inline auto extinction_efficiency(const float diameter, const float ior, const float3 wavelengths) -> float3 {
    const float3 shift = (math_tau * diameter * (ior - 1.0F)) / wavelengths;
    const float3 half_sine = metal::sin(0.5F * shift) / shift;
    const float3 shallow = shift * shift * (0.5F - shift * shift / 36.0F);
    return metal::select(2.0F - 4.0F * metal::sin(shift) / shift + 8.0F * half_sine * half_sine, shallow, shift < 0.1F);
}

static inline auto medium_of(const shading_medium_settings medium) -> Medium<> {
    const auto read = [&]() -> Medium<> {
        switch (medium.code) {
        case shading_medium_form_tint: {
            const shading_medium_tint tint = medium.tint;
            return extinguishing(-metal::log(metal::clamp(float3(tint.color), FLT_MIN, 1.0F)) / metal::max(tint.depth, FLT_EPSILON), float3(tint.albedo));
        }
        case shading_medium_form_free_path:
            return extinguishing(1.0F / metal::max(float3(medium.free_path.length), FLT_EPSILON), float3(medium.free_path.albedo));
        case shading_medium_form_droplets: {
            const shading_medium_droplets drops = medium.droplets;
            const float fraction = safe_div(drops.content, drops.liquid_density);
            const float3 scattering = (1.5F * fraction / metal::max(drops.diameter, FLT_MIN)) * extinction_efficiency(drops.diameter, drops.liquid_ior, 1.0e-6F * rgb_wavelengths);
            return {fraction * float3(drops.liquid_absorption), scattering};
        }
        case shading_medium_form_smoke: {
            constexpr float measured = 0.55F;
            const shading_medium_smoke smoke = medium.smoke;
            return extinguishing(smoke.extinction * metal::powr(measured / rgb_wavelengths, float3(smoke.exponent)), float3(smoke.albedo));
        }
        case shading_medium_form_coefficients:
            return {float3(medium.coefficients.absorption), float3(medium.coefficients.scattering)};
        }
    };
    const Medium held = read();
    return {held.absorption, held.scattering, float3(medium.emission)};
}

static inline auto phase_of(const shading_medium_settings parameters) -> shading_medium_phase {
    return parameters.code == shading_medium_form_droplets ? droplet_phase(parameters.droplets.diameter) : parameters.phase;
}

}

inline auto shading_medium_phase_lobe::operator()(const float cosine) const -> float { return shading::draine(cosine, asymmetry, alpha); }

inline auto shading_medium_phase_lobe::cosine(const float draw) const -> float {
    constexpr uint rounds = 8U;
    constexpr float evenest = 1e-3F;
    const float lean = metal::max(metal::abs(asymmetry), evenest);
    const float nearest = 1.0F - lean;
    const float farthest = 1.0F + lean;
    const float whole = metal::fma(lean, lean, 1.0F);
    const float weight = alpha / (4.0F * lean * lean);
    const auto passed = [&](const float reach) { return (1.0F + weight * whole * whole) / reach + weight * reach * (2.0F * whole - reach * reach / 3.0F); };
    const auto turned = [&](const float reach) { return (whole - reach * reach) / (2.0F * lean); };
    const float wanted = metal::mix(passed(farthest), passed(nearest), draw);
    const float reach = fold(Steps<rounds>(alpha > 0.0F ? rounds : 0U), nearest * farthest / metal::fma(2.0F * lean, draw, nearest), [&](const uint, const float held) {
        const float at = turned(held);
        return metal::clamp(held + (passed(held) - wanted) * held * held / metal::fma(alpha, at * at, 1.0F), nearest, farthest);
    });
    return metal::clamp(metal::copysign(1.0F, asymmetry) * turned(reach), -1.0F, 1.0F);
}

inline auto shading_medium_phase::operator()(const float cosine) const -> float { return metal::mix(first(cosine), second(cosine), share); }

inline auto shading_medium_phase::asymmetry() const -> float {
    const float2 lean(first.asymmetry, second.asymmetry);
    const float2 alpha(first.alpha, second.alpha);
    const float2 mean = lean * (1.0F + alpha * (3.0F + 2.0F * lean * lean) / 5.0F) / (1.0F + alpha * (1.0F + 2.0F * lean * lean) / 3.0F);
    return metal::mix(mean.x, mean.y, share);
}

inline auto shading_medium_phase::cosine(const float2 draw) const -> float { return (draw.x < share ? second : first).cosine(draw.y); }
#endif
