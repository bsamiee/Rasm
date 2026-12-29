#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <memory>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/imaging/presets.h"
#include "graphics/imaging/print/proof.h"
#include "metal/runner.hxx"
#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array page{Extent{.width = 1920U, .height = 1080U}};
constexpr std::array<std::int64_t, 3> fold_counts{0, 3, 24};
constexpr std::array swatch{Extent{.width = 256U, .height = 256U}};
constexpr std::array<std::int64_t, 3> plate_counts{4, 12, 32};

// --- [FIXTURES] ------------------------------------------------------------------------

auto offset(Extent extent) -> imaging_print_proof {
    auto proof = imaging_print_proof_offset;
    proof.columns = extent.width;
    proof.rows = extent.height;
    return proof;
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto crumpled(const benchmark::State& state) -> Work {
    struct Sheet {
        std::vector<shading_sheet_crease> folds;
        imaging_print_proof proof;
    };

    const auto count = static_cast<std::uint32_t>(state.range(2));
    const shading_sheet_crease crease{.from = {-0.5F, 0.0F}, .to = {0.5F, 0.02F}, .angle = 0.22F, .radius = 1.8e-4F, .wear = 0.55F, .band = 7.0e-4F, .crossing = shading_sheet_crossing_turning};
    const auto sheet = std::make_shared<Sheet>(Sheet{.folds = std::vector(count, crease), .proof = offset(extent_of(state))});
    sheet->proof.sheet.folds = {.first = sheet->folds.data(), .count = count};
    sheet->proof.sheet.paper.crushing = {.size = 0.055F, .ratio = 0.62F, .count = 6U, .slope = 0.085F, .evenness = 0.15F, .patch = 0.1F, .width = 2.0e-4F, .wear = 0.35F, .seed = 5U};
    return {
        .plan = {imaging_print_plan, std::shared_ptr<const imaging_print_proof>{sheet, &sheet->proof}},
        .given = {{.role = imaging_print_role_picture, .content = evenly(Texel::of(0.4F, 0.4F, 0.4F))}},
        .wanted = imaging_print_role_sheet,
        .expected = [](std::span<const Texel> texels) static {
            const auto light = mean_of(texels);
            return light > 0.05 && light < 1.0 && std::ranges::any_of(texels, [first = texels.front().lanes](const Texel& texel) { return texel.lanes != first; });
        }
    };
}

auto separated(const benchmark::State& state) -> Work {
    struct Job {
        std::vector<imaging_print_plate> plates;
        imaging_print_proof proof;
    };

    const auto count = static_cast<std::uint32_t>(state.range(2));
    const auto proof = offset(extent_of(state));
    const auto inks = data::outcomes::borrowed(proof.plates.first, proof.plates.count);
    const auto plate = [inks](std::uint32_t at) { return inks[at % inks.size()]; };
    const auto job = std::make_shared<Job>(Job{.plates = std::views::indices(count) | std::views::transform(plate) | std::ranges::to<std::vector>(), .proof = proof});
    job->proof.plates = {.first = job->plates.data(), .count = count};
    return {
        .plan = {imaging_print_plan, std::shared_ptr<const imaging_print_proof>{job, &job->proof}},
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
    register_plan("imaging/print/crumpled_sheet", crumpled, page, Parameter{.name = "folds", .values = fold_counts});
    register_plan("imaging/print/separation", separated, swatch, Parameter{.name = "plates", .values = plate_counts});
}

}
