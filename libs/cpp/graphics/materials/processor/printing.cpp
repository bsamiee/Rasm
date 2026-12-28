#include "printing.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/emulation/image.hxx"
#include "graphics/emulation/raster.hxx"
#include "graphics/imaging/presets.h"
#include "graphics/imaging/print/proof.h"
#include "graphics/materials/records.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/processor/plans.hxx"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using graphics::emulation::Image;
using graphics::emulation::Image_level;
using graphics::emulation::Raster_shape;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Supplied;

namespace {

// --- [PRESETS]

struct Press {
    std::string_view name;
    const imaging_print_proof* _Nullable proof;
};

constexpr auto proof_of(const imaging_print_proof& proof [[clang::lifetimebound]]) -> const imaging_print_proof* { return &proof; }

constexpr auto proof_of(const auto&) -> const imaging_print_proof* _Nullable { return nullptr; }

auto chosen(std::string_view name) -> std::optional<const imaging_print_proof&> {
#define PRESS(type, called, title, source, value) Press{.name = #called, .proof = proof_of(value)},
    static const std::array presses{GRAPHICS_IMAGING_PRESETS(PRESS)};
#undef PRESS
    const auto found = std::ranges::find_if(presses, [&](const Press& press) { return press.proof != nullptr && press.name == name; });
    return borrowed(found, presses.end()).and_then([](const Press& press) static { return borrowed(press.proof); });
}

// --- [PLANES]

struct Plane {
    imaging_print_role role;
    float* pixels;
};

auto printed(const imaging_print_proof& proof, const material_print_job& job, std::span<const Plane> given, std::span<const Plane> wanted) -> std::expected<void, Failure> {
    const auto mask = [](std::span<const Plane> planes) static {
        return std::ranges::fold_left(planes, std::uint64_t{}, [](std::uint64_t bits, const Plane& plane) static { return bits | (std::uint64_t{1U} << plane.role); });
    };
    const scheduling_request request{.width = job.width, .height = job.height, .held = mask(given), .wanted = mask(wanted)};
    scheduling_refusal refusal{};
    std::vector<std::byte> storage(imaging_print_plan(&proof, &request, nullptr, 0U, &refusal));
    const auto written = storage.empty() ? 0UZ : imaging_print_plan(&proof, &request, storage.data(), storage.size(), &refusal);
    const auto run = [&] {
        const auto& plan = *static_cast<const scheduling_plan*>(static_cast<const void*>(storage.data()));
        const auto planes = std::views::concat(given, wanted);
        const auto levels = planes | std::views::transform([&](const Plane& plane) {
            const bool source = std::ranges::contains(given, plane.role, &Plane::role);
            auto level = Raster_shape{.width = source ? job.columns : job.width, .height = source ? job.rows : job.height}.level(0U);
            level.first = plane.pixels;
            return level;
        }) | std::ranges::to<std::vector>();
        const auto images = levels | std::views::transform([](const Image_level& level) static { return Image{.level = &level}; }) | std::ranges::to<std::vector>();
        const auto supplied =
            std::views::zip_transform([](const Plane& plane, const Image& image) static { return Supplied{.role = plane.role, .image = &image}; }, planes, images) | std::ranges::to<std::vector>();
        return graphics::scheduling::run(plan, supplied).transform_error([](const std::string& reason) static { return Failure{.cause = Cause::failed, .message = reason}; });
    };
    return written != 0U                ? run()
           : refusal.control == nullptr ? failure(Cause::out_of_memory, "The print plan ran out of memory")
                                        : failure(Cause::invalid, std::format("{} is {}, outside {} to {}", refusal.control, refusal.value, refusal.least, refusal.most));
}

// --- [SHEETS]

auto formed(imaging_print_proof proof, const material_print_job& job) -> std::expected<void, Failure> {
    auto& sheet = proof.sheet;
    auto& paper = sheet.paper;
    const auto scaled = [&](packed_float2 point) { return packed_float2{point.x * job.paper.x / paper.size.x, point.y * job.paper.y / paper.size.y}; };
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
    const std::array picture{Plane{.role = imaging_print_role_picture, .pixels = job.picture}};
    const std::array surface{
        Plane{.role = imaging_print_role_reflectance, .pixels = job.reflectance},
        Plane{.role = imaging_print_role_surface, .pixels = job.relief},
        Plane{.role = imaging_print_role_specular, .pixels = job.specular},
        Plane{.role = imaging_print_role_transmission, .pixels = job.transmission},
        Plane{.role = imaging_print_role_emission, .pixels = job.emission}
    };
    return printed(proof, job, picture, surface).and_then([&] {
        std::vector<float> white(std::size_t{job.columns} * job.rows * 4U, 1.0F);
        const std::array blank{picture.front(), Plane{.role = imaging_print_role_toner, .pixels = white.data()}};
        const std::array stock{Plane{.role = imaging_print_role_reflectance, .pixels = job.stock}};
        return printed(proof, job, blank, stock);
    });
}

}

auto material_print_sheet(const material_print_job* job, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return graphics::materials::answered(borrowed(error), graphics::scheduling::contain([&]() -> std::expected<void, Failure> {
        const auto press = chosen(job->press);
        return press ? formed(*press, *job) : failure(Cause::missing, std::format("No press named {}", job->press));
    }));
}

#pragma clang assume_nonnull end
