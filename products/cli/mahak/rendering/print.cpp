#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <exception>
#include <expected>
#include <filesystem>
#include <format>
#include <functional>
#include <initializer_list>
#include <iterator>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/emulation/image.hxx"
#include "graphics/emulation/kernel.hxx"
#include "graphics/emulation/raster.hxx"
#include "graphics/emulation/surface.h"
#include "graphics/imaging/print/proof.h"
#include "graphics/imaging/warping/strokes.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/processor/plans.hxx"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::traverse;
using graphics::emulation::Bindings;
using graphics::emulation::Image;
using graphics::emulation::Image_scalar;
using graphics::emulation::Raster;
using graphics::emulation::Raster_shape;
using graphics::scheduling::role_mask;
using graphics::scheduling::run;
using graphics::scheduling::Supplied;
using graphics::scheduling::with_plan;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DESIGN]

struct Print_image {
    imaging_print_role role;
    const char* file;
    std::uint32_t columns;
    std::uint32_t rows;
};

struct Print_sheet {
    const imaging_print_proof* proof;
    std::vector<Print_image> pictures{};
    std::vector<imaging_warp_stroke> strokes{};
    packed_float2 size{};
    packed_float2 place{};
    std::uint32_t impression{};
    std::size_t beneath{};
    std::size_t back{};
};

#include "job.h"

// --- [PLANES]

struct Image_set {
    std::deque<Raster> rasters{};
    std::vector<Supplied> supplied{};

    auto allocate(std::uint32_t role, const Raster_shape& shape) -> const Image& {
        const auto& image = rasters.emplace_back(shape).image();
        supplied.push_back({.role = role, .image = &image});
        return image;
    }

    auto operator[](std::uint32_t role) const -> const Image& { return *std::ranges::find(supplied, role, &Supplied::role)->image; }
};

struct Plane_transfer {
    imaging_print_role source_role;
    imaging_print_role target_role;
};

struct Prepared_sheet {
    imaging_print_proof proof;
    Image_set inputs;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILES]

auto image_bytes(const Image& image) -> std::span<char> {
    const auto bytes = std::ranges::fold_left(borrowed(image.level, image.levels), 0UZ, [](std::size_t size, const auto& level) static { return size + level.slice * level.depth; });
    return borrowed(static_cast<char*>(image.level->first), bytes);
}

auto read_image(const std::filesystem::path& file, const Image& image) -> bool {
    const auto pixels = image_bytes(image);
    std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>> input{std::fopen(file.c_str(), "rb")};
    return input && std::fread(pixels.data(), 1UZ, pixels.size(), input.get()) == pixels.size() && std::fclose(input.release()) == 0;
}

auto write_image(const std::filesystem::path& file, const Image& image) -> std::expected<void, std::string> {
    const auto pixels = image_bytes(image);
    std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>> output{std::fopen(file.c_str(), "wb")};
    const bool written = output && std::fwrite(pixels.data(), 1UZ, pixels.size(), output.get()) == pixels.size() && std::fclose(output.release()) == 0;
    return written ? std::expected<void, std::string>{} : std::unexpected{std::format("could not write print table {}", file.string())};
}

// --- [PLANS]

auto refusal_message(const scheduling_refusal& refusal) -> std::string {
    const auto place = refusal.row > 0U ? std::format(" of row {}", refusal.row - 1U) : std::string{};
    return refusal.control == nullptr ? std::string{"memory ran out for the plan of the print"}
                                      : std::format("{}{} is {:g}, outside {:g} to {:g}", refusal.control, place, refusal.value, refusal.least, refusal.most);
}

auto execute_print_plan(const imaging_print_proof& proof, scheduling_request request, Image_set& images, auto action) -> std::expected<void, std::string> {
    request.held = role_mask(images.supplied | std::views::transform(&Supplied::role));
    return with_plan(proof, request, imaging_print_plan, refusal_message, [&](const scheduling_plan& plan) {
        const auto missing = [&](const scheduling_resource& resource) {
            return resource.source == scheduling_source_caller && !std::ranges::contains(images.supplied, resource.role, &Supplied::role);
        };
        std::ranges::for_each(borrowed(plan.resources, plan.resource_count) | std::views::filter(missing),
            [&](const scheduling_resource& resource) { images.allocate(resource.role, graphics::scheduling::shape_of(resource)); });
        return action(plan, images.supplied);
    });
}

// --- [SHEETS]

auto load_sheet_tables(std::size_t at, const std::filesystem::path& folder) -> std::expected<Prepared_sheet, std::string> {
    const auto& sheet = sheets[at];
    const auto face = std::ranges::find(sheets, at + 1U, &Print_sheet::back);
    auto proof = *sheet.proof;
    proof.impression = sheet.impression;
    const imaging_warp_brushing drawing{.work = {.count = static_cast<std::uint32_t>(sheet.strokes.size())}, .strokes = sheet.strokes.data()};
    const auto stroke_extent = [&] {
        const auto detail = drawing.work.count > 0U ? imaging_warp_strokes_detail(&drawing) : 0.0F;
        const auto extent = [&](float length) { return detail > 0.0F ? static_cast<std::uint32_t>(std::ceil(detail * length / std::min(sheet.size.x, sheet.size.y))) : 1U; };
        return std::pair{extent(sheet.size.x), extent(sheet.size.y)};
    };
    std::tie(proof.columns, proof.rows) = sheet.pictures.empty() ? stroke_extent() : std::pair{sheet.pictures.front().columns, sheet.pictures.front().rows};
    proof.process.size = sheet.size;
    proof.process.place = sheet.place;
    proof.process.stock = face != std::ranges::end(sheets) ? face->proof->process.stock : proof.process.stock;

    constexpr auto wanted = role_mask(std::array{imaging_print_role_inks, imaging_print_role_separations, imaging_print_role_thresholds})
                            | role_mask(std::views::iota(std::to_underlying(imaging_print_role_rows), std::to_underlying(imaging_print_role_followed)));
    Image_set pictures{};
    const auto load_input = [&](const Print_image& picture) -> std::expected<void, std::string> {
        const auto& image = pictures.allocate(picture.role, {.scalar = Image_scalar::float16, .width = picture.columns, .height = picture.rows});
        return read_image(folder / picture.file, image) ? std::expected<void, std::string>{}
                                                        : std::unexpected{std::format("{} holds less than {} by {} pixels", picture.file, picture.columns, picture.rows)};
    };
    const auto load_or_cache = [&](const scheduling_plan& plan, std::span<const Supplied> images) {
        auto tables = images | std::views::filter([&](const Supplied& table) { return (wanted >> table.role & 1U) != 0U; });
        const auto file = [&](const Supplied& table) { return folder / std::format("{}-{}.table", at, table.role); };
        const bool cached = std::ranges::all_of(tables, [&](const Supplied& table) { return read_image(file(table), *table.image); });
        return cached ? std::expected<void, std::string>{} : run(plan, images).and_then([&] { return each(tables, [&](const Supplied& table) { return write_image(file(table), *table.image); }); });
    };
    const auto render_strokes = [&]() -> std::expected<void, std::string> {
        const scheduling_request request{.width = proof.columns, .height = proof.rows, .wanted = role_mask(std::array{imaging_warp_strokes_role_offsets})};
        return with_plan(drawing, request, imaging_warp_strokes_plan, refusal_message, [&](const scheduling_plan& plan) {
            const auto& plane = pictures.allocate(imaging_print_role_strokes, {.lanes = 2U, .width = proof.columns, .height = proof.rows});
            return run(plan, std::array{Supplied{.role = imaging_warp_strokes_role_offsets, .image = &plane}});
        });
    };
    return each(sheet.pictures, load_input)
        .and_then([&] { return drawing.work.count == 0U ? std::expected<void, std::string>{} : render_strokes(); })
        .and_then([&] { return execute_print_plan(proof, {.width = 1U, .height = 1U, .wanted = wanted}, pictures, load_or_cache); })
        .transform([&] { return Prepared_sheet{proof, std::move(pictures)}; });
}

auto evaluate_sheet(std::span<const Prepared_sheet> given, std::size_t at, const surface_window& window, packed_float2 center, std::uint64_t wanted) -> std::expected<Image_set, std::string> {
    const auto& sheet = sheets[at];
    std::deque<Image_set> neighbors{};
    Image_set images{.supplied = given[at].inputs.supplied};
    const auto bind = [&](std::size_t index, packed_float2 origin, std::initializer_list<Plane_transfer> planes) -> std::expected<void, std::string> {
        return index == 0U ? std::expected<void, std::string>{}
                           : evaluate_sheet(given, index - 1U, window, origin, role_mask(planes | std::views::transform(&Plane_transfer::source_role))).transform([&](Image_set made) {
                                 const auto& held = neighbors.emplace_back(std::move(made));
                                 std::ranges::transform(
                                     planes, std::back_inserter(images.supplied), [&](const Plane_transfer& plane) { return Supplied{.role = plane.target_role, .image = &held[plane.source_role]}; });
                             });
    };
    auto proof = given[at].proof;
    proof.process.texel_size = static_cast<float>(window.texel);
    proof.process.center = center;
    return bind(sheet.beneath, center, {{imaging_print_role_reflectance, imaging_print_role_beneath}, {imaging_print_role_surface, imaging_print_role_beneath_relief}})
        .and_then([&] { return bind(sheet.back, {-center.x, center.y}, {{imaging_print_role_passed, imaging_print_role_back}}); })
        .and_then([&] {
            return execute_print_plan(proof, {.width = window.columns, .height = window.rows, .wanted = wanted}, images, std::bind_back(run, 0U)).transform([&] {
                std::erase_if(images.supplied, [wanted](const Supplied& image) { return (wanted >> image.role & 1U) == 0U; });
                return std::move(images);
            });
        });
}

// --- [ANSWERS]

auto write_error(std::span<char> reason, std::string_view text) -> std::uint32_t {
    std::snprintf(reason.data(), reason.size(), "%.*s", static_cast<int>(text.size()), text.data());
    return 1U;
}

template <typename Work>
auto handle_call(std::span<char> reason, Work work) noexcept -> std::uint32_t try {
    const auto outcome = work();
    return outcome ? 0U : write_error(reason, outcome.error());
} catch (const std::exception& caught) {
    return write_error(reason, caught.what());
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

struct surface {
    std::vector<Prepared_sheet> given;
};

extern "C" auto surface_open(const char* folder, surface** opened, char* reason, std::size_t capacity) noexcept -> std::uint32_t {
    return handle_call(borrowed(reason, capacity), [&] {
        return traverse(std::views::indices(std::size(sheets)), [&](std::size_t at) { return load_sheet_tables(at, folder); }).transform([&](std::vector<Prepared_sheet> given) {
            *opened = std::make_unique<surface>(std::move(given)).release();
        });
    });
}

extern "C" auto surface_form(const surface* held, const surface_window* window, const std::uint32_t* lanes, std::uint32_t count, float* values, char* reason, std::size_t capacity) noexcept
    -> std::uint32_t {
    constexpr std::array planes{imaging_print_role_reflectance, imaging_print_role_surface, imaging_print_role_specular, imaging_print_role_transmission, imaging_print_role_emission};
    return handle_call(borrowed(reason, capacity), [&] {
        const auto top = held->given.size() - 1U;
        const auto& proof = held->given[top].proof;
        const auto& paper = proof.sheet.paper;
        const auto middle = [window](double first, std::uint32_t texels, float length) { return static_cast<float>(first + (0.5 * ((texels * window->texel) - double{length}))); };
        const packed_float2 center{middle(window->x, window->columns, paper.size.x), middle(window->y, window->rows, paper.size.y)};
        return evaluate_sheet(held->given, top, *window, center, role_mask(planes)).and_then([&](const Image_set& images) -> std::expected<void, std::string> {
            float caliper = proof.process.stock.grade.weight / proof.process.stock.grade.density;
            std::vector asked(std::from_range, borrowed(lanes, count));
            Bindings bindings{.buffers = {&caliper, &count, asked.data(), values}, .grid = {window->columns, window->rows, 1U}};
            std::ranges::transform(planes, bindings.textures.begin(), [&](imaging_print_role plane) { return &images[plane]; });
            const auto kernel = graphics::emulation::kernel_named("print_texels");
            return kernel && graphics::emulation::dispatch(*kernel, bindings) ? std::expected<void, std::string>{} : std::unexpected{std::string{"the texels of the print were not read"}};
        });
    });
}

extern "C" auto surface_close(surface* held) noexcept -> void { std::unique_ptr<surface>{held}.reset(); }
