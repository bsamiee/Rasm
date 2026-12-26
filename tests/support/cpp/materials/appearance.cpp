#include "materials/appearance.hpp"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <complex>
#include <concepts>
#include <cstddef>
#include <functional>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

namespace test::appearance {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr float seen_color = 0.02F;
constexpr float seen_contrast = 0.01F;
constexpr float seen_roughness = 0.02F;
constexpr float seen_slope = 0.02F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Plane {
    std::size_t side{};
    std::vector<float> values;

    auto at(std::size_t x, std::size_t y) const -> float { return values[y * side + x]; }
};

struct Shape {
    float deviation;
    float sparsity;
    float asymmetry;
};

struct Weighted {
    double sum{};
    double weight{};

    auto with(float difference, float share) const -> Weighted {
        return std::isfinite(difference) && std::isfinite(share) ? Weighted{.sum = sum + static_cast<double>(difference) * static_cast<double>(share), .weight = weight + static_cast<double>(share)}
                                                                 : *this;
    }

    auto mean() const -> float { return weight > 0.0 ? static_cast<float>(sum / weight) : unmeasured; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [IMAGES]

auto oklab(const std::array<float, 4>& color) -> std::array<float, 3> {
    const auto [red, green, blue, roughness] = color;
    const auto cone = [](float value) static { return std::cbrt(std::max(value, 0.0F)); };
    const float long_cone = cone(0.4122214708F * red + 0.5363325363F * green + 0.0514459929F * blue);
    const float medium_cone = cone(0.2119034982F * red + 0.6806995451F * green + 0.1073969566F * blue);
    const float short_cone = cone(0.0883024619F * red + 0.2817188376F * green + 0.6299787005F * blue);
    return {
        0.2104542553F * long_cone + 0.7936177850F * medium_cone - 0.0040720468F * short_cone,
        1.9779984951F * long_cone - 2.4285922050F * medium_cone + 0.4505937099F * short_cone,
        0.0259040371F * long_cone + 0.7827717662F * medium_cone - 0.8086757660F * short_cone
    };
}

auto plane(std::size_t side, std::regular_invocable<std::size_t> auto sample) -> Plane {
    return {.side = side, .values = std::views::indices(side * side) | std::views::transform(sample) | std::ranges::to<std::vector>()};
}

auto smoothed(const Plane& image) -> Plane {
    constexpr std::array kernel{0.0625F, 0.25F, 0.375F, 0.25F, 0.0625F};
    const auto last = static_cast<std::ptrdiff_t>(image.side) - 1;
    const auto folded = [last](std::size_t at, std::size_t tap) {
        const auto index = static_cast<std::ptrdiff_t>(at + tap) - 2;
        return static_cast<std::size_t>(index < 0 ? -index : index > last ? 2 * last - index : index);
    };
    const auto pass = [&](const Plane& source, auto read) {
        return plane(source.side, [&](std::size_t at) {
            return std::ranges::fold_left(
                std::views::indices(kernel.size()), 0.0F, [&](float sum, std::size_t tap) { return sum + kernel[tap] * read(source, at % source.side, at / source.side, tap); });
        });
    };
    return pass(pass(image, [&](const Plane& source, std::size_t x, std::size_t y, std::size_t tap) { return source.at(folded(x, tap), y); }),
        [&](const Plane& source, std::size_t x, std::size_t y, std::size_t tap) { return source.at(x, folded(y, tap)); });
}

auto bands(Plane image, std::size_t count) -> std::vector<Plane> {
    std::vector<Plane> found;
    found.reserve(count);
    std::ranges::for_each(std::views::indices(count), [&](std::size_t) {
        const Plane low = smoothed(image);
        found.push_back(plane(image.side, [&](std::size_t at) { return image.values[at] - low.values[at]; }));
        image = plane(image.side / 2U, [&](std::size_t at) { return low.at(at % (low.side / 2U) * 2U, at / (low.side / 2U) * 2U); });
    });
    return found;
}

// --- [STATISTICS]

auto average(const Plane& image, std::invocable<float> auto part) -> float {
    return static_cast<float>(std::ranges::fold_left(image.values, 0.0, [&](double sum, float value) { return sum + double(part(value)); }) / static_cast<double>(image.values.size()));
}

auto shape(const Plane& band) -> Shape {
    const float deviation = std::sqrt(average(band, [](float value) static { return value * value; })) + std::numeric_limits<float>::min();
    return {.deviation = deviation, .sparsity = average(band, [](float value) static { return std::abs(value); }) / deviation, .asymmetry = std::tanh(average(band, [deviation](float value) {
                return std::pow(value / deviation, 3.0F);
            }))};
}

auto correlation(const Plane& first, const Plane& second) -> float {
    const float first_mean = average(first, std::identity{});
    const float second_mean = average(second, std::identity{});
    const auto [joint, one, two] = std::ranges::fold_left(std::views::zip(first.values, second.values), std::array{0.0, 0.0, 0.0}, [=](std::array<double, 3> sums, const auto& pair) {
        const auto x = double(std::get<0>(pair) - first_mean);
        const auto y = double(std::get<1>(pair) - second_mean);
        return std::array{sums[0] + x * y, sums[1] + x * x, sums[2] + y * y};
    });
    return one > 0.0 && two > 0.0 ? static_cast<float>(joint / std::sqrt(one * two)) : 0.0F;
}

auto explained(std::span<const std::array<float, 3>> color, const Plane& channel, float threshold) -> float {
    constexpr std::array<std::size_t, 3> steps{16U, 4U, 4U};

    struct Bin {
        double sum{};
        double count{};
    };

    const auto cuts = std::views::indices(steps.size()) | std::views::transform([&](std::size_t lane) {
        auto sorted = color | std::views::transform([lane](const auto& tone) { return tone[lane]; }) | std::ranges::to<std::vector>();
        std::ranges::sort(sorted);
        return std::views::iota(1UZ, steps[lane]) | std::views::transform([&](std::size_t at) { return sorted[at * sorted.size() / steps[lane]]; }) | std::ranges::to<std::vector>();
    }) | std::ranges::to<std::vector>();
    const auto level = [&](const std::array<float, 3>& tone, std::size_t lane) { return static_cast<std::size_t>(std::ranges::upper_bound(cuts[lane], tone[lane]) - cuts[lane].begin()); };
    const float mean = average(channel, std::identity{});
    const float variance = average(channel, [mean](float value) { return (value - mean) * (value - mean); });
    std::vector<Bin> bins(steps[0] * steps[1] * steps[2]);
    std::ranges::for_each(std::views::zip(color, channel.values), [&](const auto& pixel) {
        const auto& [tone, value] = pixel;
        Bin& bin = bins[(level(tone, 0U) * steps[1] + level(tone, 1U)) * steps[2] + level(tone, 2U)];
        bin = {.sum = bin.sum + double(value - mean), .count = bin.count + 1.0};
    });
    const double between = std::ranges::fold_left(bins, 0.0, [](double held, const Bin& bin) static { return bin.count > 0.0 ? held + bin.sum * bin.sum / bin.count : held; });
    return std::sqrt(variance) > threshold ? static_cast<float>(between / static_cast<double>(channel.values.size()) / static_cast<double>(variance)) : unmeasured;
}

auto persistence(const Plane& fine, const Plane& coarse) -> float {
    const Plane reduced = plane(coarse.side, [&](std::size_t at) {
        const std::size_t x = at % coarse.side * 2U;
        const std::size_t y = at / coarse.side * 2U;
        return 0.25F * (std::abs(fine.at(x, y)) + std::abs(fine.at(x + 1U, y)) + std::abs(fine.at(x, y + 1U)) + std::abs(fine.at(x + 1U, y + 1U)));
    });
    return correlation(reduced, plane(coarse.side, [&](std::size_t at) { return std::abs(coarse.values[at]); }));
}

auto axes(const Plane& band) -> std::array<std::complex<double>, 2> {
    struct Sums {
        std::array<std::complex<double>, 2> moments;
        double energy;
    };

    const std::size_t inner = band.side - 1U;
    const auto [moments, energy] = std::ranges::fold_left(std::views::indices(inner * inner), Sums{}, [&](const Sums& held, std::size_t at) {
        const std::size_t x = at % inner;
        const std::size_t y = at / inner;
        const std::complex<double> rate{
            static_cast<double>(band.at(x + 1U, y) - band.at(x, y) + band.at(x + 1U, y + 1U) - band.at(x, y + 1U)),
            static_cast<double>(band.at(x, y + 1U) - band.at(x, y) + band.at(x + 1U, y + 1U) - band.at(x + 1U, y))
        };
        const auto twice = rate * rate;
        const double power = std::norm(rate);
        return Sums{.moments = {held.moments[0] + twice, held.moments[1] + (power > 0.0 ? twice * twice / power : 0.0)}, .energy = held.energy + power};
    });
    return {energy > 0.0 ? moments[0] / energy : 0.0, energy > 0.0 ? moments[1] / energy : 0.0};
}

auto transformed(std::vector<std::complex<float>> grid, std::size_t side) -> std::vector<std::complex<float>> {
    const auto turned = [side](const std::vector<std::complex<float>>& source) {
        return std::views::indices(source.size()) | std::views::transform([&](std::size_t at) { return source[at % side * side + at / side]; }) | std::ranges::to<std::vector>();
    };
    const auto rows = [side](std::vector<std::complex<float>> lines) {
        std::vector<std::complex<float>> next(lines.size());
        std::ranges::for_each(std::views::indices(static_cast<unsigned>(std::bit_width(side)) - 1U), [&](unsigned pass) {
            const std::size_t span = side >> (pass + 1U);
            const std::size_t stride = 1UZ << pass;
            std::ranges::for_each(std::views::indices(span), [&](std::size_t wave) {
                const auto turn = std::polar(1.0F, -std::numbers::pi_v<float> * static_cast<float>(wave) / static_cast<float>(span));
                std::ranges::for_each(std::views::indices(side), [&](std::size_t line) {
                    std::ranges::for_each(std::views::indices(stride), [&](std::size_t at) {
                        const auto even = lines[line * side + at + stride * wave];
                        const auto odd = lines[line * side + at + stride * (wave + span)];
                        next[line * side + at + stride * 2U * wave] = even + odd;
                        next[line * side + at + stride * (2U * wave + 1U)] = (even - odd) * turn;
                    });
                });
            });
            std::swap(lines, next);
        });
        return lines;
    };
    return turned(rows(turned(rows(std::move(grid)))));
}

auto repetition(const Plane& band) -> float {
    constexpr std::size_t near = 16U;
    const auto spectrum = transformed(band.values | std::ranges::to<std::vector<std::complex<float>>>(), band.side);
    const auto echoes = transformed(spectrum | std::views::transform([](std::complex<float> wave) static { return std::complex<float>{std::norm(wave)}; }) | std::ranges::to<std::vector>(), band.side);
    const auto apart = [&](std::size_t at) {
        const auto wrapped = [&](std::size_t lag) { return std::min(lag, band.side - lag); };
        return wrapped(at % band.side) > near || wrapped(at / band.side) > near;
    };
    const float loudest = std::ranges::fold_left(std::views::indices(echoes.size()), 0.0F, [&](float peak, std::size_t at) { return apart(at) ? std::max(peak, echoes[at].real()) : peak; });
    return loudest / std::max(echoes.front().real(), std::numeric_limits<float>::min());
}

auto quantiles(std::vector<float> values) -> std::array<float, levels> {
    std::ranges::sort(values);
    std::array<float, levels> found{};
    std::ranges::transform(std::views::indices(levels), found.begin(), [&](std::size_t at) { return values[(2U * at + 1U) * values.size() / (2U * levels)]; });
    return found;
}

// --- [COMPARISON]

auto visible(float amount, float threshold) -> float { return amount / (amount + threshold); }

auto spread(float reference, float made, float threshold) -> float { return std::abs(std::log2((made + threshold) / (reference + threshold))); }

auto apart(std::array<float, 2> first, std::array<float, 2> second) -> float { return std::hypot(first[0] - second[0], first[1] - second[1]); }

}

// --- [MEASUREMENT]

auto measured(std::span<const Window> windows) -> Appearance {
    const auto colors_of = [](const Window& window) static { return window.color | std::views::transform(oklab) | std::ranges::to<std::vector>(); };
    const auto tone_of = [](const auto& lab, std::size_t side, std::size_t lane) static { return plane(side, [&, lane](std::size_t at) { return lab[at][lane]; }); };
    const auto roughness_of = [](const Window& window) static { return plane(window.side, [&](std::size_t at) { return window.color[at][3]; }); };
    Appearance found{};
    std::ranges::for_each(windows, [&](const Window& window) {
        const auto lab = colors_of(window);
        const auto count = static_cast<std::size_t>(std::bit_width(window.side)) - 4U;
        const auto lightness = bands(tone_of(lab, window.side, 0U), count);
        const auto green = bands(tone_of(lab, window.side, 1U), count);
        const auto blue = bands(tone_of(lab, window.side, 2U), count);
        const auto gloss = bands(roughness_of(window), count);
        const auto relief = window.height.empty() ? std::vector<Plane>{} : bands(Plane{.side = window.side, .values = window.height}, count);
        const auto wanted = [&](std::size_t at) {
            const int scale = window.texel + 2 + static_cast<int>(at);
            const auto index = static_cast<std::size_t>(scale - finest);
            return index < octaves && std::isnan(found.octave[index].lightness) && std::exp2(static_cast<float>(scale)) >= 4.0F * window.resolved;
        };
        std::ranges::for_each(std::views::indices(count) | std::views::filter(wanted), [&](std::size_t at) {
            const int scale = window.texel + 2 + static_cast<int>(at);
            const auto index = static_cast<std::size_t>(scale - finest);
            const auto tones = shape(lightness[at]);
            const auto turned = axes(lightness[at]);
            const auto lanes = [](std::complex<double> moment) static { return std::array{static_cast<float>(moment.real()), static_cast<float>(moment.imag())}; };
            const auto heights = relief.empty() ? std::nullopt : std::optional{shape(relief[at])};
            const float steepness = 2.0F * std::numbers::pi_v<float> * std::numbers::sqrt2_v<float> * std::exp2(-static_cast<float>(scale));
            found.octave[index] = {
                .lightness = tones.deviation,
                .green = shape(green[at]).deviation,
                .blue = shape(blue[at]).deviation,
                .roughness = shape(gloss[at]).deviation,
                .slope = heights ? heights->deviation * steepness : unmeasured,
                .sparsity = tones.sparsity,
                .asymmetry = tones.asymmetry,
                .persistence = at + 1U < count ? persistence(lightness[at], lightness[at + 1U]) : unmeasured,
                .axis = lanes(turned[0]),
                .cross = lanes(turned[1]),
                .relief_sparsity = heights ? heights->sparsity : unmeasured,
                .relief_asymmetry = heights ? heights->asymmetry : unmeasured,
                .gloss_agreement = correlation(lightness[at], gloss[at]),
                .relief_agreement = heights ? correlation(lightness[at], relief[at]) : unmeasured,
                .repetition = lightness[at].side >= 256U ? repetition(lightness[at]) : unmeasured
            };
        });
    });
    const Window& widest = windows.back();
    const auto lab = colors_of(widest);
    const Plane roughness = roughness_of(widest);
    const float extent = std::exp2(static_cast<float>(widest.texel)) * static_cast<float>(widest.side);
    const auto tones = [&](std::size_t lane) { return quantiles(tone_of(lab, widest.side, lane).values); };
    found.roughness_from_color = explained(lab, roughness, 0.5F * seen_roughness);
    found.height_from_color = widest.height.empty() ? unmeasured : explained(lab, Plane{.side = widest.side, .values = widest.height}, 1.0e-6F * extent);
    found.levels_of = std::array{tones(0U), tones(1U), tones(2U), quantiles(roughness.values)};
    return found;
}

auto trusted(const Appearance& look, std::optional<const Appearance&> shine) -> Appearance {
    constexpr float own = 0.5F;
    Appearance unknown{};
    unknown.levels_of[3].fill(unmeasured);
    const Appearance& gloss = shine && !(shine->roughness_from_color > own) ? *shine : unknown;
    const Appearance& relief = look.height_from_color > own ? unknown : look;
    Appearance found = look;
    found.levels_of[3] = gloss.levels_of[3];
    found.roughness_from_color = gloss.roughness_from_color;
    std::ranges::for_each(std::views::indices(octaves), [&](std::size_t at) {
        found.octave[at].roughness = gloss.octave[at].roughness;
        found.octave[at].gloss_agreement = gloss.octave[at].gloss_agreement;
        found.octave[at].slope = relief.octave[at].slope;
        found.octave[at].relief_sparsity = relief.octave[at].relief_sparsity;
        found.octave[at].relief_asymmetry = relief.octave[at].relief_asymmetry;
        found.octave[at].relief_agreement = relief.octave[at].relief_agreement;
    });
    return found;
}

auto differences(const Appearance& reference, const Appearance& made) -> std::array<float, 11> {
    const auto both = std::views::zip(reference.octave, made.octave);
    const auto over = [&](std::invocable<const Octave&, const Octave&, Weighted> auto part) {
        return std::ranges::fold_left(both, Weighted{}, [&](Weighted held, const auto& pair) { return part(std::get<0>(pair), std::get<1>(pair), held); }).mean();
    };
    const auto lit = [](const Octave& one, const Octave& other) static { return std::sqrt(visible(one.lightness, seen_contrast) * visible(other.lightness, seen_contrast)); };
    const auto offset = [&] {
        auto ratios = both | std::views::transform([](const auto& pair) static { return std::log2(std::get<0>(pair).slope / std::get<1>(pair).slope); }) | std::views::filter([](float ratio) static {
            return std::isfinite(ratio);
        }) | std::ranges::to<std::vector>();
        std::ranges::sort(ratios);
        return reference.metric * made.metric > 0.0F || ratios.empty() ? 1.0F : std::exp2(ratios[ratios.size() / 2U]);
    }();
    const auto raised = [offset](const Octave& one, const Octave& other) { return std::sqrt(visible(one.slope, seen_slope) * visible(other.slope * offset, seen_slope)); };
    const auto levelled = [&](std::size_t from, std::size_t to, float threshold) {
        const auto squares = std::views::iota(from * levels, to * levels) | std::views::transform([&](std::size_t index) {
            const float gap = made.levels_of[index / levels][index % levels] - reference.levels_of[index / levels][index % levels];
            return gap * gap;
        });
        return std::sqrt(std::ranges::fold_left(squares, 0.0F, std::plus{}) / static_cast<float>(levels)) / threshold;
    };
    const auto borrowed = [](float known, float share) static { return Weighted{}.with(5.0F * std::max(0.0F, share - (std::isfinite(known) ? known : 0.5F)), 1.0F); };
    return {
        levelled(0U, 3U, seen_color),
        levelled(3U, 4U, 2.0F * seen_roughness),
        over([](const Octave& one, const Octave& other, Weighted held) static {
            return held.with(spread(one.lightness, other.lightness, seen_contrast), 1.0F)
                .with(spread(one.green, other.green, seen_contrast), 1.0F)
                .with(spread(one.blue, other.blue, seen_contrast), 1.0F);
        }),
        over([](const Octave& one, const Octave& other, Weighted held) static { return held.with(spread(one.roughness, other.roughness, seen_roughness), 1.0F); }),
        over([&](const Octave& one, const Octave& other, Weighted held) {
            return held.with(20.0F * std::abs(one.sparsity - other.sparsity), lit(one, other))
                .with(2.0F * std::abs(one.asymmetry - other.asymmetry), lit(one, other))
                .with(10.0F * std::abs(one.persistence - other.persistence), lit(one, other));
        }),
        over([&](const Octave& one, const Octave& other, Weighted held) {
            return held.with(10.0F * apart(one.axis, other.axis), lit(one, other)).with(10.0F * apart(one.cross, other.cross), lit(one, other));
        }),
        over([&](const Octave& one, const Octave& other, Weighted held) { return held.with(spread(one.slope, other.slope * offset, seen_slope), 1.0F); }),
        over([&](const Octave& one, const Octave& other, Weighted held) {
            return held.with(20.0F * std::abs(one.relief_sparsity - other.relief_sparsity), raised(one, other))
                .with(2.0F * std::abs(one.relief_asymmetry - other.relief_asymmetry), raised(one, other));
        }),
        over([&](const Octave& one, const Octave& other, Weighted held) {
            const float glossy = lit(one, other) * std::sqrt(visible(one.roughness, seen_roughness) * visible(other.roughness, seen_roughness));
            return held.with(5.0F * std::abs(one.gloss_agreement - other.gloss_agreement), glossy)
                .with(5.0F * std::abs(one.relief_agreement - other.relief_agreement), lit(one, other) * raised(one, other));
        }),
        over([&](const Octave& one, const Octave& other, Weighted held) { return held.with(10.0F * std::max(0.0F, other.repetition - one.repetition), lit(one, other)); }),
        borrowed(reference.roughness_from_color, made.roughness_from_color).with(borrowed(reference.height_from_color, made.height_from_color).mean(), 1.0F).mean()
    };
}

auto distance(const std::array<float, 11>& found) -> float {
    return std::ranges::fold_left(found, Weighted{}, [](Weighted held, float value) static { return held.with(value, 1.0F); }).mean();
}

}
