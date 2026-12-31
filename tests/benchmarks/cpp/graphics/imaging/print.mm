#include <algorithm>
#include <array>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/imaging/presets.h"
#include "graphics/imaging/print/proof.h"
#include "graphics/shading/surfaces/folding.h"
#include "metal/runner.hxx"

#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array page{Extent{.width = 1920U, .height = 1080U}};
constexpr std::array swatch{Extent{.width = 256U, .height = 256U}};

// --- [FIXTURES] ------------------------------------------------------------------------

auto offset(Extent extent) -> imaging_print_proof {
    auto proof = imaging_print_proof_offset;
    proof.columns = extent.width;
    proof.rows = extent.height;
    return proof;
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto crumpled(Extent extent, std::int64_t count) -> Work {
    constexpr shading_sheet_crease crease{.from = {-0.5F, 0.0F}, .to = {0.5F, 0.02F}, .angle = 0.22F, .radius = 1.8e-4F, .wear = 0.55F, .band = 7.0e-4F, .crossing = shading_sheet_crossing_turning};
    return {
        .plan =
            {imaging_print_plan,
                std::vector(static_cast<std::uint32_t>(count), crease),
                [extent](const std::vector<shading_sheet_crease>& folds) {
                    auto proof = offset(extent);
                    proof.sheet.folds = {.first = folds.data(), .count = static_cast<std::uint32_t>(folds.size())};
                    proof.sheet.paper.crushing = {.size = 0.055F, .ratio = 0.62F, .count = 6U, .slope = 0.085F, .evenness = 0.15F, .patch = 0.1F, .width = 2.0e-4F, .wear = 0.35F, .seed = 5U};
                    return proof;
                }},
        .given = {{.role = imaging_print_role_picture, .content = evenly(0.4F)}},
        .wanted = imaging_print_role_sheet,
        .expected = [](std::span<const Texel> texels) static {
            const auto light = mean_of(texels);
            return light > 0.05 && light < 1.0 && std::ranges::adjacent_find(texels, std::ranges::not_equal_to{}, &Texel::lanes) != texels.end();
        }
    };
}

auto separated(Extent extent, std::int64_t count) -> Work {
    const auto proof = offset(extent);
    const auto inks = data::outcomes::borrowed(proof.plates.first, proof.plates.count);
    return {
        .plan =
            {imaging_print_plan,
                std::views::indices(static_cast<std::uint32_t>(count)) | std::views::transform([inks](std::uint32_t at) { return inks[at % inks.size()]; }) | std::ranges::to<std::vector>(),
                [proof](const std::vector<imaging_print_plate>& plates) {
                    auto held = proof;
                    held.plates = {.first = plates.data(), .count = static_cast<std::uint32_t>(plates.size())};
                    return held;
                }},
        .given = {{.role = imaging_print_role_picture, .content = shaded}},
        .wanted = imaging_print_role_sheet,
        .expected =
            [](std::span<const Texel> texels) static {
                const auto light = mean_of(texels);
                return varied(texels) && light > 0.02 && light < 1.0;
            },
        .renewed = true
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_print() -> void {
    register_plan("imaging/print/crumpled_sheet", crumpled, page, Parameter{.name = "folds", .values = {0, 3, 24}});
    register_plan("imaging/print/separation", separated, swatch, Parameter{.name = "plates", .values = {4, 12, 32}});
}

}
