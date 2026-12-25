#include "metal/appearance.hpp"

#include <algorithm>
#include <bit>
#include <cmath>
#include <complex>
#include <functional>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <utility>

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
        return std::isfinite(difference) && std::isfinite(share) ? Weighted{.sum = sum + double(difference) * double(share), .weight = weight + double(share)} : *this;
    }

    auto mean() const -> float { return weight > 0.0 ? static_cast<float>(sum / weight) : unmeasured; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [IMAGES]

auto oklab(const std::array<float, 4>& color) -> std::array<float, 3> {
    const auto [r, g, b, roughness] = color;
    const auto cone = [](float value) static { return std::cbrt(std::max(value, 0.0F)); };
    const float l = cone(0.4122214708F * r + 0.5363325363F * g + 0.0514459929F * b);
    const float m = cone(0.2119034982F * r + 0.6806995451F * g + 0.1073969566F * b);
    const float s = cone(0.0883024619F * r + 0.2817188376F * g + 0.6299787005F * b);
    return {0.2104542553F * l + 0.7936177850F * m - 0.0040720468F * s, 1.9779984951F * l - 2.4285922050F * m + 0.4505937099F * s, 0.0259040371F * l + 0.7827717662F * m - 0.8086757660F * s};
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
    return static_cast<float>(std::ranges::fold_left(image.values, 0.0, [&](double sum, float value) { return sum + double(part(value)); }) / double(image.values.size()));
}

auto shape(const Plane& band) -> Shape {
    const float deviation = std::sqrt(average(band, [](float value) static { return value * value; })) + std::numeric_limits<float>::min();
    return {.deviation = deviation, .sparsity = average(band, [](float value) static { return std::abs(value); }) / deviation, .asymmetry = std::tanh(average(band, [deviation](float value) {
                return std::pow(value / deviation, 3.0F);
            }))};
}

auto correlation(const Plane& first, const Plane& second) -> float {
    const float a = average(first, std::identity{});
    const float b = average(second, std::identity{});
    const auto [joint, one, two] = std::ranges::fold_left(std::views::zip(first.values, second.values), std::array{0.0, 0.0, 0.0}, [=](std::array<double, 3> sums, const auto& pair) {
        const double x = double(std::get<0>(pair) - a);
        const double y = double(std::get<1>(pair) - b);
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
    return std::sqrt(variance) > threshold ? static_cast<float>(between / double(channel.values.size()) / double(variance)) : unmeasured;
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
    using Sums = std::pair<std::array<std::complex<double>, 2>, double>;
    const std::size_t inner = band.side - 1U;
    const auto [moments, energy] = std::ranges::fold_left(std::views::indices(inner * inner), Sums{}, [&](const Sums& held, std::size_t at) {
        const std::size_t x = at % inner;
        const std::size_t y = at / inner;
        const std::complex<double> rate{
            double(band.at(x + 1U, y) - band.at(x, y) + band.at(x + 1U, y + 1U) - band.at(x, y + 1U)), double(band.at(x, y + 1U) - band.at(x, y) + band.at(x + 1U, y + 1U) - band.at(x + 1U, y))
        };
        const auto twice = rate * rate;
        const double power = std::norm(rate);
        return Sums{{held.first[0] + twice, held.first[1] + (power > 0.0 ? twice * twice / power : 0.0)}, held.second + power};
    });
    return {energy > 0.0 ? moments[0] / energy : 0.0, energy > 0.0 ? moments[1] / energy : 0.0};
}

auto transformed(std::vector<std::complex<float>> grid, std::size_t side) -> std::vector<std::complex<float>> {
    const auto turned = [side](const std::vector<std::complex<float>>& source) {
        return std::views::indices(source.size()) | std::views::transform([&](std::size_t at) { return source[at % side * side + at / side]; }) | std::ranges::to<std::vector>();
    };
    const auto rows = [side](std::vector<std::complex<float>> lines) {
        std::vector<std::complex<float>> next(lines.size());
        for (std::size_t span = side / 2U, stride = 1U; span > 0U; span /= 2U, stride *= 2U) {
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
        }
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
    Appearance found{};
    std::ranges::for_each(windows, [&](const Window& window) {
        const auto lab = window.color | std::views::transform(oklab) | std::ranges::to<std::vector>();
        const auto tone = [&](std::size_t lane) { return plane(window.side, [&, lane](std::size_t at) { return lab[at][lane]; }); };
        const Plane roughness = plane(window.side, [&](std::size_t at) { return window.color[at][3]; });
        const auto count = static_cast<std::size_t>(std::bit_width(window.side)) - 4U;
        const auto lightness = bands(tone(0U), count);
        const auto green = bands(tone(1U), count);
        const auto blue = bands(tone(2U), count);
        const auto gloss = bands(roughness, count);
        const auto relief = window.height.empty() ? std::vector<Plane>{} : bands(Plane{.side = window.side, .values = window.height}, count);
        std::ranges::for_each(std::views::indices(count), [&](std::size_t at) {
            const int scale = window.texel + 2 + static_cast<int>(at);
            const auto index = static_cast<std::size_t>(scale - finest);
            const bool wanted = index < octaves && std::isnan(found.octave[index].lightness) && std::exp2(static_cast<float>(scale)) >= 4.0F * window.resolved;
            const auto fill = [&] {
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
            };
            wanted ? fill() : void();
        });
        const float extent = std::exp2(static_cast<float>(window.texel)) * static_cast<float>(window.side);
        const bool widest = &window == &windows.back();
        found.roughness_from_color = widest ? explained(lab, roughness, 0.5F * seen_roughness) : found.roughness_from_color;
        found.height_from_color = widest && !window.height.empty() ? explained(lab, Plane{.side = window.side, .values = window.height}, 1.0e-6F * extent) : found.height_from_color;
        const auto levels_of = [&] { return std::array{quantiles(tone(0U).values), quantiles(tone(1U).values), quantiles(tone(2U).values), quantiles(roughness.values)}; };
        found.levels_of = widest ? levels_of() : found.levels_of;
    });
    return found;
}

auto trusted(const Appearance& look, const Appearance* shine) -> Appearance {
    constexpr float own = 0.5F;
    const bool glossy = shine != nullptr && !(shine->roughness_from_color > own);
    const bool raised = !(look.height_from_color > own);
    Appearance found = look;
    found.levels_of[3] = glossy ? shine->levels_of[3] : std::array<float, levels>{unmeasured, unmeasured, unmeasured, unmeasured, unmeasured, unmeasured, unmeasured, unmeasured, unmeasured};
    found.roughness_from_color = glossy ? shine->roughness_from_color : unmeasured;
    std::ranges::for_each(std::views::indices(octaves), [&](std::size_t at) {
        Octave& octave = found.octave[at];
        octave.roughness = glossy ? shine->octave[at].roughness : unmeasured;
        octave.gloss_agreement = glossy ? shine->octave[at].gloss_agreement : unmeasured;
        octave.slope = raised ? octave.slope : unmeasured;
        octave.relief_sparsity = raised ? octave.relief_sparsity : unmeasured;
        octave.relief_asymmetry = raised ? octave.relief_asymmetry : unmeasured;
        octave.relief_agreement = raised ? octave.relief_agreement : unmeasured;
    });
    return found;
}

auto differences(const Appearance& reference, const Appearance& made) -> Differences {
    const auto both = std::views::zip(reference.octave, made.octave);
    const auto over = [&](std::invocable<const Octave&, const Octave&, Weighted> auto part) {
        return std::ranges::fold_left(both, Weighted{}, [&](Weighted held, const auto& pair) { return part(std::get<0>(pair), std::get<1>(pair), held); }).mean();
    };
    const auto lit = [](const Octave& a, const Octave& b) static { return std::sqrt(visible(a.lightness, seen_contrast) * visible(b.lightness, seen_contrast)); };
    const auto offset = [&] {
        auto ratios = both | std::views::transform([](const auto& pair) static { return std::log2(std::get<0>(pair).slope / std::get<1>(pair).slope); }) | std::views::filter([](float ratio) static {
            return std::isfinite(ratio);
        }) | std::ranges::to<std::vector>();
        std::ranges::sort(ratios);
        return reference.metric * made.metric > 0.0F || ratios.empty() ? 1.0F : std::exp2(ratios[ratios.size() / 2U]);
    }();
    const auto raised = [offset](const Octave& a, const Octave& b) { return std::sqrt(visible(a.slope, seen_slope) * visible(b.slope * offset, seen_slope)); };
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
        over([](const Octave& a, const Octave& b, Weighted held) static {
            return held.with(spread(a.lightness, b.lightness, seen_contrast), 1.0F).with(spread(a.green, b.green, seen_contrast), 1.0F).with(spread(a.blue, b.blue, seen_contrast), 1.0F);
        }),
        over([](const Octave& a, const Octave& b, Weighted held) static { return held.with(spread(a.roughness, b.roughness, seen_roughness), 1.0F); }),
        over([&](const Octave& a, const Octave& b, Weighted held) {
            return held.with(20.0F * std::abs(a.sparsity - b.sparsity), lit(a, b))
                .with(2.0F * std::abs(a.asymmetry - b.asymmetry), lit(a, b))
                .with(10.0F * std::abs(a.persistence - b.persistence), lit(a, b));
        }),
        over([&](const Octave& a, const Octave& b, Weighted held) { return held.with(10.0F * apart(a.axis, b.axis), lit(a, b)).with(10.0F * apart(a.cross, b.cross), lit(a, b)); }),
        over([&](const Octave& a, const Octave& b, Weighted held) { return held.with(spread(a.slope, b.slope * offset, seen_slope), 1.0F); }),
        over([&](const Octave& a, const Octave& b, Weighted held) {
            return held.with(20.0F * std::abs(a.relief_sparsity - b.relief_sparsity), raised(a, b)).with(2.0F * std::abs(a.relief_asymmetry - b.relief_asymmetry), raised(a, b));
        }),
        over([&](const Octave& a, const Octave& b, Weighted held) {
            const float glossy = lit(a, b) * std::sqrt(visible(a.roughness, seen_roughness) * visible(b.roughness, seen_roughness));
            return held.with(5.0F * std::abs(a.gloss_agreement - b.gloss_agreement), glossy).with(5.0F * std::abs(a.relief_agreement - b.relief_agreement), lit(a, b) * raised(a, b));
        }),
        over([&](const Octave& a, const Octave& b, Weighted held) { return held.with(10.0F * std::max(0.0F, b.repetition - a.repetition), lit(a, b)); }),
        borrowed(reference.roughness_from_color, made.roughness_from_color).with(borrowed(reference.height_from_color, made.height_from_color).mean(), 1.0F).mean()
    };
}

auto distance(const Differences& found) -> float {
    return std::sqrt(std::ranges::fold_left(found, Weighted{}, [](Weighted held, float value) static { return held.with(value * value, 1.0F); }).mean());
}

}
