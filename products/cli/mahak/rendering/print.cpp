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
#include <fstream>
#include <functional>
#include <ios>
#include <iterator>
#include <memory>
#include <ranges>
#include <span>
#include <string>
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
#include "graphics/scheduling/plan.hxx"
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

struct Sample_window {
    packed_float2 center;
    float texel;
    std::uint32_t columns;
    std::uint32_t rows;
};

struct Plane_transfer {
    imaging_print_role source_role;
    imaging_print_role target_role;
};

struct Adjacent_sheet {
    std::size_t sheet;
    Sample_window window;
    std::vector<Plane_transfer> planes;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILES]

auto image_bytes(const Image& image) -> std::span<char> {
    const auto& level = *image.level;
    return {static_cast<char*>(level.first), level.slice * level.depth};
}

auto read_image(const std::filesystem::path& file, const Image& image) -> bool {
    const auto pixels = image_bytes(image);
    return std::ifstream{file, std::ios::binary}.read(pixels.data(), std::ssize(pixels)).good();
}

auto write_image(const std::filesystem::path& file, const Image& image) -> void {
    const auto pixels = image_bytes(image);
    std::ofstream{file, std::ios::binary}.write(pixels.data(), std::ssize(pixels));
}

// --- [PLANS]

auto refusal_message(const scheduling_refusal& refusal) -> std::string {
    const auto place = refusal.row > 0U ? std::format(" of row {}", refusal.row - 1U) : std::string{};
    return refusal.control == nullptr ? std::string{"memory ran out for the plan of the print"}
                                      : std::format("{}{} is {:g}, outside {:g} to {:g}", refusal.control, place, refusal.value, refusal.least, refusal.most);
}

template <typename Action>
auto execute_print_plan(const imaging_print_proof& proof, scheduling_request request, Image_set images, Action action) -> std::expected<Image_set, std::string> {
    request.held = role_mask(images.supplied | std::views::transform(&Supplied::role));
    return with_plan(proof, request, imaging_print_plan, refusal_message, [&](const scheduling_plan& plan) {
        const auto missing = [&](const scheduling_resource& resource) {
            return resource.source == scheduling_source_caller && !std::ranges::contains(images.supplied, resource.role, &Supplied::role);
        };
        std::ranges::for_each(borrowed(plan.resources, plan.resource_count) | std::views::filter(missing),
            [&](const scheduling_resource& resource) { images.allocate(resource.role, graphics::scheduling::shape_of(resource)); });
        return std::invoke(action, plan, images).transform([&] { return std::move(images); });
    });
}

auto run_plan(const scheduling_plan& plan, const Image_set& images) -> std::expected<void, std::string> { return graphics::scheduling::run(plan, images.supplied); }

// --- [SHEETS]

auto sheet_proof(std::size_t at) -> std::pair<imaging_print_proof, imaging_warp_brushing> {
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
    return {proof, drawing};
}

auto load_sheet_tables(std::size_t at, const std::filesystem::path& folder) -> std::expected<Image_set, std::string> {
    const auto wanted = role_mask(std::array{imaging_print_role_inks, imaging_print_role_separations, imaging_print_role_thresholds})
                        | (((std::uint64_t{1U} << (2U * imaging_screen_tile_fields)) - 1U) << imaging_print_role_rows);
    Image_set pictures{};
    const auto load_input = [&](const Print_image& picture) -> std::expected<void, std::string> {
        const auto& image = pictures.allocate(picture.role, {.scalar = Image_scalar::float16, .width = picture.columns, .height = picture.rows});
        return read_image(folder / picture.file, image) ? std::expected<void, std::string>{}
                                                        : std::unexpected{std::format("{} holds less than {} by {} pixels", picture.file, picture.columns, picture.rows)};
    };
    const auto load_or_cache = [&](const scheduling_plan& plan, const Image_set& images) {
        auto tables = images.supplied | std::views::filter([&](const Supplied& table) { return (wanted >> table.role & 1U) != 0U; });
        const auto file = [&](const Supplied& table) { return folder / std::format("{}-{}.table", at, table.role); };
        const bool cached = std::ranges::all_of(tables, [&](const Supplied& table) { return read_image(file(table), *table.image); });
        return cached ? std::expected<void, std::string>{}
                      : run_plan(plan, images).transform([&] { std::ranges::for_each(tables, [&](const Supplied& table) { write_image(file(table), *table.image); }); });
    };
    const auto [proof, job] = sheet_proof(at);
    const auto render_strokes = [&]() -> std::expected<void, std::string> {
        const scheduling_request request{.width = proof.columns, .height = proof.rows, .wanted = role_mask(std::array{imaging_warp_strokes_role_offsets})};
        return with_plan(job, request, imaging_warp_strokes_plan, refusal_message, [&](const scheduling_plan& plan) {
            const auto& plane = pictures.allocate(imaging_print_role_strokes, {.lanes = 2U, .width = proof.columns, .height = proof.rows});
            return graphics::scheduling::run(plan, std::array{Supplied{.role = imaging_warp_strokes_role_offsets, .image = &plane}});
        });
    };
    return each(sheets[at].pictures, load_input).and_then([&] { return job.work.count == 0U ? std::expected<void, std::string>{} : render_strokes(); }).and_then([&] {
        return execute_print_plan(proof, {.width = 1U, .height = 1U, .wanted = wanted}, std::move(pictures), load_or_cache);
    });
}

auto evaluate_sheet(std::span<const Image_set> given, std::size_t at, const Sample_window& window, std::uint64_t wanted) -> std::expected<Image_set, std::string> {
    const auto& sheet = sheets[at];
    const Sample_window reverse_window{.center = {-window.center.x, window.center.y}, .texel = window.texel, .columns = window.columns, .rows = window.rows};
    const std::array neighbors{
        Adjacent_sheet{
            .sheet = sheet.beneath, .window = window, .planes = {{imaging_print_role_reflectance, imaging_print_role_beneath}, {imaging_print_role_surface, imaging_print_role_beneath_relief}}
        },
        Adjacent_sheet{.sheet = sheet.back, .window = reverse_window, .planes = {{imaging_print_role_passed, imaging_print_role_back}}}
    };
    std::deque<Image_set> owned_neighbors{};
    Image_set images{.supplied = given[at].supplied};
    const auto bind_neighbor = [&](const Adjacent_sheet& neighbor) {
        return evaluate_sheet(given, neighbor.sheet - 1U, neighbor.window, role_mask(neighbor.planes | std::views::transform(&Plane_transfer::source_role))).transform([&](Image_set made) {
            const auto& held = owned_neighbors.emplace_back(std::move(made));
            std::ranges::transform(
                neighbor.planes, std::back_inserter(images.supplied), [&](const Plane_transfer& plane) { return Supplied{.role = plane.target_role, .image = &held[plane.source_role]}; });
        });
    };
    auto proof = sheet_proof(at).first;
    proof.process.texel_size = window.texel;
    proof.process.center = window.center;
    return each(neighbors | std::views::filter([](const Adjacent_sheet& neighbor) static { return neighbor.sheet > 0U; }), bind_neighbor).and_then([&] {
        return execute_print_plan(proof, {.width = window.columns, .height = window.rows, .wanted = wanted}, std::move(images), run_plan);
    });
}

// --- [ANSWERS]

auto write_error(std::span<char> reason, const char* text) -> std::uint32_t {
    std::snprintf(reason.data(), reason.size(), "%s", text);
    return 1U;
}

template <typename Work>
auto handle_call(std::span<char> reason, Work work) noexcept -> std::uint32_t try {
    const auto outcome = std::invoke(work);
    return outcome ? 0U : write_error(reason, outcome.error().c_str());
} catch (const std::exception& caught) {
    return write_error(reason, caught.what());
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

struct surface {
    std::vector<Image_set> given;
};

extern "C" auto surface_open(const char* folder, surface** opened, char* reason, std::size_t capacity) noexcept -> std::uint32_t {
    return handle_call({reason, capacity}, [&] {
        return traverse(std::views::indices(std::size(sheets)), [&](std::size_t at) { return load_sheet_tables(at, folder); }).transform([&](std::vector<Image_set> given) {
            *opened = std::make_unique<surface>(std::move(given)).release();
        });
    });
}

extern "C" auto surface_form(const surface* held, const surface_window* window, const std::uint32_t* lanes, std::uint32_t count, float* values, char* reason, std::size_t capacity) noexcept
    -> std::uint32_t {
    constexpr std::array<std::uint32_t, 5> planes{
        imaging_print_role_reflectance, imaging_print_role_surface, imaging_print_role_specular, imaging_print_role_transmission, imaging_print_role_emission
    };
    return handle_call({reason, capacity}, [&] {
        const auto top = std::size(sheets) - 1U;
        const auto& proof = *sheets[top].proof;
        const auto& paper = proof.sheet.paper;
        const auto middle = [window](double first, std::uint32_t texels, float length) { return static_cast<float>(first + (0.5 * ((texels * window->texel) - double{length}))); };
        const Sample_window shown{
            .center = {middle(window->x, window->columns, paper.size.x), middle(window->y, window->rows, paper.size.y)},
            .texel = static_cast<float>(window->texel),
            .columns = window->columns,
            .rows = window->rows
        };
        return evaluate_sheet(held->given, top, shown, role_mask(planes)).and_then([&](const Image_set& images) -> std::expected<void, std::string> {
            float caliper = proof.process.stock.grade.weight / proof.process.stock.grade.density;
            std::vector asked(std::from_range, borrowed(lanes, count));
            const Bindings bindings{
                .textures = {&images[planes[0]], &images[planes[1]], &images[planes[2]], &images[planes[3]], &images[planes[4]]},
                .buffers = {&caliper, &count, asked.data(), values},
                .grid = {window->columns, window->rows, 1U}
            };
            const auto kernel = graphics::emulation::kernel_named("print_texels");
            return kernel && graphics::emulation::dispatch(*kernel, bindings) ? std::expected<void, std::string>{} : std::unexpected{std::string{"the texels of the print were not read"}};
        });
    });
}

extern "C" auto surface_close(surface* held) noexcept -> void { std::unique_ptr<surface>{held}.reset(); }
