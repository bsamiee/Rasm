#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <exception>
#include <expected>
#include <filesystem>
#include <format>
#include <fstream>
#include <functional>
#include <initializer_list>
#include <ios>
#include <iterator>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/emulation/groups.h"
#include "graphics/emulation/image.hpp"
#include "graphics/emulation/plans.hpp"
#include "graphics/emulation/raster.hpp"
#include "graphics/emulation/surface.h"
#include "graphics/imaging/print/proof.h"
#include "graphics/materials/texel.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/primitives.h"

using data::outcomes::each;
using graphics::emulation::Image;
using graphics::emulation::Image_scalar;
using graphics::emulation::Raster;
using graphics::emulation::Raster_shape;
using graphics::emulation::Supplied;
using graphics::scheduling::listed;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [JOB]

struct Picture {
    print_role role;
    const char* file;
    std::uint32_t columns{1U};
    std::uint32_t rows{1U};
};

struct Job {
    std::vector<Picture> pictures{};
    Print_process print_process{};
    std::vector<Print_plate> print_plates{};
    Print_head print_head{};
    Viewing_lamp viewing_lamp{};
    Paper_sheet paper_sheet{paper_sheet_flat};
    std::vector<Sheet_crease> paper_folds{};
    std::vector<Paper_curl> paper_curls{};
    std::vector<Paper_rip> paper_rips{};
    std::vector<packed_float2> paper_points{};
    std::vector<Paper_fastener> paper_fasteners{};
    std::uint32_t rounds{6U};

    auto headed() const -> bool { return print_head.marks.resolution.x > 0.0F; }

    auto proof() const [[clang::lifetimebound]] -> Print_proof {
        const auto size = pictures.empty() ? Picture{} : pictures.front();
        return {
            .process = print_process,
            .plates = print_plates.data(),
            .plate_count = print_plates.size(),
            .columns = size.columns,
            .rows = size.rows,
            .rounds = rounds,
            .head = headed() ? &print_head : nullptr,
            .lamp = viewing_lamp,
            .sheet = paper_sheet,
            .folds = paper_folds.data(),
            .fold_count = paper_folds.size(),
            .curls = paper_curls.data(),
            .curl_count = paper_curls.size(),
            .rips = paper_rips.data(),
            .rip_count = paper_rips.size(),
            .points = paper_points.data(),
            .point_count = paper_points.size(),
            .fasteners = paper_fasteners.data(),
            .fastener_count = paper_fasteners.size()
        };
    }
};

// --- [IMAGES]

struct Images {
    std::deque<Raster> rasters{};
    std::vector<Supplied> supplied{};

    auto make(std::uint32_t role, const Raster_shape& shape) -> const Image& {
        const auto& image = rasters.emplace_back(shape).image();
        supplied.push_back({.role = role, .image = &image});
        return image;
    }

    auto holds(std::uint32_t role) const -> bool { return std::ranges::contains(supplied, role, &Supplied::role); }

    auto operator[](std::uint32_t role) const -> const Image& { return *std::ranges::find(supplied, role, &Supplied::role)->image; }
};

struct Sheet_planes {
    const Image& reflectance;
    const Image& surface;
    const Image& specular;
    const Image& transmission;
    float caliper;
    float hanging;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto lane_count = std::size_t{material_property_joined_direction} + sizeof(packed_float4) / sizeof(float);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DESIGN]

template <typename Member>
    requires(!std::is_array_v<Member>)
auto state(Member& member, const std::type_identity_t<Member>& value) -> void {
    member = value;
}

template <typename Lane, std::size_t Count>
auto state(Lane (&member)[Count], const std::type_identity_t<Lane[Count]>& lanes) -> void {
    std::ranges::copy(lanes, member);
}

template <typename Row, std::size_t Count>
auto state(std::vector<Row>& rows, const Row (&preset)[Count]) -> void {
    rows.assign_range(preset);
}

template <typename Row>
auto row(std::vector<Row>& rows, std::size_t index) -> Row& {
    rows.resize(std::max(rows.size(), index + 1U));
    return rows[index];
}

#include "job.h"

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

auto planned(const Print_proof& proof, const scheduling_request& request) -> std::expected<std::vector<std::byte>, std::string> {
    scheduling_refusal refusal{};
    std::vector<std::byte> storage(imaging_print_plan(&proof, &request, nullptr, 0U, &refusal));
    const auto written = storage.empty() ? 0UZ : imaging_print_plan(&proof, &request, storage.data(), storage.size(), &refusal);
    return written > 0U ? std::expected<std::vector<std::byte>, std::string>{std::move(storage)} : std::unexpected{reason_of(refusal)};
}

template <typename Form>
auto printed(const Print_proof& proof, scheduling_request request, const Images& given, Form form) -> std::expected<Images, std::string> {
    request.held = bits(given.supplied | std::views::transform(&Supplied::role));
    return planned(proof, request).and_then([&](const std::vector<std::byte>& storage) {
        const auto& plan = *static_cast<const scheduling_plan*>(static_cast<const void*>(storage.data()));
        Images images{.supplied = given.supplied};
        const auto asked = [&](const scheduling_resource& resource) { return resource.source == scheduling_source_caller && !given.holds(resource.role); };
        std::ranges::for_each(
            listed(plan.resources, plan.resource_count) | std::views::filter(asked), [&](const scheduling_resource& resource) { images.make(resource.role, graphics::emulation::shape_of(resource)); });
        return std::invoke(form, plan, images).transform([&] { return std::move(images); });
    });
}

auto run(const scheduling_plan& plan, const Images& images) -> std::expected<void, std::string> { return graphics::emulation::run(plan, images.supplied); }

auto tables_of(const Job& job, const Images& pictures, const std::filesystem::path& folder) -> std::expected<Images, std::string> {
    constexpr std::array<std::uint32_t, 3> roles{print_role_films, print_role_separations, print_role_thresholds};
    const auto wanted = std::span{roles}.first(job.headed() ? 2U : 3U);
    const auto kept = [&](const scheduling_plan& plan, const Images& images) {
        const auto own = images.supplied | std::views::drop(std::ssize(pictures.supplied));
        const auto file = [&folder](const Supplied& table) { return folder / std::format("{}.table", table.role); };
        const bool ready = std::ranges::all_of(own, [&](const Supplied& table) { return read(file(table), *table.image); });
        return ready ? std::expected<void, std::string>{} : run(plan, images).transform([&] { std::ranges::for_each(own, [&](const Supplied& table) { write(file(table), *table.image); }); });
    };
    return printed(job.proof(), {.width = 1U, .height = 1U, .wanted = bits(wanted)}, pictures, kept);
}

// --- [TEXELS]

auto pixel(const Image& image, std::size_t index) -> packed_float4 {
    const auto* const first = image.level->first;
    return image.scalar == Image_scalar::float16 ? __builtin_convertvector(static_cast<const simd_packed_half4*>(first)[index], packed_float4) : static_cast<const packed_float4*>(first)[index];
}

auto texel_at(const Sheet_planes& planes, std::size_t index) -> material_texel {
    const auto reciprocal = [](float value) static { return value > 0.0F ? 1.0F / value : 0.0F; };
    const auto largest = [](packed_float4 color) static { return std::max({color.x, color.y, color.z}); };
    const auto weighed = [](packed_float4 color, float weight) static {
        color.w = weight;
        return color;
    };
    const auto share = [](packed_float4 color) static { return __builtin_elementwise_min(__builtin_elementwise_max(color, packed_float4{}), packed_float4{} + 1.0F); };
    const auto reflectance = pixel(planes.reflectance, index);
    const auto shape = pixel(planes.surface, index);
    const auto specular = pixel(planes.specular, index);
    const auto transmission = pixel(planes.transmission, index);
    auto texel = material_texel_unformed();
    auto& surface = texel.surface;
    const float metal = std::clamp(transmission.w, 0.0F, 1.0F);
    const float bare = (surface.ior - 1.0F) / (surface.ior + 1.0F);
    const auto returned = share(reflectance * reciprocal(1.0F - metal));
    const auto passed = share(transmission * planes.hanging);
    const float back = largest(returned);
    const float through = largest(passed);
    const float whole = std::min(back + through, 1.0F);
    surface.base = weighed(returned * (whole * reciprocal(back)), 1.0F);
    surface.subsurface = weighed(passed * (whole * reciprocal(through)), through * reciprocal(back + through));
    surface.subsurface_radius.w = 1.0F;
    surface.conductor = weighed((specular - (1.0F - metal) * bare * bare) * reciprocal(metal), metal);
    surface.roughness = specular.w;
    surface.opacity = reflectance.w;
    surface.thin_wall = 1.0F;
    surface.thickness = planes.caliper;
    texel.height = shape.x - planes.caliper;
    texel.slope = packed_float2{shape.y, shape.z};
    texel.coat_height = texel.height;
    texel.coat_slope = texel.slope;
    return texel;
}

auto lanes_of(const material_texel& texel) -> std::array<float, lane_count> {
    const auto& surface = texel.surface;
    const auto color = surface_color(surface.base, surface.conductor, surface.conductor_weight);
    const auto normal = material_slope_normal(texel.slope);
    std::array<float, lane_count> lanes{};
    const auto lay = [&lanes](std::uint32_t property, std::initializer_list<float> values) { std::ranges::copy(values, std::next(lanes.begin(), property)); };
    std::ranges::copy(std::bit_cast<std::array<float, sizeof(material_texel) / sizeof(float)>>(texel), lanes.begin());
    lay(material_property_color, {color.x, color.y, color.z, surface.opacity});
    lay(material_property_geometry_normal, {normal.x, normal.y, normal.z});
    lay(material_property_geometry_coat_normal, {normal.x, normal.y, normal.z});
    lay(material_property_resolved_roughness, {surface.roughness});
    lay(material_property_joined_roughness, {surface.roughness});
    lay(material_property_coat_resolved_roughness, {surface.coat_roughness});
    lay(material_property_haze_resolved_roughness, {surface.haze_roughness});
    return lanes;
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
    Job job{};
    Images pictures{};
    Images tables{};
};

extern "C" auto surface_open(const char* folder, surface** opened, char* reason, std::size_t capacity) -> std::uint32_t {
    return answered({reason, capacity}, [&] {
        const std::filesystem::path place{folder};
        auto held = std::make_unique<surface>();
        stated(held->job);
        const auto load = [&](const Picture& picture) -> std::expected<void, std::string> {
            const auto& image = held->pictures.make(picture.role, {.scalar = Image_scalar::float16, .width = picture.columns, .height = picture.rows});
            return read(place / picture.file, image) ? std::expected<void, std::string>{}
                                                     : std::unexpected{std::format("the {} holds less than {} by {} pixels", picture.file, picture.columns, picture.rows)};
        };
        return each(held->job.pictures, load).and_then([&] { return tables_of(held->job, held->pictures, place); }).transform([&](Images tables) {
            held->tables = std::move(tables);
            *opened = held.release();
        });
    });
}

extern "C" auto surface_form(const surface* held, const surface_window* window, const std::uint32_t* lanes, std::uint32_t count, float* values, char* reason, std::size_t capacity) -> std::uint32_t {
    constexpr std::array<std::uint32_t, 4> wanted{print_role_reflectance, print_role_surface, print_role_specular, print_role_transmission};
    return answered({reason, capacity}, [&] {
        auto proof = held->job.proof();
        const auto middle = [window](double first, std::uint32_t texels, float length) { return static_cast<float>(first + 0.5 * (texels * window->texel - double{length})); };
        proof.process.texel_size = static_cast<float>(window->texel);
        proof.process.center = packed_float2{middle(window->x, window->columns, proof.sheet.size.x), middle(window->y, window->rows, proof.sheet.size.y)};
        return printed(proof, {.width = window->columns, .height = window->rows, .wanted = bits(wanted)}, held->tables, run).transform([&](const Images& images) {
            struct Rows {
                Sheet_planes planes;
                std::uint32_t columns;
                std::span<const std::uint32_t> lanes;
                float* values;
            };

            const Rows rows{
                .planes =
                    {.reflectance = images[print_role_reflectance],
                        .surface = images[print_role_surface],
                        .specular = images[print_role_specular],
                        .transmission = images[print_role_transmission],
                        .caliper = proof.process.stock.weight / proof.process.stock.density,
                        .hanging = 1.0F - proof.sheet.contact},
                .columns = window->columns,
                .lanes = {lanes, count},
                .values = values
            };
            emulation_rows_dispatch(
                window->rows,
                0U,
                [](const void* shared, std::uint32_t row) static {
                    const auto& [planes, columns, asked, texels] = *static_cast<const Rows*>(shared);
                    std::ranges::for_each(std::views::indices(std::size_t{columns}), [&](std::size_t column) {
                        const auto index = std::size_t{row} * columns + column;
                        const auto texel = lanes_of(texel_at(planes, index));
                        std::ranges::transform(asked, texels + index * asked.size(), [&](std::uint32_t lane) { return texel[lane]; });
                    });
                },
                &rows);
        });
    });
}

extern "C" auto surface_close(surface* held) -> void { std::unique_ptr<surface>{held}.reset(); }
