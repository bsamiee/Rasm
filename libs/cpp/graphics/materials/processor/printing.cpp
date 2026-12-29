#include "printing.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <expected>
#include <format>
#include <optional>
#include <ranges>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/parameters/vectors.h"
#include "graphics/emulation/image.hxx"
#include "graphics/emulation/raster.hxx"
#include "graphics/imaging/presets.h"
#include "graphics/imaging/print/paper.h"
#include "graphics/imaging/print/proof.h"
#include "graphics/materials/records.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/processor/plans.hxx"
#include "graphics/scheduling/queue.h"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using graphics::emulation::Image;
using graphics::emulation::Image_lane;
using graphics::emulation::Image_level;
using graphics::emulation::Raster_shape;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::role_mask;
using graphics::scheduling::Supplied;

namespace {

// --- [PRESETS]

struct Press {
    std::string_view name;
    std::optional<const imaging_print_proof&> proof;
};

constexpr auto proof_of(const imaging_print_proof& proof [[clang::lifetimebound]]) -> std::optional<const imaging_print_proof&> { return proof; }

constexpr auto proof_of(const auto&) -> std::optional<const imaging_print_proof&> { return std::nullopt; }

auto chosen(std::string_view name) -> std::optional<const imaging_print_proof&> {
#define PRESS(type, called, title, source, value) Press{.name = #called, .proof = proof_of(value)},
    static constexpr auto presses = [] static {
        constexpr auto all = std::to_array<Press>({GRAPHICS_IMAGING_PRESETS(PRESS)});
        constexpr auto prints = [](const Press& press) static { return press.proof.has_value(); };
        std::array<Press, std::ranges::count_if(all, prints)> named{};
        std::ranges::copy_if(all, named.begin(), prints);
        return named;
    }();
#undef PRESS
    return data::outcomes::find(presses, name, &Press::name).and_then([](const Press& press) static { return press.proof; });
}

// --- [PLANES]

struct Plane {
    imaging_print_role role;
    Image_level level;
    Image image{};
};

template <std::size_t Inputs, std::size_t Outputs>
auto printed(const imaging_print_proof& proof, const material_print_job& job, std::array<Plane, Inputs> given, std::array<Plane, Outputs> wanted) -> std::expected<void, Failure> {
    const auto roles = std::views::transform(&Plane::role);
    const scheduling_request request{.width = job.width, .height = job.height, .held = role_mask(given | roles), .wanted = role_mask(wanted | roles)};
    const auto refused = [](const scheduling_refusal& reason) static {
        const auto row = reason.row > 0U ? std::format(" of row {}", reason.row - 1U) : std::string{};
        return reason.control == nullptr ? Failure{.cause = Cause::out_of_memory, .message = "The print plan ran out of memory"}
                                         : Failure{.cause = Cause::invalid, .message = std::format("{}{} is {}, outside {} to {}", reason.control, row, reason.value, reason.least, reason.most)};
    };
    return graphics::scheduling::with_plan(proof, request, imaging_print_plan, refused, [&](const scheduling_plan& plan) {
        std::array<Supplied, Inputs + Outputs> supplied{};
        std::ranges::for_each(std::views::zip(std::views::concat(given, wanted), supplied), [](auto row) static {
            auto& [plane, binding] = row;
            plane.image.level = &plane.level;
            binding = {.role = plane.role, .image = &plane.image};
        });
        return graphics::scheduling::run(plan, supplied).transform_error([](std::string reason) static { return Failure{.cause = Cause::failed, .message = std::move(reason)}; });
    });
}

// --- [SHEETS]

auto formed(imaging_print_proof proof, const material_print_job& job) -> std::expected<void, Failure> {
    auto& sheet = proof.sheet;
    auto& paper = sheet.paper;
    const auto across = double{job.paper.x} / double{paper.size.x};
    const auto down = double{job.paper.y} / double{paper.size.y};
    const auto scaled = [=](packed_float2 point) { return packed_float2{static_cast<float>(double{point.x} * across), static_cast<float>(double{point.y} * down)}; };
    const auto line = [&](auto row) {
        row.from = scaled(row.from);
        row.to = scaled(row.to);
        return row;
    };
    const auto placed = [](const auto& rows, auto moved) static { return borrowed(rows.first, rows.count) | std::views::transform(moved) | std::ranges::to<std::vector>(); };
    const auto folds = placed(sheet.folds, line);
    const auto curls = placed(sheet.curls, line);
    const auto points = placed(sheet.points, [&](imaging_rip_point row) {
        row.place = scaled(row.place);
        return row;
    });
    const auto fasteners = placed(sheet.fasteners, [&](imaging_paper_fastener row) {
        row.center = scaled(row.center);
        return row;
    });
    sheet.folds.first = folds.data();
    sheet.curls.first = curls.data();
    sheet.points.first = points.data();
    sheet.fasteners.first = fasteners.data();
    paper.plate_mark.center = scaled(paper.plate_mark.center);
    paper.plate_mark.size = scaled(paper.plate_mark.size);
    paper.burn.center = scaled(paper.burn.center);
    paper.size = job.paper;
    paper.contact = 0.0F;
    proof.columns = job.columns;
    proof.rows = job.rows;
    proof.impression = job.impression;
    proof.process.size = job.size;
    proof.process.place = job.place;
    proof.process.texel_size = job.texel;
    proof.process.center = job.center;
    const auto plane = [](imaging_print_role role, Image_level level, float* pixels) static {
        level.first = pixels;
        return Plane{.role = role, .level = level};
    };
    const auto source = Raster_shape{.width = job.columns, .height = job.rows}.level(0U);
    const auto output = Raster_shape{.width = job.width, .height = job.height}.level(0U);
    const std::array picture{plane(imaging_print_role_picture, source, job.picture)};
    const std::array surface{
        plane(imaging_print_role_reflectance, output, job.reflectance),
        plane(imaging_print_role_surface, output, job.relief),
        plane(imaging_print_role_specular, output, job.specular),
        plane(imaging_print_role_transmission, output, job.transmission),
        plane(imaging_print_role_emission, output, job.emission)
    };
    return printed(proof, job, picture, surface).and_then([&] {
        auto white = plane(imaging_print_role_toner, source, job.picture);
        white.image.swizzle.fill(Image_lane::one);
        const std::array blank{picture.front(), white};
        const std::array stock{plane(imaging_print_role_reflectance, output, job.stock)};
        return printed(proof, job, blank, stock);
    });
}

}

auto material_print_sheet(const material_print_job* job, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return graphics::materials::answered(borrowed(error), graphics::scheduling::contain([&] -> std::expected<void, Failure> {
        const auto press = chosen(job->press);
        return press ? formed(*press, *job) : failure(Cause::missing, std::format("No press named {}", job->press));
    }));
}

#pragma clang assume_nonnull end
