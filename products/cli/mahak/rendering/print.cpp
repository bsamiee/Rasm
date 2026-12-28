#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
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
#include <string_view>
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
using graphics::scheduling::Supplied;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DESIGN]

struct Picture {
    imaging_print_role role;
    const char* file;
    std::uint32_t columns;
    std::uint32_t rows;
};

struct Sheet {
    const imaging_print_proof* proof;
    std::vector<Picture> pictures{};
    std::vector<imaging_warp_stroke> strokes{};
    packed_float2 size{};
    packed_float2 place{};
    std::uint32_t impression{};
    std::size_t beneath{};
    std::size_t back{};
};

#include "job.h"

// --- [PLANES]

struct Images {
    std::deque<Raster> rasters{};
    std::vector<Supplied> supplied{};

    auto make(std::uint32_t role, const Raster_shape& shape) -> const Image& {
        const auto& image = rasters.emplace_back(shape).image();
        supplied.push_back({.role = role, .image = &image});
        return image;
    }

    auto operator[](std::uint32_t role) const -> const Image& { return *std::ranges::find(supplied, role, &Supplied::role)->image; }
};

struct Window {
    packed_float2 center;
    float texel;
    std::uint32_t columns;
    std::uint32_t rows;
};

struct Handed {
    imaging_print_role made;
    imaging_print_role read;
};

struct Neighbor {
    std::size_t sheet;
    Window window;
    std::vector<Handed> planes;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILES]

auto contents(const Image& image) -> std::span<char> {
    const auto& level = *image.level;
    return {static_cast<char*>(level.first), level.slice * level.depth};
}

auto read(const std::filesystem::path& file, const Image& image) -> bool {
    const auto pixels = contents(image);
    return std::ifstream{file, std::ios::binary}.read(pixels.data(), std::ssize(pixels)).good();
}

auto write(const std::filesystem::path& file, const Image& image) -> void {
    const auto pixels = contents(image);
    std::ofstream{file, std::ios::binary}.write(pixels.data(), std::ssize(pixels));
}

// --- [PLANS]

auto bits(const std::ranges::input_range auto& roles) -> std::uint64_t {
    return std::ranges::fold_left(roles, std::uint64_t{0U}, [](std::uint64_t held, std::uint32_t role) static { return held | std::uint64_t{1U} << role; });
}

auto reason_of(const scheduling_refusal& refusal) -> std::string {
    const auto place = refusal.row > 0U ? std::format(" of row {}", refusal.row - 1U) : std::string{};
    return refusal.control == nullptr ? std::string{"memory ran out for the plan of the print"}
                                      : std::format("{}{} is {:g}, outside {:g} to {:g}", refusal.control, place, refusal.value, refusal.least, refusal.most);
}

auto planned(const auto& job, const scheduling_request& request, auto make) -> std::expected<std::vector<std::byte>, std::string> {
    scheduling_refusal refusal{};
    std::vector<std::byte> storage(make(&job, &request, nullptr, 0U, &refusal));
    const auto written = storage.empty() ? 0UZ : make(&job, &request, storage.data(), storage.size(), &refusal);
    return written > 0U ? std::expected<std::vector<std::byte>, std::string>{std::move(storage)} : std::unexpected{reason_of(refusal)};
}

template <typename Form>
auto printed(const imaging_print_proof& proof, scheduling_request request, Images images, Form form) -> std::expected<Images, std::string> {
    request.held = bits(images.supplied | std::views::transform(&Supplied::role));
    return planned(proof, request, imaging_print_plan).and_then([&](const std::vector<std::byte>& storage) {
        const auto& plan = *static_cast<const scheduling_plan*>(static_cast<const void*>(storage.data()));
        const auto asked = [&](const scheduling_resource& resource) { return resource.source == scheduling_source_caller && !std::ranges::contains(images.supplied, resource.role, &Supplied::role); };
        std::ranges::for_each(borrowed(plan.resources, plan.resource_count) | std::views::filter(asked),
            [&](const scheduling_resource& resource) { images.make(resource.role, graphics::scheduling::shape_of(resource)); });
        return std::invoke(form, plan, images).transform([&] { return std::move(images); });
    });
}

auto run(const scheduling_plan& plan, const Images& images) -> std::expected<void, std::string> { return graphics::scheduling::run(plan, images.supplied); }

// --- [SHEETS]

auto proof_of(std::size_t at) -> imaging_print_proof {
    const auto& sheet = sheets[at];
    const auto face = std::ranges::find(sheets, at + 1U, &Sheet::back);
    auto proof = *sheet.proof;
    proof.impression = sheet.impression;
    const imaging_warp_brushing drawing{.work = {.count = static_cast<std::uint32_t>(sheet.strokes.size())}, .strokes = sheet.strokes.data()};
    const auto extent = [&](float length) {
        return sheet.strokes.empty() ? 1U : static_cast<std::uint32_t>(std::ceil(imaging_warp_strokes_detail(&drawing) * length / std::min(sheet.size.x, sheet.size.y)));
    };
    proof.columns = sheet.pictures.empty() ? extent(sheet.size.x) : sheet.pictures.front().columns;
    proof.rows = sheet.pictures.empty() ? extent(sheet.size.y) : sheet.pictures.front().rows;
    proof.process.size = sheet.size;
    proof.process.place = sheet.place;
    proof.process.stock = face != std::ranges::end(sheets) ? face->proof->process.stock : proof.process.stock;
    return proof;
}

auto tables_of(std::size_t at, const std::filesystem::path& folder) -> std::expected<Images, std::string> {
    const auto wanted = bits(std::array{imaging_print_role_inks, imaging_print_role_separations, imaging_print_role_thresholds})
                        | (((std::uint64_t{1U} << (2U * imaging_screen_tile_fields)) - 1U) << imaging_print_role_rows);
    Images pictures{};
    const auto load = [&](const Picture& picture) -> std::expected<void, std::string> {
        const auto& image = pictures.make(picture.role, {.scalar = Image_scalar::float16, .width = picture.columns, .height = picture.rows});
        return read(folder / picture.file, image) ? std::expected<void, std::string>{}
                                                  : std::unexpected{std::format("{} holds less than {} by {} pixels", picture.file, picture.columns, picture.rows)};
    };
    const auto kept = [&](const scheduling_plan& plan, const Images& images) {
        auto tables = images.supplied | std::views::filter([&](const Supplied& table) { return (wanted >> table.role & 1U) != 0U; });
        const auto file = [&](const Supplied& table) { return folder / std::format("{}-{}.table", at, table.role); };
        const bool ready = std::ranges::all_of(tables, [&](const Supplied& table) { return read(file(table), *table.image); });
        return ready ? std::expected<void, std::string>{} : run(plan, images).transform([&] { std::ranges::for_each(tables, [&](const Supplied& table) { write(file(table), *table.image); }); });
    };
    const auto proof = proof_of(at);
    const auto draw = [&]() -> std::expected<void, std::string> {
        const auto& strokes = sheets[at].strokes;
        const imaging_warp_brushing job{.work = {.count = static_cast<std::uint32_t>(strokes.size())}, .strokes = strokes.data()};
        const scheduling_request request{.width = proof.columns, .height = proof.rows, .wanted = bits(std::array{imaging_warp_strokes_role_offsets})};
        return planned(job, request, imaging_warp_strokes_plan).and_then([&](const std::vector<std::byte>& storage) {
            const auto& plan = *static_cast<const scheduling_plan*>(static_cast<const void*>(storage.data()));
            const auto& plane = pictures.make(imaging_print_role_strokes, {.lanes = 2U, .width = proof.columns, .height = proof.rows});
            return graphics::scheduling::run(plan, std::array{Supplied{.role = imaging_warp_strokes_role_offsets, .image = &plane}});
        });
    };
    return each(sheets[at].pictures, load)
        .and_then([&] { return sheets[at].strokes.empty() ? std::expected<void, std::string>{} : draw(); })
        .and_then([&] { return printed(proof, {.width = 1U, .height = 1U, .wanted = wanted}, std::move(pictures), kept); });
}

auto formed(std::span<const Images> given, std::size_t at, const Window& window, std::uint64_t wanted) -> std::expected<Images, std::string> {
    const auto& sheet = sheets[at];
    const Window behind{.center = {-window.center.x, window.center.y}, .texel = window.texel, .columns = window.columns, .rows = window.rows};
    const std::array neighbors{
        Neighbor{.sheet = sheet.beneath, .window = window, .planes = {{imaging_print_role_reflectance, imaging_print_role_beneath}, {imaging_print_role_surface, imaging_print_role_beneath_relief}}},
        Neighbor{.sheet = sheet.back, .window = behind, .planes = {{imaging_print_role_passed, imaging_print_role_back}}}
    };
    std::deque<Images> lent{};
    Images images{.supplied = given[at].supplied};
    const auto lend = [&](const Neighbor& neighbor) {
        return formed(given, neighbor.sheet - 1U, neighbor.window, bits(neighbor.planes | std::views::transform(&Handed::made))).transform([&](Images made) {
            const auto& held = lent.emplace_back(std::move(made));
            std::ranges::transform(neighbor.planes, std::back_inserter(images.supplied), [&](const Handed& plane) { return Supplied{.role = plane.read, .image = &held[plane.made]}; });
        });
    };
    auto proof = proof_of(at);
    proof.process.texel_size = window.texel;
    proof.process.center = window.center;
    return each(neighbors | std::views::filter([](const Neighbor& neighbor) static { return neighbor.sheet > 0U; }), lend).and_then([&] {
        return printed(proof, {.width = window.columns, .height = window.rows, .wanted = wanted}, std::move(images), run);
    });
}

// --- [ANSWERS]

auto refused(std::span<char> reason, std::string_view text) -> std::uint32_t {
    *std::ranges::copy(text.substr(0U, reason.size() - 1U), reason.begin()).out = '\0';
    return 1U;
}

template <typename Work>
auto answered(std::span<char> reason, Work work) noexcept -> std::uint32_t try {
    const auto outcome = std::invoke(work);
    return outcome ? 0U : refused(reason, outcome.error());
} catch (const std::exception& caught) {
    return refused(reason, caught.what());
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

struct surface {
    std::vector<Images> given;
};

extern "C" auto surface_open(const char* folder, surface** opened, char* reason, std::size_t capacity) noexcept -> std::uint32_t {
    return answered({reason, capacity}, [&] {
        return traverse(std::views::indices(std::size(sheets)), [&](std::size_t at) { return tables_of(at, folder); }).transform([&](std::vector<Images> given) {
            *opened = std::make_unique<surface>(std::move(given)).release();
        });
    });
}

extern "C" auto surface_form(const surface* held, const surface_window* window, const std::uint32_t* lanes, std::uint32_t count, float* values, char* reason, std::size_t capacity) noexcept
    -> std::uint32_t {
    constexpr std::array<std::uint32_t, 5> planes{
        imaging_print_role_reflectance, imaging_print_role_surface, imaging_print_role_specular, imaging_print_role_transmission, imaging_print_role_emission
    };
    return answered({reason, capacity}, [&] {
        const auto top = std::size(sheets) - 1U;
        const auto& proof = *sheets[top].proof;
        const auto& paper = proof.sheet.paper;
        const auto middle = [window](double first, std::uint32_t texels, float length) { return static_cast<float>(first + (0.5 * ((texels * window->texel) - double{length}))); };
        const Window shown{
            .center = {middle(window->x, window->columns, paper.size.x), middle(window->y, window->rows, paper.size.y)},
            .texel = static_cast<float>(window->texel),
            .columns = window->columns,
            .rows = window->rows
        };
        return formed(held->given, top, shown, bits(planes)).and_then([&](const Images& images) -> std::expected<void, std::string> {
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
