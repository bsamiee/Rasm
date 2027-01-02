#include "print.hxx"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <filesystem>
#include <format>
#include <fstream>
#include <functional>
#include <initializer_list>
#include <ios>
#include <iterator>
#include <memory>
#include <random>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <system_error>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/emulation/image.hxx"
#include "graphics/emulation/kernel.hxx"
#include "graphics/emulation/raster.hxx"
#include "graphics/imaging/print/proof.h"
#include "graphics/imaging/warping/strokes.h"
#include "graphics/materials/texel.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/processor/plans.hxx"

#include "surface.h"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::require;
using data::outcomes::traverse;
using graphics::emulation::Bindings;
using graphics::emulation::Image;
using graphics::emulation::Image_scalar;
using graphics::emulation::Raster;
using graphics::emulation::Raster_shape;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::includes;
using graphics::scheduling::role_mask;
using graphics::scheduling::run;
using graphics::scheduling::Supplied;
using graphics::scheduling::with_plan;
using printing::sheets;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Image_set {
    std::deque<Raster> rasters{};
    std::vector<Supplied> supplied{};

    auto allocate(std::uint32_t role, const Raster_shape& shape) -> const Image& {
        const auto& image = rasters.emplace_back(shape).image();
        supplied.push_back({.role = role, .image = &image});
        return image;
    }

    auto operator[](std::uint32_t role) const -> std::expected<Supplied, Failure> {
        const auto found = data::outcomes::find(supplied, role, &Supplied::role);
        return found && found->image != nullptr ? std::expected<Supplied, Failure>{*found} : failure(Cause::missing, std::format("missing print plane {}", role));
    }

    auto execute(const imaging_print_proof& proof, scheduling_request request, auto action) -> std::expected<void, Failure> {
        request.held = role_mask(supplied | std::views::transform(&Supplied::role));
        return with_plan(proof, request, imaging_print_plan, [&](const scheduling_plan& plan) {
            const auto missing = [&](const scheduling_resource& resource) { return resource.source == scheduling_source_caller && !std::ranges::contains(supplied, resource.role, &Supplied::role); };
            std::ranges::for_each(borrowed(plan.resources, plan.resource_count) | std::views::filter(missing),
                [&](const scheduling_resource& resource) { allocate(resource.role, graphics::scheduling::shape_of(resource)); });
            return action(plan, supplied);
        });
    }
};

struct Prepared_sheet {
    imaging_print_proof proof;
    Image_set inputs;
};

}

struct surface {
    std::vector<Prepared_sheet> given;
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHEETS]

auto transfer(std::filebuf& stream, const Image& image, auto operation) -> bool {
    const auto transferred = [&](const auto& level) {
        const auto size = static_cast<std::streamsize>(level.bytes());
        return std::invoke(operation, stream, static_cast<char*>(level.first), size) == size;
    };
    const bool complete = std::ranges::all_of(borrowed(image.level, image.levels), transferred);
    return stream.close() != nullptr && complete;
}

auto load_image(const std::filesystem::path& path, const Image& image) -> bool {
    std::filebuf stream;
    return stream.open(path, std::ios::in | std::ios::binary) != nullptr && transfer(stream, image, &std::filebuf::sgetn);
}

auto load_sheet_tables(std::size_t at, const std::filesystem::path& folder, std::random_device::result_type batch) -> std::expected<Prepared_sheet, Failure> {
    const auto& sheet = sheets[at];
    const auto face = data::outcomes::find(sheets, at + 1U, &printing::Sheet::back);
    auto proof = sheet.proof;
    proof.impression = sheet.impression;
    const imaging_warp_brushing drawing{.work = {.width = 0U, .height = 0U, .count = static_cast<std::uint32_t>(sheet.strokes.size()), .kept = 0.0F}, .strokes = sheet.strokes.begin()};
    const auto stroke_extent = [&] {
        const auto detail = drawing.work.count > 0U ? imaging_warp_strokes_detail(&drawing) : 0.0F;
        const auto extent = [&](float length) { return detail > 0.0F ? static_cast<std::uint32_t>(std::ceil(detail * length / std::min(sheet.size.x, sheet.size.y))) : 1U; };
        return std::pair{extent(sheet.size.x), extent(sheet.size.y)};
    };
    const auto primary = data::outcomes::at(std::span{sheet.pictures}, sheet.primary);
    std::tie(proof.columns, proof.rows) = primary ? std::pair{primary->columns, primary->rows} : stroke_extent();
    proof.process.size = sheet.size;
    proof.process.place = sheet.place;
    std::ranges::for_each(face, [&](const printing::Sheet& base) { proof.process.stock = base.proof.process.stock; });

    constexpr auto wanted = role_mask(imaging_print_role_inks, imaging_print_role_separations, imaging_print_role_thresholds)
                            | role_mask(std::views::iota(std::to_underlying(imaging_print_role_rows), std::to_underlying(imaging_print_role_followed)));
    Image_set pictures{};
    const auto load_input = [&](const printing::Picture& picture) -> std::expected<void, Failure> {
        const auto& image = pictures.allocate(picture.role, {.scalar = Image_scalar::float16, .width = picture.columns, .height = picture.rows});
        return load_image(folder / picture.file, image) ? std::expected<void, Failure>{}
                                                        : failure(Cause::invalid, std::format("could not read {} by {} pixels from {}", picture.columns, picture.rows, picture.file));
    };
    const auto load_or_cache = [&](const scheduling_plan& plan, std::span<const Supplied> images) {
        auto tables = images | std::views::filter([&](const Supplied& table) { return includes(wanted, table.role); });
        const auto file = [&](const Supplied& table) { return folder / std::format("{}-{}.table", at, table.role); };
        const bool cached = std::ranges::all_of(tables, [&](const Supplied& table) { return load_image(file(table), *table.image); });
        const auto save = [&](const Supplied& table) {
            const auto path = file(table);
            const auto staged = std::filesystem::path{path}.replace_extension(std::format("{}.tmp", batch));
            std::filebuf stream;
            return require(stream.open(staged, std::ios::out | std::ios::binary | std::ios::noreplace) != nullptr, [&] {
                return failure(Cause::failed, std::format("could not create print table {}", staged.string()));
            }).and_then([&] {
                std::error_code refused;
                const auto replaced = [&] {
                    std::filesystem::rename(staged, path, refused);
                    return !refused;
                };
                return require(transfer(stream, *table.image, &std::filebuf::sputn) && replaced(), [&] {
                    std::filesystem::remove(staged, refused);
                    return failure(Cause::failed, std::format("could not write print table {}", path.string()));
                });
            });
        };
        return cached ? std::expected<void, Failure>{} : run(plan, images).and_then([&] { return each(tables, save); });
    };
    const auto render_strokes = [&] {
        const scheduling_request request{.width = proof.columns, .height = proof.rows, .kept = 0U, .held = 0U, .wanted = role_mask(imaging_warp_strokes_role_offsets)};
        return with_plan(drawing, request, imaging_warp_strokes_plan, [&](const scheduling_plan& plan) {
            const auto& plane = pictures.allocate(imaging_print_role_strokes, {.lanes = 2U, .width = proof.columns, .height = proof.rows});
            return run(plan, std::array{Supplied{.role = imaging_warp_strokes_role_offsets, .image = &plane}});
        });
    };
    return each(sheet.pictures, load_input)
        .and_then([&] { return drawing.work.count == 0U ? std::expected<void, Failure>{} : render_strokes(); })
        .and_then([&] { return pictures.execute(proof, {.width = 1U, .height = 1U, .kept = 0U, .held = 0U, .wanted = wanted}, load_or_cache); })
        .transform([&] { return Prepared_sheet{.proof = proof, .inputs = std::move(pictures)}; });
}

auto evaluate_sheet(std::span<const Prepared_sheet> given, std::size_t at, const surface_window& window, packed_float2 center, std::uint64_t wanted) -> std::expected<Image_set, Failure> {
    struct Plane_transfer {
        imaging_print_role source_role;
        imaging_print_role target_role;
    };

    const auto& sheet = sheets[at];
    std::deque<Image_set> neighbors{};
    Image_set images{.supplied = given[at].inputs.supplied};
    const auto bind = [&](std::size_t index, packed_float2 origin, std::initializer_list<Plane_transfer> planes) -> std::expected<void, Failure> {
        return index == 0U ? std::expected<void, Failure>{}
                           : evaluate_sheet(given, index - 1U, window, origin, role_mask(planes | std::views::transform(&Plane_transfer::source_role))).and_then([&](Image_set made) {
                                 const auto& held = neighbors.emplace_back(std::move(made));
                                 return each(planes, [&](const Plane_transfer& plane) {
                                     return held[plane.source_role].transform([&](const Supplied& source) { images.supplied.push_back({.role = plane.target_role, .image = source.image}); });
                                 });
                             });
    };
    auto proof = given[at].proof;
    proof.process.texel_size = static_cast<float>(window.texel);
    proof.process.center = center;
    return bind(sheet.beneath,
        center,
        {{.source_role = imaging_print_role_reflectance, .target_role = imaging_print_role_beneath}, {.source_role = imaging_print_role_surface, .target_role = imaging_print_role_beneath_relief}})
        .and_then([&] { return bind(sheet.back, packed_float2{-center.x, center.y}, {{.source_role = imaging_print_role_passed, .target_role = imaging_print_role_back}}); })
        .and_then([&] {
            return images.execute(proof, {.width = window.columns, .height = window.rows, .kept = 0U, .held = 0U, .wanted = wanted}, std::bind_back(run, 0U)).transform([&] {
                std::erase_if(images.supplied, [wanted](const Supplied& image) { return !includes(wanted, image.role); });
                return std::move(images);
            });
        });
}

// --- [INTERFACE]

auto handle_call(std::span<char> reason, auto work) noexcept -> std::uint32_t {
    const auto outcome = graphics::scheduling::contain(std::move(work));
    const auto report = [&](const Failure& error) {
        const std::string_view fallback = error.cause == Cause::out_of_memory ? "out of memory" : "print failed";
        const auto message = error.message.empty() ? fallback : std::string_view{error.message};
        const auto end = std::ranges::copy(message | std::views::take(std::max(0Z, std::ssize(reason) - 1)), reason.begin()).out;
        std::ranges::fill(end, reason.end(), '\0');
        return 1U;
    };
    return outcome ? 0U : report(outcome.error());
}

}

extern "C" auto surface_open(const char* folder, surface** opened, char* reason, std::size_t capacity) noexcept -> std::uint32_t {
    return handle_call(borrowed(reason, capacity), [&] {
        return require(!sheets.empty(), [] static { return failure(Cause::invalid, "the print has no sheets"); })
            .and_then([&] {
                const auto batch = std::random_device{}();
                return traverse(std::views::indices(sheets.size()), [&](std::size_t at) { return load_sheet_tables(at, folder, batch); });
            })
            .transform([&](std::vector<Prepared_sheet> given) { *opened = std::make_unique<surface>(std::move(given)).release(); });
    });
}

extern "C" auto surface_form(const surface* held, const surface_window* window, const std::uint32_t* lanes, std::uint32_t count, float* values, char* reason, std::size_t capacity) noexcept
    -> std::uint32_t {
    constexpr std::array planes{imaging_print_role_reflectance, imaging_print_role_surface, imaging_print_role_specular, imaging_print_role_transmission, imaging_print_role_emission};
    return handle_call(borrowed(reason, capacity), [&] {
        const auto requested = borrowed(lanes, count);
        const bool lit =
            std::ranges::any_of(requested, [](std::uint32_t lane) static { return lane < sizeof(material_texel::surface) / sizeof(float) || lane >= sizeof(material_texel) / sizeof(float); });
        const auto active = std::span{planes}.first(planes.size() - std::size_t{!lit});
        const auto top = held->given.size() - 1U;
        const auto& proof = held->given[top].proof;
        const auto& paper = proof.sheet.paper;
        const auto middle = [window](double first, std::uint32_t texels, float length) { return static_cast<float>(first + (0.5 * ((texels * window->texel) - double{length}))); };
        const packed_float2 center{middle(window->x, window->columns, paper.size.x), middle(window->y, window->rows, paper.size.y)};
        return evaluate_sheet(held->given, top, *window, center, role_mask(active)).and_then([&](const Image_set& images) -> std::expected<void, Failure> {
            float caliper = proof.process.stock.grade.weight / proof.process.stock.grade.density;
            std::vector asked(std::from_range, requested);
            constexpr auto width = material_property_capacity();
            const auto batches = count / width + std::uint32_t{count % width != 0U};
            Bindings bindings{.buffers = {&caliper, &count, asked.data(), values}, .grid = {window->columns, window->rows, batches}};
            const auto bind = [&](std::size_t index) { return images[planes[index]].transform([&](const Supplied& plane) { bindings.textures[index] = plane.image; }); };
            return each(std::views::indices(active.size()), bind).and_then([&] {
                const auto kernel = graphics::emulation::kernel_named("print_texels");
                return kernel
                           ? graphics::emulation::dispatch(*kernel, bindings).transform_error([](std::string message) static { return Failure{.cause = Cause::failed, .message = std::move(message)}; })
                           : failure(Cause::missing, "the print_texels kernel is missing");
            });
        });
    });
}

extern "C" auto surface_close(surface* held) noexcept -> void { std::unique_ptr<surface>{held}.reset(); }
