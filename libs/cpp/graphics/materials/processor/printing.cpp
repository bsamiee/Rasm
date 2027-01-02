#include "printing.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <format>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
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
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/processor/plans.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/surfaces/folding.h"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using graphics::emulation::Image;
using graphics::emulation::Image_lane;
using graphics::emulation::Image_level;
using graphics::emulation::Raster;
using graphics::emulation::Raster_shape;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::includes;
using graphics::scheduling::role_mask;
using graphics::scheduling::Supplied;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Press {
    std::string_view name;
    std::optional<const imaging_print_proof&> proof;
};

struct Plane {
    imaging_print_role role;
    Image_level level;
    Image image{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto proof_of(const imaging_print_proof& proof [[clang::lifetimebound]]) -> std::optional<const imaging_print_proof&> { return proof; }

constexpr auto proof_of(const auto&) -> std::optional<const imaging_print_proof&> { return std::nullopt; }

#define PRESS(type, called, title, source, value) Press{.name = #called, .proof = proof_of(value)},
constexpr auto presses = [] static {
    constexpr auto all = std::to_array<Press>({GRAPHICS_IMAGING_PRESETS(PRESS)});
    constexpr auto prints = [](const Press& press) static { return press.proof.has_value(); };
    std::array<Press, std::ranges::count_if(all, prints)> named{};
    std::ranges::copy_if(all, named.begin(), prints);
    return named;
}();
#undef PRESS

template <auto... Fields>
auto scaled_rows(const auto& rows, auto scale) {
    return borrowed(rows) | std::views::transform([&](auto row) {
        ((row.*Fields = scale(row.*Fields)), ...);
        return row;
    }) | std::ranges::to<std::vector>();
}

auto formed(imaging_print_proof proof, const material_print_job& job) -> std::expected<void, Failure> {
    auto& sheet = proof.sheet;
    auto& paper = sheet.paper;
    const auto across = double{job.paper.x} / double{paper.size.x};
    const auto down = double{job.paper.y} / double{paper.size.y};
    const auto scaled = [=](packed_float2 point) { return packed_float2{static_cast<float>(double{point.x} * across), static_cast<float>(double{point.y} * down)}; };
    const auto folds = scaled_rows<&shading_sheet_crease::from, &shading_sheet_crease::to>(sheet.folds, scaled);
    const auto curls = scaled_rows<&imaging_paper_curl::from, &imaging_paper_curl::to>(sheet.curls, scaled);
    const auto points = scaled_rows<&imaging_rip_point::place>(sheet.points, scaled);
    const auto fasteners = scaled_rows<&imaging_paper_fastener::center>(sheet.fasteners, scaled);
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
    std::array picture{plane(imaging_print_role_picture, source, job.picture)};
    std::array surface{
        plane(imaging_print_role_reflectance, output, job.reflectance),
        plane(imaging_print_role_surface, output, job.relief),
        plane(imaging_print_role_specular, output, job.specular),
        plane(imaging_print_role_transmission, output, job.transmission),
        plane(imaging_print_role_emission, output, job.emission)
    };
    std::deque<Raster> rasters;
    std::vector<Supplied> supplied;
    const auto print = [&](std::span<Plane> given, std::span<Plane> wanted, std::uint64_t share = 0U) {
        const auto roles = std::views::transform(&Plane::role);
        const scheduling_request request{
            .width = job.width, .height = job.height, .held = role_mask(given | roles) | role_mask(supplied | std::views::transform(&Supplied::role)), .wanted = role_mask(wanted | roles) | share
        };
        return graphics::scheduling::with_plan(proof, request, imaging_print_plan, [&](const scheduling_plan& plan) -> std::expected<void, Failure> {
            const auto keep = [&](const scheduling_resource& resource) { return resource.source == scheduling_source_caller && includes(share, resource.role); };
            supplied.reserve(supplied.size() + given.size() + wanted.size() + static_cast<std::size_t>(std::popcount(share)));
            std::ranges::for_each(borrowed(plan.resources, plan.resource_count) | std::views::filter(keep), [&](const scheduling_resource& resource) {
                const auto& stored = rasters.emplace_back(graphics::scheduling::shape_of(resource));
                supplied.push_back({.role = resource.role, .image = &stored.image()});
            });
            const auto carried = supplied.size();
            std::ranges::for_each(std::views::concat(given, wanted), [&](Plane& entry) {
                entry.image.level = &entry.level;
                supplied.push_back({.role = entry.role, .image = &entry.image});
            });
            auto printed = graphics::scheduling::run(plan, supplied);
            supplied.resize(carried);
            return printed;
        });
    };
    constexpr auto shared = role_mask(imaging_print_role_bare_sheet, imaging_print_role_place, imaging_print_role_stain, imaging_print_role_inks);
    return print(picture, surface, shared).and_then([&] {
        auto white = plane(imaging_print_role_toner, source, job.picture);
        white.image.swizzle.fill(Image_lane::one);
        std::array blank{picture.front(), white};
        std::array stock{plane(imaging_print_role_reflectance, output, job.stock)};
        return print(blank, stock);
    });
}

}

auto material_print_sheet(const material_print_job* _Nullable job, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return graphics::materials::answer(error, [&] -> std::expected<void, Failure> {
        const auto stated = borrowed(job);
        const auto name = data::outcomes::text_of(stated ? stated->press : nullptr);
        const auto press = data::outcomes::find(presses, name, &Press::name).and_then(&Press::proof);
        const auto print = [&](const material_print_job& sheet, const imaging_print_proof& proof) {
            const std::array planes{sheet.picture, sheet.reflectance, sheet.stock, sheet.relief, sheet.specular, sheet.transmission, sheet.emission};
            const auto positive = [](packed_float2 size) static { return size.x > 0.0F && size.y > 0.0F && std::isfinite(size.x) && std::isfinite(size.y); };
            return graphics::scheduling::valid({{.holds = !std::ranges::contains(planes, nullptr), .reason = "a print needs the picture and six output planes"},
                                                   {.holds = std::min({sheet.width, sheet.height, sheet.columns, sheet.rows}) != 0U, .reason = "the picture and output need nonempty rasters"},
                                                   {.holds = positive(sheet.paper) && positive(proof.sheet.paper.size), .reason = "the sheet and press need finite positive sizes"}})
                .and_then([&] { return formed(proof, sheet); });
        };
        return name.empty() ? failure(Cause::invalid, "a print job needs a press") : press ? print(*stated, *press) : failure(Cause::missing, std::format("No press named {}", name));
    });
}

#pragma clang assume_nonnull end
